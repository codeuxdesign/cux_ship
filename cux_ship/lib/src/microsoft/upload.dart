// SPDX-License-Identifier: Apache-2.0
//
//   cux_ship microsoft upload --manifest dist/app.msix.manifest.json
//   cux_ship microsoft submit --manifest dist/app.msix.manifest.json
//
// Hands one package to the testers of a package flight, or to everyone. One
// file for both, because all but a few checks and the text are the same.
//
// The rules about what may be in the way are docs/design/microsoft-store.md §4.
import 'dart:async';
import 'dart:io';

import 'package:archive/archive_io.dart';
import 'package:args/args.dart';
import 'package:cux_ship_verify/release_notes.dart' show localeChangelogsBeside;
import 'package:path/path.dart' as p;

import '../confirm.dart' show Confirm;
import '../locale_notes.dart';
import '../release.dart' show ReleaseException;
import 'package_identity.dart';
import 'package_version.dart';
import 'reads.dart';
import 'store_client.dart';

/// The commands that send a package.
enum MicrosoftWrite {
  /// To the testers of a flight.
  upload,

  /// To everyone.
  submit,
}

/// What both exit with when the audience is still busy with another build.
///
/// A code of its own because it is ordinary: a flight goes through
/// certification too, for up to three business days, so a team that pushes
/// often meets its own previous build. A job for ordinary pushes can skip on
/// it. One for a release must not, since that build would never arrive.
const storeBusyExit = 7;

/// The Store's cap on *What's new in this version*, in each language.
const microsoftReleaseNotesLimit = 1500;

/// The arguments `microsoft upload` and `microsoft submit` accept.
ArgParser buildMicrosoftWriteParser(MicrosoftWrite cmd) {
  final parser = _sharedParser(cmd);
  if (cmd == MicrosoftWrite.submit) {
    parser
      ..addFlag(
        'untested',
        negatable: false,
        help:
            'Send a build the testers of the flight do not have. Needs no '
            'flight.',
      )
      ..addOption(
        'changelog',
        help:
            'CHANGELOG.md to take "What\'s new" from, using the section for '
            'the version being submitted. Defaults to the project\'s.',
      );
  }
  return parser;
}

ArgParser _sharedParser(MicrosoftWrite cmd) => ArgParser()
  ..addOption(
    'app-id',
    help:
        'The Store ID of the app, e.g. 9NBLGGH4R315. Defaults to '
        'microsoft.app-id in .cux-ship.yaml.',
  )
  ..addOption(
    'flight',
    help: switch (cmd) {
      MicrosoftWrite.upload =>
        'The package flight to upload to, by name or id. Defaults to '
            'microsoft.flight in .cux-ship.yaml.',
      MicrosoftWrite.submit =>
        'The package flight whose testers have to have this build, by name '
            'or id. Defaults to microsoft.flight in .cux-ship.yaml.',
    },
  )
  ..addOption(
    'manifest',
    help:
        'A build manifest to take --artifact, --build-number, --version-name '
        'and --commit from, instead of typing them. The artifact is verified '
        'against the digest it records. Explicit flags still win.',
  )
  ..addFlag(
    'allow-dirty',
    negatable: false,
    help:
        'Upload a manifest whose build came from a dirty tree, where the '
        'commit it names does not describe what is in the artifact.',
  )
  ..addOption('artifact', help: 'Path to the .msix or .msixbundle.')
  ..addOption(
    'version-name',
    help: 'The marketing version. Defaults to the one in pubspec.yaml.',
  )
  ..addOption('build-number', help: 'The build number of the artifact.')
  ..addOption(
    'commit',
    help:
        'The commit this artifact was BUILT from — a build manifest\'s '
        'gitSha, never a commit found by searching for a version. Only read '
        'when the repository declares tag.upload.enabled.',
  )
  ..addFlag(
    'replace-pending',
    negatable: false,
    help:
        'Replace a draft or a failed submission that is in the way. Never one '
        'Microsoft is working on. Look at it first with `microsoft status`: '
        'it may be somebody\'s work in Partner Center.',
  )
  ..addFlag(
    'dry-run',
    negatable: false,
    help: 'Check everything, ask the Store what it holds, and send nothing.',
  );

/// What a run is told by its surroundings rather than by its arguments.
class MicrosoftWriteDefaults {
  const MicrosoftWriteDefaults({
    this.appId,
    this.flight,
    this.artifact,
    this.versionName,
    this.buildNumber,
    this.changelog,
  });

  final String? appId;
  final String? flight;
  final String? artifact;
  final String? versionName;
  final String? buildNumber;

  /// Only `submit` reads it: a flight has no text of its own.
  final String? changelog;
}

/// The package to send, checked against the build it is said to be.
class _Package {
  const _Package(this.file, this.identity, {required this.bundle});

  /// Throws a [ReleaseException] unless [path] is a package of this build,
  /// carrying a version the Store can tell from the next build's.
  factory _Package.read(
    String path, {
    required String versionName,
    required String buildNumber,
  }) {
    final format = p.extension(path).toLowerCase().replaceFirst('.', '');
    if (format != 'msix' && format != 'msixbundle') {
      throw ReleaseException(
        '$path is not an .msix or .msixbundle, which is what the Store takes '
        'here',
      );
    }
    final file = File(path);
    if (!file.existsSync()) {
      throw ReleaseException('no artifact at $path');
    }
    final PackageVersion expected;
    try {
      expected = PackageVersion.forBuild(
        versionName: versionName,
        buildNumber: buildNumber,
      );
    } on FormatException catch (e) {
      throw ReleaseException(e.message);
    }
    final identity = readPackageIdentity(path, format);
    // Both, for a bundle: the Store goes by the version of the file, and a
    // device by that of the application inside.
    for (final (what, version) in [
      ('version', identity.version),
      ('application inside', identity.applicationVersion),
    ]) {
      if (version != expected) {
        throw ReleaseException(
          'the $what of ${p.basename(path)} is $version, and build '
          '$buildNumber of $versionName has to be $expected\n'
          '  Package it with the version `cux_ship microsoft package-version` '
          'prints. Without the build number in it, the Store and Windows '
          'cannot tell this build from the next one.',
        );
      }
    }
    return _Package(file, identity, bundle: format == 'msixbundle');
  }

  final File file;
  final PackageIdentity identity;
  final bool bundle;

  String get name => p.basename(file.path);

  /// What it is called in the submission.
  ///
  /// With the version in it, because Microsoft may only fill in the version of a
  /// package some time after the commit. Until then the name is all that tells
  /// a repeated run that the submission it finds is its own.
  String get storeName =>
      [
        identity.name,
        '$version',
        ...identity.architectures.toList()..sort(),
      ].join('_') +
      p.extension(file.path).toLowerCase();

  PackageVersion get version => identity.version;

  bool replaces(StorePackage other) =>
      other.sharesDevicesWith(identity.architectures, bundle: bundle);

  /// Whether [submission] carries this very build.
  bool isIn(StoreSubmission? submission) =>
      submission != null &&
      submission.packages.any((o) {
        final theirs = o.version;
        if (theirs == null) {
          return o.fileName == storeName;
        }
        try {
          return replaces(o) &&
              PackageVersion.parse(theirs).asSubmitted == version;
        } on FormatException {
          return false;
        }
      });
}

/// Sends one package to a flight or to everyone, and returns the exit code.
///
/// [record] writes the upload record. It is called after the reads and right
/// before the first write, because "the Store is busy" is ordinary and would
/// otherwise leave a record of an upload nobody attempted. [confirm] is asked
/// before that.
///
/// Throws a [ReleaseException] for an artifact that must not be sent, and lets
/// those of [record] through, since a collision has an exit code of its own.
Future<int> runMicrosoftWrite(
  MicrosoftWrite cmd,
  ArgResults args, {
  required MicrosoftWriteDefaults defaults,
  required MicrosoftStoreClient Function() client,
  required Confirm confirm,
  required void Function() record,
  required StringSink out,
  required StringSink err,
  Duration pollEvery = const Duration(seconds: 30),
  Duration pollFor = const Duration(minutes: 30),
}) async {
  final public = cmd == MicrosoftWrite.submit;
  final untested = public && args.flag('untested');
  int fail(String message, [int code = 1]) {
    err.writeln('cux_ship microsoft ${cmd.name}: $message');
    return code;
  }

  String? pick(String option, String? fallback) {
    final value = args.option(option) ?? fallback;
    return value == null || value.isEmpty ? null : value;
  }

  final appId = pick('app-id', defaults.appId);
  if (appId == null) {
    return fail(
      'which app? Pass --app-id, or set microsoft.app-id in .cux-ship.yaml',
    );
  }
  final flight = pick('flight', defaults.flight);
  if (flight == null && !untested) {
    return fail(
      'which flight? Pass --flight, or set microsoft.flight in '
      '.cux-ship.yaml'
      '${public ? '. Its testers have to have the build first; '
                '--untested sends it without' : ''}',
    );
  }
  final artifact = pick('artifact', defaults.artifact);
  if (artifact == null) {
    return fail('which package? Pass --manifest, or --artifact');
  }
  final versionName = pick('version-name', defaults.versionName);
  final buildNumber = pick('build-number', defaults.buildNumber);
  if (versionName == null || buildNumber == null) {
    return fail(
      'which build is it? Pass --manifest, or --version-name and '
      '--build-number',
    );
  }
  final changelog = public ? pick('changelog', defaults.changelog) : null;
  if (public && changelog == null) {
    return fail(
      'which changelog? There is no CHANGELOG.md, so pass --changelog. '
      'Without one, the last release\'s "What\'s new" would go out again',
    );
  }
  if (changelog != null && !File(changelog).existsSync()) {
    return fail('no such changelog: $changelog');
  }
  final package = _Package.read(
    artifact,
    versionName: versionName,
    buildNumber: buildNumber,
  );

  try {
    final store = client();
    final app = await store.app(appId);
    final wrong = _identityMismatch(app, package.identity);
    if (wrong != null) {
      return fail(wrong);
    }
    final audience = await readStoreAudience(
      store,
      appId,
      flight: public ? null : flight,
    );
    final who = public ? 'the public' : audience.name;
    if (public && audience.published == null) {
      return fail(
        'the app was never published. The first submission has to be made in '
        'Partner Center, where the listing, the price and the age ratings are',
      );
    }
    final upload = _Upload(
      cmd: cmd,
      store: store,
      appId: appId,
      // Null is everyone, so for `upload` it must never get through.
      flightId: public ? null : audience.flightId!,
      isNew: audience.published == null,
      package: package,
      out: out,
      err: err,
      pollEvery: pollEvery,
      pollFor: pollFor,
    );

    final live = audience.published;
    if (package.isIn(live)) {
      out.writeln('==> $who already has ${package.version}');
      return 0;
    }
    final highest = live?.newestWhere(package.replaces);
    if (highest != null && highest.compareTo(package.version) > 0) {
      return fail(
        '$who already has $highest, which is higher than '
        '${package.version}, so nobody would be offered this build',
      );
    }

    final pending = audience.pending;
    if (pending != null) {
      final state = pending.state;
      final same = package.isIn(pending);
      // The state before the build: a run that was killed leaves a draft that
      // names this very build, and nobody was ever sent it.
      if (state.isAccepted || state == SubmissionState.committing) {
        if (!same) {
          return fail(
            'the Store is busy with another build:\n'
            '${_describe(audience)}\n'
            '  It takes one at a time for '
            '${public ? 'the public' : 'each flight'}. Run this again when '
            'that one is through.',
            storeBusyExit,
          );
        }
        if (state == SubmissionState.committing) {
          out.writeln(
            '==> ${package.version} was already sent, and is being committed',
          );
          return await upload.waitForCommit(pending.id);
        }
        out.writeln(
          '==> Microsoft already has ${package.version}: ${state.says}',
        );
        return 0;
      }
      if (state == SubmissionState.unknown) {
        return fail('something is in the way:\n${_describe(audience)}');
      }
      // Every new flight comes with a draft. Without packages there is no work
      // in it.
      final untouched = state == SubmissionState.draft && pending.isEmpty;
      if (!untouched && !args.flag('replace-pending')) {
        return fail(
          'a submission is in the way:\n${_describe(audience)}\n'
          '  It is left over from a run that did not finish, or somebody '
          'is working on it in Partner Center. Pass --replace-pending to '
          'replace it.',
        );
      }
      // Asked before anything is recorded, and in a dry run too: the API may
      // neither fill in nor delete a draft that Partner Center made.
      if ((upload.isNew || state == SubmissionState.draft) &&
          !await upload.canReplace(pending)) {
        final advice = upload.isNew
            ? 'Submit the first package of this flight in Partner Center; this '
                  'command can send every one after it. Deleting the draft '
                  'there deletes the flight with it, since it has never '
                  'published anything.'
            : 'Delete it there, and run this again.';
        return fail(
          'the pending submission of $who was made in Partner '
          'Center, where the Store gives no address to upload to:\n'
          '${_describe(audience)}\n'
          '  $advice',
        );
      }
    }

    if (public && !untested) {
      final testers = await readStoreAudience(store, appId, flight: flight);
      if (!package.isIn(testers.published)) {
        return fail(
          'the testers do not have ${package.version}:\n'
          '${_describe(testers)}\n'
          '  Give it to them first with `microsoft upload`. If they had it and '
          'have moved on to a newer one, or for a build nobody tried, pass '
          '--untested.',
        );
      }
    }
    var languages = const <String>[];
    String Function(String language)? whatsNew;
    if (public) {
      // The draft will be a copy of this one. Everything about it is asked
      // before a write, and in a dry run too.
      final live = await store.submission(appId, audience.published!.id);
      _requirePrice(live);
      languages = _languages(live).keys.toList();
      String spelled(String language) => _asInFileName(language, changelog!);
      final notes = resolveLocaleNotes(
        changelog: changelog!,
        version: versionName,
        platform: 'windows',
        locales: languages.map(spelled),
        limit: microsoftReleaseNotesLimit,
        store: 'the Microsoft Store',
        fail: (message) => throw ReleaseException(message),
        say: out.writeln,
      )!;
      whatsNew = (language) => notes.textFor(spelled(language));
    }

    final dryRun = args.flag('dry-run');
    final summary = [
      '\n${dryRun ? 'Would' : 'About to'} ${cmd.name} to the Microsoft Store:',
      '  package  ${package.name}, ${package.version} for '
          '${(package.identity.architectures.toList()..sort()).join(', ')}',
      '  to       ${public ? 'EVERYONE' : audience.name}'
          '${public ? ' who has or gets' : ' of'} '
          '${app['primaryName'] ?? 'the app'} ($appId)',
      if (public) ...[
        untested
            ? '  testers  not asked whether they have it (--untested)'
            : '  testers  have this version',
      ],
      if (pending != null) ...[
        '  ${upload.isNew ? 'fills in the first' : 'deletes  the pending'} '
            'submission: '
            '${pending.packages.isEmpty ? 'no packages' : pending.packages.join(', ')}'
            ' — ${pending.state.says}',
      ],
      if (whatsNew != null) ...[
        for (final language in languages) ...[
          "  What's new in $language:",
          for (final line in whatsNew(language).split('\n')) ...['    $line'],
        ],
      ],
      '  Microsoft certifies it first, which can take three business days.',
      public
          ? '  After that it goes out by itself.\n'
          : '  What the public can install does not change.\n',
    ].join('\n');
    if (dryRun) {
      out.writeln(summary);
      record();
      out.writeln('==> dry run — nothing was sent');
      return 0;
    }
    confirm(summary);
    return await upload.send(
      replacing: pending,
      whatsNew: whatsNew,
      record: record,
    );
  } on MicrosoftStoreException catch (e) {
    return fail(e.message);
  }
}

/// What the audience has, as `microsoft status` says it.
String _describe(StoreAudience audience) => audience.lines.join('\n');

/// Why the package is not one of this app, or null when it is.
///
/// Microsoft would refuse it too, after the upload, in a submission that is
/// then in the way of the next one.
String? _identityMismatch(Map<String, dynamic> app, PackageIdentity package) {
  for (final (what, theirs, ours) in [
    ('name', app['packageIdentityName'], package.name),
    ('publisher', app['publisherName'], package.publisher),
  ]) {
    if (theirs is String && theirs.isNotEmpty && theirs != ours) {
      return 'the package is not this app\'s: its $what is "$ours", and the '
          'Store expects "$theirs"';
    }
  }
  return null;
}

/// Throws unless [submission] has a price that can be sent back.
///
/// The whole document is replaced, price included. Microsoft takes one without
/// a price id and makes the app free, and refuses `Base`, which is what it
/// reports for an app priced per market. Its own CLI stops for the same ones.
void _requirePrice(Map<String, dynamic> submission) {
  final pricing = submission['pricing'];
  final id = pricing is Map ? pricing['priceId'] : null;
  if (id is! String || id.trim().isEmpty || id.toLowerCase() == 'base') {
    throw MicrosoftStoreException(
      'the Microsoft Store reports '
      '${id is String && id.trim().isNotEmpty ? 'the price "$id"' : 'no price'}'
      ' for this app, which cannot be sent back. Going on could make the app '
      'free, so nothing was submitted.\n'
      '  Submit this release in Partner Center. Its Packages page can copy the '
      'package from the flight.',
    );
  }
}

/// [language] as the file beside [changelog] for it is spelled.
///
/// Microsoft writes `de-de` where the other stores, and so the file names, have
/// `de-DE`. Without this, a translation would be passed over on a file system
/// that tells the two apart, and only there.
String _asInFileName(String language, String changelog) =>
    localeChangelogsBeside(changelog).keys.firstWhere(
      (o) => o.toLowerCase() == language.toLowerCase(),
      orElse: () => language,
    );

/// The listing of each language in [submission].
Map<String, Map<String, dynamic>> _languages(Map<String, dynamic> submission) {
  final listings = submission['listings'];
  if (listings is! Map<String, dynamic> ||
      listings.isEmpty ||
      listings.values.any(
        (o) => o is! Map || o['baseListing'] is! Map<String, dynamic>,
      )) {
    throw MicrosoftStoreException(
      'the Microsoft Store answered with a listing this tool cannot read, so '
      '"What\'s new" cannot be written',
    );
  }
  return listings.cast<String, Map<String, dynamic>>();
}

/// The part that writes.
class _Upload {
  _Upload({
    required this.cmd,
    required this.store,
    required this.appId,
    required this.flightId,
    required this.isNew,
    required this.package,
    required this.out,
    required this.err,
    required this.pollEvery,
    required this.pollFor,
  });

  static const _attempts = 3;

  final MicrosoftWrite cmd;
  final MicrosoftStoreClient store;
  final String appId;

  /// Null for the public.
  final String? flightId;

  /// Whether the flight has never published anything.
  ///
  /// Such a flight exists only as long as its first submission: deleting that
  /// one deletes the flight, through the API as in Partner Center. So it is
  /// filled in, and never deleted.
  final bool isNew;
  final _Package package;
  final StringSink out;
  final StringSink err;
  final Duration pollEvery;
  final Duration pollFor;

  /// Whether the API may touch [pending]. It says so only by the address.
  Future<bool> canReplace(StoreSubmission pending) async =>
      (await store.draft(appId, pending.id, flightId: flightId)).address !=
      null;

  /// Everything from the first write on.
  Future<int> send({
    required StoreSubmission? replacing,
    required String Function(String language)? whatsNew,
    required void Function() record,
  }) async {
    final temporary = Directory.systemTemp.createTempSync('cux_ship_msix');
    try {
      final archive = await _archive(temporary);
      final found = replacing == null ? null : await _checkUnchanged(replacing);
      record();
      final first = isNew ? found : null;
      if (replacing != null && first == null) {
        await store.deleteSubmission(appId, replacing.id, flightId: flightId);
        out.writeln('==> deleted the pending submission');
      }
      final draft = first ?? await _create();
      try {
        final address = draft.address;
        if (address == null) {
          throw MicrosoftStoreException(
            'the Microsoft Store gave a draft without an address to upload to',
          );
        }
        await store.updateSubmission(
          appId,
          draft.id,
          _filledIn(draft.document, emptied: first != null, whatsNew: whatsNew),
          flightId: flightId,
        );
        await _transfer(address, archive);
        await _commit(draft.id);
      } on Object {
        await _discard(draft.id);
        rethrow;
      }
      // Not at once: the state may be a moment behind the commit, and `draft`
      // is read as a failure. Microsoft's own CLI waits here too.
      await Future<void>.delayed(pollEvery);
      return await waitForCommit(draft.id);
    } finally {
      temporary.deleteSync(recursive: true);
    }
  }

  /// Throws unless [seen] is still what was found and confirmed. Answering the
  /// question can take a person a while, and somebody may have committed the
  /// draft in Partner Center by then.
  Future<StoreDraft> _checkUnchanged(StoreSubmission seen) async {
    final draft = await store.draft(appId, seen.id, flightId: flightId);
    final now = StoreSubmission.fromJson(draft.document);
    if (now.state != seen.state || now.isEmpty != seen.isEmpty) {
      throw MicrosoftStoreException(
        'the pending submission changed in the meantime, and is now '
        '${now.state.says}. Nothing was deleted or sent.',
      );
    }
    return draft;
  }

  /// The package in a zip of its own, which is how the Store takes it. Not
  /// compressed, since a package is a compressed zip already.
  Future<File> _archive(Directory directory) async {
    final path = p.join(directory.path, 'upload.zip');
    final zip = ZipFileEncoder()..create(path);
    await zip.addFile(package.file, package.storeName, ZipFileEncoder.store);
    await zip.close();
    return File(path);
  }

  /// Makes the draft. After a failure that may have made one, it looks before
  /// it asks again.
  Future<StoreDraft> _create() async {
    for (var attempt = 1; ; attempt++) {
      try {
        return await store.createSubmission(appId, flightId: flightId);
      } on MicrosoftStoreException catch (e) {
        if (e.isRefusal) {
          rethrow;
        }
        final now = await readStoreAudience(store, appId, flight: flightId);
        if (now.pending != null) {
          // Ours, or somebody else's from the same moment. It cannot be told.
          throw MicrosoftStoreException(
            '${e.message}\n'
            '  There is a draft now, probably from this run. If nobody else is '
            'working on it, run this again with --replace-pending.',
          );
        }
        if (attempt == _attempts) {
          rethrow;
        }
      }
    }
  }

  /// [draft] with this package in it, instead of the ones it replaces.
  ///
  /// The draft is a copy of what was published last, so everything that decides
  /// who gets it and when is set here rather than taken over. With [emptied]
  /// it is a leftover instead, and none of its packages stay.
  Map<String, dynamic> _filledIn(
    Map<String, dynamic> draft, {
    required bool emptied,
    required String Function(String language)? whatsNew,
  }) {
    if (flightId == null) {
      _requirePrice(draft);
    }
    final key = flightId == null ? 'applicationPackages' : 'flightPackages';
    final packages = draft[key];
    if (packages is! List || packages.any((o) => o is! Map<String, dynamic>)) {
      throw MicrosoftStoreException(
        'the Microsoft Store made a draft with a list of packages this tool '
        'cannot read',
      );
    }
    final options = draft['packageDeliveryOptions'];
    final rollout = options is Map ? options['packageRollout'] : null;
    return {
      ...draft,
      if (whatsNew != null) ...{
        'listings': {
          for (final MapEntry(key: language, value: listing) in _languages(
            draft,
          ).entries) ...{
            language: {
              ...listing,
              'baseListing': {
                ...listing['baseListing'] as Map<String, dynamic>,
                'releaseNotes': whatsNew(language),
              },
              // Listings of their own for Windows 8, which old apps still have.
              if (listing['platformOverrides']
                  case final Map<String, dynamic> overrides) ...{
                'platformOverrides': {
                  for (final MapEntry(:key, :value) in overrides.entries) ...{
                    key: value is Map && value.containsKey('releaseNotes')
                        ? {...value, 'releaseNotes': whatsNew(language)}
                        : value,
                  },
                },
              },
            },
          },
        },
      },
      key: [
        for (final old in packages.cast<Map<String, dynamic>>()) ...[
          // One that never arrived is not there to be deleted, and its file
          // would be missing from the zip. Microsoft's own CLI drops it too.
          if (old['fileStatus'] != 'PendingUpload') ...[
            {
              ...old,
              if (emptied || package.replaces(StorePackage.fromJson(old))) ...{
                'fileStatus': 'PendingDelete',
              },
            },
          ],
        ],
        {
          'fileName': package.storeName,
          'fileStatus': 'PendingUpload',
          'minimumDirectXVersion': 'None',
          'minimumSystemRam': 'None',
        },
      ],
      // A partial rollout would be inherited, and most devices would then not
      // get the build without anybody having said so.
      if (options is Map<String, dynamic> &&
          rollout is Map<String, dynamic>) ...{
        'packageDeliveryOptions': {
          ...options,
          'packageRollout': {...rollout, 'isPackageRollout': false},
        },
      },
      // The API has no "publish now" for one that waits to be published by
      // hand.
      'targetPublishMode': 'Immediate',
    };
  }

  Future<void> _transfer(UploadAddress address, File archive) async {
    var quarter = 0;
    await store.uploadArchive(
      address,
      archive,
      onProgress: (sent, total) {
        final now = sent * 4 ~/ total;
        if (now > quarter) {
          quarter = now;
          out.writeln(
            '    uploaded ${now * 25}% of '
            '${(total / 1000000).toStringAsFixed(1)} MB',
          );
        }
      },
    );
  }

  /// Commits the draft. After a lost answer it looks before it asks again.
  Future<void> _commit(String id) async {
    for (var attempt = 1; ; attempt++) {
      try {
        await store.commitSubmission(appId, id, flightId: flightId);
        return;
      } on MicrosoftStoreException catch (e) {
        if (e.isRefusal) {
          rethrow;
        }
        if ((await _status(id)).state != SubmissionState.draft) {
          return;
        }
        if (attempt == _attempts) {
          rethrow;
        }
      }
    }
  }

  Future<StoreSubmission> _status(String id) async => StoreSubmission.fromJson({
    ...await store.submissionStatus(appId, id, flightId: flightId),
    'id': id,
  });

  /// Deletes the draft this run made, so that it is not in the way of the next
  /// one. Never throws: what went wrong before is what has to be reported.
  Future<void> _discard(String id) async {
    try {
      // A commit whose answer was lost may have arrived since.
      final state = (await _status(id)).state;
      if (state == SubmissionState.draft && isNew) {
        err.writeln(
          '==> kept the draft, since the flight would go with it. The next '
          'upload may need --replace-pending.',
        );
        return;
      }
      if (state == SubmissionState.draft) {
        await store.deleteSubmission(appId, id, flightId: flightId);
        err.writeln('==> deleted the draft again');
        return;
      }
      err.writeln('==> left the submission alone, since it is ${state.says}');
    } on MicrosoftStoreException catch (e) {
      err.writeln(
        '==> could not delete the draft, so the next run may need '
        '--replace-pending: ${e.message}',
      );
    }
  }

  /// Waits until Microsoft has taken the package or turned it down.
  ///
  /// Not until testers have it: certification takes days.
  Future<int> waitForCommit(String id) async {
    out.writeln('==> waiting for Microsoft to accept the package');
    final waited = Stopwatch()..start();
    while (true) {
      final StoreSubmission submission;
      try {
        submission = await _status(id);
      } on MicrosoftStoreException catch (e) {
        throw MicrosoftStoreException(
          'the package was sent, and whether Microsoft accepted it is not '
          'known: '
          '${e.message}\n'
          '  Run the same command again to ask.',
        );
      }
      final state = submission.state;
      if (state.isAccepted) {
        out.writeln(
          '==> Microsoft accepted ${package.version}, and it is ${state.says}. '
          '`cux_ship microsoft status` says when '
          '${flightId == null ? 'it is public' : 'testers have it'}.',
        );
        return 0;
      }
      // A draft again, after it was committed, is a failure on Microsoft's side
      // that never becomes anything else. Its own PowerShell module says so.
      if (state == SubmissionState.failed ||
          state == SubmissionState.canceled ||
          state == SubmissionState.draft) {
        err.writeln(
          [
            'cux_ship microsoft ${cmd.name}: Microsoft did not accept the package: '
                '${submission.rawState}',
            for (final problem in submission.problems) ...['  $problem'],
            for (final report in submission.reports) ...[
              '  certification report: $report',
            ],
            '  The submission is still there. Pass --replace-pending to the '
                'next run.',
          ].join('\n'),
        );
        return 1;
      }
      if (waited.elapsed >= pollFor) {
        err.writeln(
          'cux_ship microsoft ${cmd.name}: after ${pollFor.inMinutes} minutes the '
          'package is still ${state.says} (${submission.rawState}). It was '
          'sent; run the same command again to go on waiting.',
        );
        return 1;
      }
      await Future<void>.delayed(pollEvery);
    }
  }
}
