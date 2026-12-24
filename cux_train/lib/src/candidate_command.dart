/// What every verb about one release candidate has to do before it can start.
///
/// **Extracted on the second verb rather than the first, which is the right
/// time.** `status` needed a table, a build and a release; so does `ready`, and
/// so will `production`. One of those three is not plumbing: the ledger is
/// keyed on the build *and* the version, and it is keyed on the version because
/// a previous commit found that `--release` was a label nothing checked. A verb
/// that built its own ledger and passed only the build would reopen that hole
/// quietly — the grid would render, the numbers would be real, and the header
/// would name a release nothing had verified. [ledgerFor] is the one call, so
/// there is one place for that to be right.
///
/// **It is a base class and not a mixin**, because the three options are
/// declared in a constructor body and a mixin has none. A mixin could offer a
/// method that adds them, and then every verb's constructor would have to
/// remember to call it — a verb that forgot would parse, and refuse `--build`
/// as an option nobody declared.
library;

import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:cux_buildnumber/cux_buildnumber.dart' show fetchArgs, refsNotes;
import 'package:cux_ship/provenance.dart' show Git;
import 'package:path/path.dart' as p;
import 'package:yaml/yaml.dart';

import 'destinations.dart';
import 'promotion_ledger.dart';
import 'promotion_record.dart';

/// The default name of the file the destination table lives in.
///
/// **A sibling file, and §4 settles that it stays one for now.** The natural
/// home is a `train:` block in `.cux-ship.yaml`, beside the `tag` config whose
/// namespace the records must agree with — but `cux_ship`'s `_checkKeys`
/// *throws* on an unknown key, and it is read before every command, so a
/// `train:` block would fail every upload in a consumer's CI until the release
/// that learns the word. That release does not exist yet and may never be cut,
/// which §4 records as "a tolerable end state rather than a broken one".
const String defaultTableFile = '.cux-train.yaml';

/// Where a verb's build comes from when `--build` is not given.
///
/// **Two sources, and which one is the verb's, never a fallback between
/// them.** Each answers a different question, and a verb that asked the second
/// when the first had no answer would be running for a build it was not about
/// — absence and a wrong answer looking alike, which is the failure the flag
/// was made required to prevent.
enum CandidateBuildSource {
  /// The number git-buildnumber allocated for HEAD.
  ///
  /// `internal`'s, because that stage is about the commit it is run on: it
  /// dispatches HEAD and builds HEAD. Read, never claimed — allocating pushes
  /// a ref, and that happens before the gates and the confirmation.
  head,

  /// The newest build of the release that finished `internal`: recorded by
  /// every destination that records there, and refused by none.
  ///
  /// Every later verb's, because they promote what that stage sent. **Not the
  /// newest `uploaded/` tag**, which is what the donor reads: in a consumer
  /// whose every push to `main` uploads a development build, that tag is
  /// routinely one nobody is releasing. A `promoted/…/internal/` record is only
  /// ever written by a run of this train.
  recordedAtInternal,
}

/// A verb that is about one build of one release.
///
/// Subclasses implement [Command.run] and call [refuseStrayArguments],
/// [readTable], [candidateBuild], [candidateRelease] and [ledgerFor]; nothing
/// here writes to [output] or decides an exit code.
abstract class CandidateCommand extends Command<void> {
  CandidateCommand({
    StringSink? output,
    String? root,
    Git Function(String)? openGit,
    Map<String, String>? environment,
  }) : output = output ?? stdout,
       root = root ?? Directory.current.path,
       _openGit = openGit ?? Git.new,
       _environment = environment ?? Platform.environment {
    argParser
      ..addOption(
        'build',
        valueHelp: 'N',
        help:
            'The build this run is about. `internal` defaults to HEAD\'s '
            'git-buildnumber, which it always fetches first: the remote\'s '
            'numbers replace any allocated here and never pushed. Every '
            'other verb defaults to the newest build of the release that '
            'finished internal.',
      )
      ..addOption(
        'release',
        valueHelp: 'X.Y.Z',
        help:
            'The release this run is about. Defaults to the version in the '
            'app\'s pubspec.yaml.',
      )
      ..addOption(
        'table',
        valueHelp: 'PATH',
        defaultsTo: defaultTableFile,
        help: 'The destination table to read.',
      );
  }

  /// Where this verb's result goes. A test passes a buffer.
  final StringSink output;

  /// The directory the table is resolved against and the refs are read from.
  final String root;

  final Git Function(String) _openGit;

  /// The variables the defaults follow. A test passes its own; null means the
  /// process's.
  final Map<String, String> _environment;

  /// Where this verb's build comes from when `--build` is not given.
  ///
  /// [CandidateBuildSource.recordedAtInternal] unless a verb says otherwise;
  /// `internal` is the one that does.
  CandidateBuildSource get buildSource =>
      CandidateBuildSource.recordedAtInternal;

  /// The git handle for [directory], through whatever this command was given.
  ///
  /// **Everything that touches git goes through here**, because the injection
  /// is only worth having if it covers the whole of it. `ledgerFor` used this
  /// while the verbs that *write* constructed `Git(root)` themselves, so a
  /// caller substituting a handle got the reads and not the writes — a split
  /// that is invisible until something relies on it.
  Git gitAt(String directory) => _openGit(directory);

  /// What `--build` may be spelled as: decimal, optionally signed.
  static final _digits = RegExp(r'^-?[0-9]+$');

  /// Refuses a word after the flags, because `package:args` would drop it.
  ///
  /// A leaf command is handed its positional arguments and nothing checks that
  /// it read them, so `status --build N --release V production` printed the
  /// whole grid and exited 0 with `production` ignored — the "flag that would
  /// do nothing" the plan refuses, in the one spelling the parser does not
  /// refuse for us. It matters more on a verb that acts than it did on
  /// `status`: a dropped `--store`-shaped word reads as a narrowed run.
  void refuseStrayArguments() {
    final stray = argResults!.rest;
    if (stray.isNotEmpty) {
      usageException(
        '$name takes no arguments besides its flags, and was given '
        '`${stray.join(' ')}`.',
      );
    }
  }

  /// The destination table named by `--table`, parsed.
  DestinationTable readTable() {
    final path = argResults!['table'] as String;
    // **Resolved against the same root the refs are read from.** The table
    // declares the destinations and the refs record what happened at them, so
    // a run that took those two from different places would report one
    // repository's progress against another's list of destinations — and
    // nothing in the output would say so. Ordinarily they are the same
    // directory, because the launcher sits at the repository root; the two
    // only come apart when a caller passes a root, which is exactly when
    // getting it wrong would be silent.
    //
    // **The root is a directory, not the repository's top level.** Git walks
    // upwards from it and this does not, so from a subdirectory the refs are
    // found and the default table is not. That fails by name, below, rather
    // than silently — unless the subdirectory holds a table of its own.
    final resolved = p.isAbsolute(path) ? path : p.join(root, path);
    if (Directory(resolved).existsSync()) {
      // `File.existsSync` is false for a directory, so without this the
      // message below would tell the operator to write a file where a
      // directory already is.
      throw DestinationTableException(
        '$path is a directory, and the destination table is a file. Name the '
        'file with --table.',
      );
    }
    final file = File(resolved);
    if (!file.existsSync()) {
      // **Named as a table problem rather than as a usage error**, because the
      // path is usually right and the file is usually missing: the default is
      // a file the consumer has to write, and on the day the train is first
      // run in a repository it does not exist yet. A 64 here would tell an
      // operator they typed the command wrong when they did not.
      throw DestinationTableException(
        '$path does not exist. The destination table is the one thing the '
        'train cannot work out for itself — it is the list of places a '
        'release goes. Write it there, or name another file with --table.',
      );
    }
    final String yaml;
    try {
      yaml = file.readAsStringSync();
    } on FileSystemException catch (error) {
      // A file that exists and cannot be read — no permission, or bytes that
      // are not UTF-8. `cli.dart` maps the table's exception onto a sentence
      // and knows nothing about `dart:io`'s, so it is translated here.
      throw DestinationTableException(
        '$path could not be read: ${error.message}',
      );
    }
    return DestinationTable.parse(yaml, source: path);
  }

  /// The build named by `--build`, or the one [buildSource] finds for
  /// [version].
  ///
  /// [version] is [candidateRelease]'s answer, so that is asked first: a build
  /// recorded at internal is looked for under the release it belongs to.
  /// [table] says which destinations have to have recorded it.
  int candidateBuild({
    required String version,
    required DestinationTable table,
  }) {
    final declared = argResults!['build'] as String?;
    if (declared == null) {
      return switch (buildSource) {
        CandidateBuildSource.head => _headBuild(),
        CandidateBuildSource.recordedAtInternal => _recordedBuild(
          version,
          table,
        ),
      };
    }
    // **The digits are checked before they are parsed**, for the reason
    // `PromotionRecord.parse` gives: `int.tryParse` reads `0x10` as sixteen,
    // and a run for build 16 is not what anybody who typed that meant. The
    // sign and a zero are let through on purpose — what consumes the number
    // refuses a build below 1 itself, and narrowing them here would make that
    // guard unreachable from the command line.
    final build = _digits.hasMatch(declared) ? int.tryParse(declared) : null;
    if (build == null) {
      usageException('--build must be a number, and `$declared` is not one.');
    }
    return build;
  }

  /// The number git-buildnumber allocated for HEAD, after asking the remote.
  ///
  /// **Fetched first, as `buildnumber get` does**, because the numbers live
  /// in refs a default clone does not carry: a checkout that has not fetched
  /// them would report every commit as unnumbered, and the advice that
  /// follows — claim one — would then allocate a second number for a commit
  /// that already has one.
  ///
  /// The fetch arguments and the notes ref are `cux_buildnumber`'s own, so the
  /// layout is written down in one place. The remote follows its environment
  /// too: `GIT_FETCH_REMOTE`, then `GIT_REMOTE`, then `origin`.
  ///
  /// **It runs under `--dry-run` too, and it is a forced fetch**: a number
  /// allocated here and never pushed is replaced by what the remote holds.
  /// That is `buildnumber get`'s rule, that the remote is the authority, and a
  /// dry run that skipped it could name a different build than the run it
  /// rehearses.
  int _headBuild() {
    final git = _openGit(root);
    final remote = _fetchRemote();
    final shallow =
        git.run(['rev-parse', '--is-shallow-repository'], allowFailure: true) ==
        'true';
    if (!git.ok(fetchArgs(remote: remote, shallow: shallow))) {
      usageException(
        '$name needs the build it is about, and without --build it asks '
        'git-buildnumber for HEAD\'s — which needs a fetch from `$remote`, '
        'and that failed. Pass --build N, or try again once `$remote` '
        'answers.',
      );
    }
    final note = git.run([
      'notes',
      '--ref=$refsNotes',
      'show',
      'HEAD',
    ], allowFailure: true);
    if (note.isEmpty) {
      usageException(
        '$name needs the build it is about, and HEAD has no build number: '
        'git-buildnumber has allocated none for it, here or on `$remote`. '
        'Claim one with `buildnumber generate`, or pass --build N.',
      );
    }
    final build = _digits.hasMatch(note) ? int.tryParse(note) : null;
    if (build == null) {
      usageException(
        'HEAD\'s build-number note reads `$note`, which is not a number. Pass '
        '--build N.',
      );
    }
    return build;
  }

  /// `cux_buildnumber`'s fetch remote, read from the same variables it reads.
  String _fetchRemote() {
    for (final key in const ['GIT_FETCH_REMOTE', 'GIT_REMOTE']) {
      final value = _environment[key];
      if (value != null && value.isNotEmpty) {
        return value;
      }
    }
    return 'origin';
  }

  /// The newest build of [version] that finished `internal`: every destination
  /// in [table] that records there has it, and none refused it.
  ///
  /// **Every destination, not any.** `internal --store direct:macos` run from
  /// a `main` that has moved on records one destination at a newer number, and
  /// taking the newest record would make that the candidate for all the
  /// others, which never had the build. A re-cut that stopped halfway is the
  /// same case, and leaves the build before it as the default.
  ///
  /// **A `wait` row is not asked for**, because nothing the wait sees is
  /// recorded: requiring its tag would leave a consumer with one such row
  /// without a default for good. A `none` row has nothing to record either.
  ///
  /// **One refusal rules the build out, whatever else is recorded.** The
  /// ledger lets a refusal beat a hand-over at the same destination, so a
  /// build with both reads as refused in the grid, and promoting it onward is
  /// the one thing that record exists to stop.
  int _recordedBuild(String version, DestinationTable table) {
    final recording = {
      for (final destination in table.destinations)
        if (switch (destination.stepAt(Stage.internal).kind) {
          StepKind.ship || StepKind.run || StepKind.manual => true,
          StepKind.wait || StepKind.none => false,
        })
          destination.name,
    };
    if (recording.isEmpty) {
      usageException(
        '$name needs the build it is about, and no destination in the table '
        'records one at internal: every internal step is `wait` or `none`. '
        'Pass --build N.',
      );
    }

    final recorded = <int, Set<String>>{};
    final refused = <int, Set<String>>{};
    for (final ref in promotionRefs(_openGit(root))) {
      final record = PromotionRecord.parse(ref, source: 'git tag');
      if (record.stage != Stage.internal || record.version != version) {
        continue;
      }
      final builds = switch (record.outcome) {
        PromotionOutcome.handedOver => recorded,
        PromotionOutcome.attemptedAndRefused => refused,
      };
      (builds[record.build] ??= {}).add(record.destination);
    }

    final newestFirst = {...recorded.keys, ...refused.keys}.toList()
      ..sort((a, b) => b.compareTo(a));
    if (newestFirst.isEmpty) {
      usageException(
        '$name needs the build it is about, and no build of $version has a '
        'record at internal in this checkout — there is no '
        '`promoted/<destination>/internal/v$version+N` tag. Run `internal` '
        'first, fetch the tags if it ran elsewhere, or pass --build N.',
      );
    }
    for (final build in newestFirst) {
      if (!refused.containsKey(build) &&
          (recorded[build] ?? const {}).containsAll(recording)) {
        return build;
      }
    }

    // The newest one is named, with what it lacks, because it is nearly always
    // the build the operator had in mind.
    final newest = newestFirst.first;
    final refusals = refused[newest];
    // Nothing in this package clears a refusal, so running `internal` again
    // for the same build is not offered as a way out of one.
    final problem = refusals != null
        ? 'was refused by ${refusals.join(', ')}. Run `internal` for a new '
              'build'
        : 'has no record from '
              '${recording.difference(recorded[newest]!).join(', ')}. Finish '
              '`internal` for it';
    usageException(
      '$name needs the build it is about, and no build of $version has '
      'finished internal in this checkout. The newest with a record there, '
      '$newest, $problem, fetch the tags if that ran elsewhere, or pass '
      '--build N.',
    );
  }

  /// The release named by `--release`, or the app's pubspec version.
  String candidateRelease() {
    final declared = argResults!['release'] as String?;
    if (declared == null) {
      return _pubspecRelease();
    }
    if (declared.trim().isEmpty) {
      // An empty value is somebody's typing, not an absence: a shell variable
      // that expanded to nothing. Reading the pubspec instead would run for a
      // release they did not name.
      usageException(
        '--release was given an empty value. Name the release — --release '
        'X.Y.Z — or leave the flag out to read it from pubspec.yaml.',
      );
    }
    // **Trimmed, because the whitespace was reaching the comparison.** Only an
    // all-whitespace value was refused above, so `--release '1.9.13 '` — a
    // shell quoting slip — printed a header with a stray space in it and then
    // failed to match `v1.9.13+2196`, reporting a release with records as one
    // with none. Trimming is not guessing at what was meant: there is no
    // version whose name has a space at either end.
    return declared.trim();
  }

  /// The version in the app's `pubspec.yaml`, without its `+build`.
  ///
  /// **The app is found the way `cux_ship` finds it**, by [_appDir]. Read here
  /// rather than through `cux_ship`, which does not export its project
  /// resolution, and with its pattern for the line, so the two cannot
  /// disagree about what `version: 1.9.13+167` names.
  ///
  /// **The `+build` half is dropped, not used.** It is the pubspec's own
  /// counter, which a consumer with git-buildnumber does not ship under:
  /// AuthPass's reads 167 where its builds are numbered in the two thousands.
  String _pubspecRelease() {
    final repository = _repositoryRoot();
    final appDir = _appDir(repository);
    final pubspec = File(p.join(repository, appDir, 'pubspec.yaml'));
    final where = p.join(appDir, 'pubspec.yaml');
    if (!pubspec.existsSync()) {
      usageException(
        '$name needs the release it is about, and without --release it reads '
        'the version from $where — which does not exist. Pass --release '
        'X.Y.Z, or declare the app\'s directory as `app-dir` in '
        '.cux-ship.yaml.',
      );
    }
    final match = _versionLine.firstMatch(pubspec.readAsStringSync());
    if (match == null) {
      usageException(
        '$name needs the release it is about, and $where has no '
        '`version: X.Y.Z` line to read it from. Pass --release X.Y.Z.',
      );
    }
    final version = match.group(1)!;
    if (buildSource == CandidateBuildSource.head &&
        argResults!['build'] == null) {
      _refuseUncommittedRelease(version, where: where);
    }
    return version;
  }

  /// Refuses a [version] that HEAD's pubspec does not have.
  ///
  /// **Only where the build is HEAD's as well.** The two are then one answer
  /// about one commit, and a version bumped but not committed would put the
  /// next release's name on the previous one's number.
  void _refuseUncommittedRelease(String version, {required String where}) {
    // Git spells a path inside a commit with forward slashes everywhere.
    final path = p.split(where).join('/');
    final committed = _versionLine
        .firstMatch(
          _openGit(root).run(['show', 'HEAD:$path'], allowFailure: true),
        )
        ?.group(1);
    if (committed != version) {
      usageException(
        '$where says $version here and ${committed ?? 'no version'} in HEAD, '
        'and $name takes its build number from HEAD. Commit the change, or '
        'pass --release X.Y.Z.',
      );
    }
  }

  /// `cux_ship`'s pattern for the pubspec's version line.
  static final _versionLine = RegExp(
    r'^version:\s*([0-9]+\.[0-9]+\.[0-9]+)(?:\+([0-9]+))?',
    multiLine: true,
  );

  /// The repository's top level, which is what `cux_ship` resolves against, or
  /// [root] outside a repository.
  String _repositoryRoot() {
    final top = _openGit(
      root,
    ).run(['rev-parse', '--show-toplevel'], allowFailure: true);
    return top.isEmpty ? root : top;
  }

  /// The app's directory relative to [repository], or `''` for the repository
  /// itself.
  ///
  /// **`cux_ship`'s order and `cux_ship`'s refusals**: `CUX_SHIP_APP_DIR`,
  /// then `app-dir` in `.cux-ship.yaml`, then the repository, and a directory
  /// that is missing or outside it is refused rather than passed over. Falling
  /// back to the root there would read some other package's version and name a
  /// release with it.
  String _appDir(String repository) {
    final fromEnv = _environment['CUX_SHIP_APP_DIR'];
    final fromConfig = fromEnv == null || fromEnv.isEmpty;
    final declared = fromConfig ? _configuredAppDir(repository) : fromEnv;
    if (declared == null || declared.isEmpty) {
      return '';
    }
    final source = fromConfig
        ? 'app-dir in .cux-ship.yaml'
        : 'CUX_SHIP_APP_DIR';
    final directory = Directory(p.normalize(p.join(repository, declared)));
    if (!directory.existsSync()) {
      usageException(
        '$source names `$declared`, and there is no such directory. Correct '
        'it, or pass --release X.Y.Z.',
      );
    }
    // Compared with symlinks resolved on both sides, because git reports a
    // real path and a temp directory on macOS is reached through a link.
    final top = Directory(repository).resolveSymbolicLinksSync();
    final resolved = directory.resolveSymbolicLinksSync();
    if (p.equals(top, resolved)) {
      return '';
    }
    if (!p.isWithin(top, resolved)) {
      usageException(
        '$source names `$declared`, which is outside the repository. Correct '
        'it, or pass --release X.Y.Z.',
      );
    }
    return p.relative(resolved, from: top);
  }

  /// `app-dir` as `.cux-ship.yaml` declares it, or null when it does not.
  String? _configuredAppDir(String repository) {
    final config = File(p.join(repository, '.cux-ship.yaml'));
    if (!config.existsSync()) {
      return null;
    }
    final Object? yaml;
    try {
      yaml = loadYaml(config.readAsStringSync());
    } on YamlException catch (error) {
      usageException(
        '.cux-ship.yaml could not be read for its app-dir: ${error.message}. '
        'Pass --release X.Y.Z.',
      );
    }
    // An empty file, or one with every key commented out.
    if (yaml == null) {
      return null;
    }
    if (yaml is YamlMap) {
      final declared = yaml['app-dir'];
      if (declared is String?) {
        return declared;
      }
    }
    usageException(
      '.cux-ship.yaml has to be a mapping whose app-dir is a string, and this '
      'one is not. Correct it, or pass --release X.Y.Z.',
    );
  }

  /// Every promotion record for [build] of [version], read from [root].
  ///
  /// **Both halves, so that `--release` is checked rather than printed.** The
  /// ledger used to be keyed on the build alone, which made that flag a label:
  /// a record for build 2196 of 1.9.13 was reported under whatever version the
  /// operator typed, and the one line that says which release the numbers
  /// belong to was the part nothing verified. It is one call here because a
  /// second verb reaching for `PromotionLedger.forBuild` itself is how that
  /// comes back.
  PromotionLedger ledgerFor({required int build, required String version}) =>
      PromotionLedger.forBuild(
        promotionRefs(_openGit(root)),
        build: build,
        version: version,
        source: 'git tag',
      );
}

/// Every promotion ref in the repository [git] is open on, without `refs/tags/`.
///
/// **The patterns come from [PromotionOutcome], never from two string literals
/// here.** The ledger insists that every ref it is handed parses, and it counts
/// what the finish rule waits on — so a namespace this function forgets to ask
/// for is not a missing row in a report, it is a destination the finish rule
/// stops waiting on. A third outcome added to that enum has to reach this call
/// without anybody remembering to come here, which is why the list is derived
/// rather than written out.
List<String> promotionRefs(Git git) {
  final patterns = [
    for (final namespace in PromotionOutcome.namespaces) '$namespace/*',
  ];
  final listed = git.run(['tag', '-l', ...patterns]);
  return [
    for (final line in listed.split('\n'))
      if (line.trim().isNotEmpty) line.trim(),
  ];
}
