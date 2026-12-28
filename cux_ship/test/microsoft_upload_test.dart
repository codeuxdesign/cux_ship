// SPDX-License-Identifier: Apache-2.0
//
// Uploading to a package flight, against a server that behaves as Microsoft
// documents: one pending submission at a time, a draft that is a copy of what
// was published last, and a commit that fails when the zip lacks a file the
// submission lists. That a flight goes with its first draft, and what a draft
// made in Partner Center answers, was seen on a real account.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cux_ship/runner.dart' show uploadRecordFor;
import 'package:cux_ship/src/microsoft/store_client.dart';
import 'package:cux_ship/src/microsoft/upload.dart';
import 'package:cux_ship/src/release.dart' show ReleaseException;
import 'package:test/test.dart';

import 'cli_snapshot.dart';

const _appId = '9TESTAPP';
const _storeName = '1234Example.App_2.0.2196.0_x64.msix';
const _signature = 'c2ln+bmF0/dXJl';

typedef _Json = Map<String, Object?>;

class _FakeStore {
  _FakeStore._(this._server) {
    unawaited(_server.forEach(_answer));
  }

  static Future<_FakeStore> start() async =>
      _FakeStore._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  String get host => 'http://${_server.address.host}:${_server.port}';
  Future<void> stop() => _server.close(force: true);

  /// The requests that change something, as `METHOD what`.
  final writes = <String>[];

  /// The one flight, and its submissions.
  _Json? published;
  _Json? pending;

  /// The public submissions.
  _Json? publicPublished;
  _Json? publicPending;

  /// Whether [pending] comes without an upload address, as one made in Partner
  /// Center does.
  bool withoutAddress = false;
  var _made = 0;

  /// What the commit moves through, one step for each time it is asked.
  List<String> afterCommit = ['CommitStarted', 'PreProcessing'];

  /// Answers a request matching the key in place of the real one, once each.
  /// `after` does what was asked first, as when only the answer is lost.
  final instead = <String, List<({int status, String body, bool after})>>{};

  void failOnce(String what, int status, {bool after = false, String? body}) {
    instead.putIfAbsent(what, () => []).add((
      status: status,
      body: body ?? '{"message":"injected"}',
      after: after,
    ));
  }

  final _blocks = <String, Uint8List>{};
  Uint8List? blob;

  /// How long after the commit the state was first asked for.
  final _sinceCommit = Stopwatch();
  Duration? firstAsked;
  final blobAuthorizations = <String?>[];
  int largestBlock = 0;

  /// The draft as last sent, whether or not anything came of it.
  _Json? sent;

  _Json submission(String id, String status, List<_Json> packages) => {
    'id': id,
    'flightId': 'f1',
    'status': status,
    'statusDetails': {
      'errors': <Object?>[],
      'warnings': <Object?>[],
      'certificationReports': <Object?>[],
    },
    'flightPackages': packages,
    'packageDeliveryOptions': {
      'packageRollout': {
        'isPackageRollout': true,
        'packageRolloutPercentage': 10.0,
      },
      'isMandatoryUpdate': false,
    },
    'targetPublishMode': 'Manual',
    'notesForCertification': 'a note',
    'fieldNobodyKnows': 7,
  };

  /// A public submission, as Microsoft answers with one.
  _Json publicSubmission(
    String id,
    String status,
    List<_Json> packages, {
    Object? pricing = const {'priceId': 'Tier1012', 'sales': <Object?>[]},
  }) {
    final common = submission(id, status, [])
      ..remove('flightId')
      ..remove('flightPackages');
    return {
      ...common,
      'applicationPackages': packages,
      'pricing': pricing,
      'visibility': 'Public',
      'listings': {
        for (final language in ['en-us', 'de-de']) ...{
          language: {
            'baseListing': {
              'title': 'Test App',
              'description': 'in $language',
              'releaseNotes': 'what the last release said',
            },
            'platformOverrides': <String, Object?>{},
          },
        },
      },
    };
  }

  Future<void> _answer(HttpRequest request) async {
    final body = await request.fold(
      BytesBuilder(),
      (all, part) => all..add(part),
    );
    final bytes = body.takeBytes();
    final what = _name(request);
    if (request.method != 'GET' && what != 'token') {
      writes.add(what);
    }
    final injected = instead[what]?.firstOrNull;
    int status;
    Object? answer;
    if (injected != null && !injected.after) {
      (status, answer) = (injected.status, injected.body);
    } else {
      (status, answer) = _do(request, what, bytes);
    }
    if (injected != null) {
      instead[what]!.removeAt(0);
      (status, answer) = (injected.status, injected.body);
    }
    request.response.statusCode = status;
    request.response.write(answer is String ? answer : jsonEncode(answer));
    await request.response.close();
  }

  String _name(HttpRequest request) {
    final path = request.uri.path;
    if (path.endsWith('/oauth2/token')) {
      return 'token';
    }
    if (path == '/blob') {
      return request.uri.queryParameters['comp']!;
    }
    final last = path.split('/').last;
    return switch (request.method) {
      'POST' => last == 'commit' ? 'commit' : 'create',
      'PUT' => 'update',
      'DELETE' => 'delete $last',
      _ => last == 'status' ? 'status' : 'read',
    };
  }

  (int, Object?) _do(HttpRequest request, String what, Uint8List body) {
    if (what == 'token') {
      return (200, {'access_token': 'token'});
    }
    if (what == 'block' || what == 'blocklist') {
      return _storage(request, what, body);
    }
    if (request.headers.value('authorization') != 'Bearer token') {
      return (401, {'message': 'no token'});
    }
    const base = '/v1.0/my/applications/$_appId';
    const submissions = '$base/flights/f1/submissions';
    final path = request.uri.path;
    if (path == base) {
      return (
        200,
        {
          'id': _appId,
          'primaryName': 'Test App',
          'packageIdentityName': '1234Example.App',
          'publisherName': 'CN=Example',
          if (publicPublished != null) ...{
            'lastPublishedApplicationSubmission': {
              'id': publicPublished!['id'],
            },
          },
          if (publicPending != null) ...{
            'pendingApplicationSubmission': {'id': publicPending!['id']},
          },
        },
      );
    }
    const public = '$base/submissions';
    if (path == public && what == 'create') {
      if (publicPending != null) {
        return (409, {'message': 'one is pending already'});
      }
      publicPending = {
        ...publicPublished!,
        'id': 'new${++_made}',
        'status': 'PendingCommit',
      };
      return (200, _withAddress(publicPending!));
    }
    if (path == '$base/listflights') {
      return (
        200,
        {
          'value': [
            if (_hasFlight) ...[
              {
                'flightId': 'f1',
                'friendlyName': 'Testers',
                if (published != null) ...{
                  'lastPublishedFlightSubmission': {'id': published!['id']},
                },
                if (pending != null) ...{
                  'pendingFlightSubmission': {'id': pending!['id']},
                },
              },
            ],
          ],
        },
      );
    }
    if (path == submissions && what == 'create' && _hasFlight) {
      if (pending != null) {
        return (409, {'message': 'one is pending already'});
      }
      final copied = published?['flightPackages'] as List<_Json>? ?? [];
      pending = submission('new${++_made}', 'PendingCommit', [...copied]);
      return (200, _withAddress(pending!));
    }
    for (final one in [
      ?published,
      ?pending,
      ?publicPublished,
      ?publicPending,
    ]) {
      final isPublic = one == publicPublished || one == publicPending;
      final address = '${isPublic ? public : submissions}/${one['id']}';
      if (path == address) {
        if (request.method != 'GET' &&
            withoutAddress &&
            one['status'] == 'PendingCommit') {
          return (400, {'message': 'not created through the API'});
        }
        switch (request.method) {
          case 'GET':
            return (200, _withAddress(one));
          case 'DELETE':
            if (isPublic) {
              publicPending = null;
            } else {
              pending = null;
            }
            return (200, '');
          case 'PUT' when isPublic:
            sent = jsonDecode(utf8.decode(body)) as _Json;
            final pricing = sent!['pricing'] as Map? ?? {};
            publicPending = {
              ...sent!,
              'applicationPackages': (sent!['applicationPackages']! as List)
                  .cast<_Json>(),
              // What Microsoft's own CLI warns of.
              'pricing': {...pricing, 'priceId': pricing['priceId'] ?? 'Free'},
            };
            return (200, _withAddress(publicPending!));
          case 'PUT':
            sent = jsonDecode(utf8.decode(body)) as _Json;
            pending = {
              ...sent!,
              'flightPackages': (sent!['flightPackages']! as List)
                  .cast<_Json>(),
            };
            return (200, _withAddress(pending!));
        }
      }
      if (path == '$address/commit') {
        if (one['status'] != 'PendingCommit') {
          return (409, {'message': 'not a draft'});
        }
        one['status'] = 'CommitStarted';
        _sinceCommit.start();
        if (!_zipHasEverything(one)) {
          afterCommit = ['CommitFailed'];
          (one['statusDetails']! as Map)['errors'] = [
            {'code': 'MissingFiles', 'details': 'not all files are there'},
          ];
        }
        return (202, {'status': 'CommitStarted'});
      }
      if (path == '$address/status') {
        firstAsked ??= _sinceCommit.elapsed;
        if (one['status'] == 'CommitStarted' && afterCommit.isNotEmpty) {
          one['status'] = afterCommit.removeAt(0);
        }
        return (
          200,
          {'status': one['status'], 'statusDetails': one['statusDetails']},
        );
      }
    }
    return (404, {'message': 'nothing at $path'});
  }

  /// A flight exists as long as it has a submission.
  bool get _hasFlight => published != null || pending != null;

  _Json _withAddress(_Json submission) => {
    ...submission,
    if (!withoutAddress ||
        submission != pending && submission != publicPending) ...{
      'fileUploadUrl': '$host/blob?sv=2014-02-14&sig=$_signature&sp=rwl',
    },
  };

  bool _zipHasEverything(_Json submission) {
    final zip = blob;
    if (zip == null) {
      return false;
    }
    final names = ZipDecoder().decodeBytes(zip).files.map((f) => f.name);
    return ((submission['flightPackages'] ?? submission['applicationPackages'])!
            as List<_Json>)
        .where((o) => o['fileStatus'] == 'PendingUpload')
        .every((o) => names.contains(o['fileName']));
  }

  (int, Object?) _storage(HttpRequest request, String what, Uint8List body) {
    blobAuthorizations.add(request.headers.value('authorization'));
    final query = request.uri.queryParameters;
    if (query['sig'] != _signature) {
      return (403, '<Error><Code>AuthenticationFailed</Code></Error>');
    }
    if (what == 'block') {
      largestBlock = max(largestBlock, body.length);
      _blocks[query['blockid']!] = body;
      return (201, '');
    }
    final whole = BytesBuilder();
    for (final id in RegExp(
      '<Latest>([^<]+)</Latest>',
    ).allMatches(utf8.decode(body))) {
      whole.add(_blocks[id.group(1)]!);
    }
    blob = whole.takeBytes();
    return (201, '');
  }
}

_Json _package(
  String version, {
  String architecture = 'x64',
  String fileName = 'old.msix',
  String fileStatus = 'Uploaded',
}) => {
  'id': 'p$version$architecture',
  'fileName': fileName,
  'fileStatus': fileStatus,
  'version': version,
  'architecture': architecture,
};

/// A package with a manifest, and noise so that it takes several blocks.
Uint8List _msix({
  String version = '2.0.2196.0',
  String architecture = 'x64',
  String name = '1234Example.App',
  String publisher = 'CN=Example',
}) => _zip(
  'AppxManifest.xml',
  '<Package xmlns="http://schemas.microsoft.com/appx/manifest/foundation/'
      'windows10"><Identity Name="$name" Publisher="$publisher" '
      'Version="$version" ProcessorArchitecture="$architecture"/></Package>',
);

Uint8List _msixbundle({required String version, required String inner}) => _zip(
  'AppxMetadata/AppxBundleManifest.xml',
  '<Bundle xmlns="http://schemas.microsoft.com/appx/2013/bundle">'
      '<Identity Name="1234Example.App" Publisher="CN=Example" '
      'Version="$version"/><Packages>'
      '<Package Type="application" Version="$inner" Architecture="x64"/>'
      '<Package Type="application" Version="$inner" Architecture="arm64"/>'
      '</Packages></Bundle>',
);

Uint8List _zip(String entry, String document) {
  final random = Random(1);
  final noise = [
    for (var i = 0; i < 5000; i++) ...[random.nextInt(256)],
  ];
  return ZipEncoder().encodeBytes(
    Archive()
      ..addFile(ArchiveFile.string(entry, document))
      ..addFile(ArchiveFile.bytes('noise', noise)),
  );
}

void main() {
  late _FakeStore store;
  late SubmissionApiClient client;
  late Directory dir;

  setUp(() async {
    store = await _FakeStore.start();
    // A flight that published something once, and has nothing now.
    store.published = store.submission('live', 'Published', []);
    client = SubmissionApiClient(
      const MicrosoftStoreCredentials(
        tenantId: 't',
        clientId: 'c',
        clientSecret: 's',
      ),
      apiHost: store.host,
      loginHost: store.host,
      retryDelay: Duration.zero,
      timeout: const Duration(seconds: 5),
      blockSize: 1000,
    );
    dir = Directory.systemTemp.createTempSync('cux_ship_msupload');
  });
  tearDown(() async {
    client.close();
    await store.stop();
    dir.deleteSync(recursive: true);
  });

  /// Runs [cmd] with [bytes], and says what came of it. The writes the server saw and
  /// the calls to `record` and `confirm` are in [_FakeStore.writes], in order.
  Future<({int code, String out, String err})> upload({
    MicrosoftWrite cmd = MicrosoftWrite.upload,
    Uint8List? bytes,
    String file = 'app.msix',
    List<String> args = const [],
    MicrosoftWriteDefaults? defaults,
    void Function()? record,
    Duration pollFor = const Duration(minutes: 1),
    Duration pollEvery = Duration.zero,
    void Function(String summary)? confirm,
  }) async {
    final path = '${dir.path}/$file';
    File(path).writeAsBytesSync(bytes ?? _msix());
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runMicrosoftWrite(
      cmd,
      buildMicrosoftWriteParser(cmd).parse(args),
      defaults:
          defaults ??
          MicrosoftWriteDefaults(
            appId: _appId,
            flight: 'Testers',
            artifact: path,
            versionName: '2.0.1',
            buildNumber: '2196',
            changelog: '${dir.path}/CHANGELOG.md',
          ),
      client: () => client,
      confirm: (summary) {
        store.writes.add('confirm');
        confirm?.call(summary);
      },
      record: record ?? () => store.writes.add('record'),
      out: out,
      err: err,
      pollEvery: pollEvery,
      pollFor: pollFor,
    );
    return (code: code, out: '$out', err: '$err');
  }

  List<_Json> sentPackages() =>
      (store.sent!['flightPackages']! as List).cast<_Json>();

  group('an upload', () {
    test('sends the package and waits until it is accepted', () async {
      final package = _msix();
      final result = await upload(bytes: package);

      expect(result.err, isEmpty);
      expect(result.code, 0);
      expect(result.out, contains('Microsoft accepted 2.0.2196.0'));
      final zip = ZipDecoder().decodeBytes(store.blob!);
      expect(zip.files.single.name, _storeName);
      expect(zip.files.single.readBytes(), package);
      expect(store.pending!['status'], 'PreProcessing');
    });

    test('asks, then records, then writes, in that order', () async {
      await upload();

      final order = store.writes.where((w) => w != 'block').toList();
      expect(order, [
        'confirm',
        'record',
        'create',
        'update',
        'blocklist',
        'commit',
      ]);
    });

    test('goes in blocks, without the token', () async {
      await upload();

      expect(store.writes.where((w) => w == 'block').length, greaterThan(4));
      expect(store.largestBlock, 1000);
      expect(store.blobAuthorizations.toSet(), {null});
    });

    test('replaces the package for the same processor only', () async {
      store.published = store.submission('1', 'Published', [
        _package('2.0.2100.0', architecture: 'X64'),
        _package('2.0.2100.0', architecture: 'arm64'),
      ]);

      expect((await upload()).code, 0);

      expect(sentPackages().map((o) => (o['fileName'], o['fileStatus'])), [
        ('old.msix', 'PendingDelete'),
        ('old.msix', 'Uploaded'),
        (_storeName, 'PendingUpload'),
      ]);
    });

    test('a package for every processor replaces them all', () async {
      store.published = store.submission('1', 'Published', [
        _package('2.0.2100.0'),
        _package('2.0.2100.0', architecture: 'arm64'),
      ]);

      await upload(bytes: _msix(architecture: 'neutral'));

      expect(sentPackages().map((o) => o['fileStatus']), [
        'PendingDelete',
        'PendingDelete',
        'PendingUpload',
      ]);
    });

    test('one of no named processor is replaced', () async {
      store.published = store.submission('1', 'Published', [
        _package('2.0.2100.0')..remove('architecture'),
      ]);

      await upload();

      expect(sentPackages().first['fileStatus'], 'PendingDelete');
    });

    test('a bundle replaces a bundle, whatever that is called', () async {
      store.published = store.submission('1', 'Published', [
        _package(
          '2.0.2100.0',
          architecture: 'Unheard',
          fileName: 'old.msixbundle',
        ),
        _package('2.0.2100.0', architecture: 'x86'),
      ]);

      final result = await upload(
        bytes: _msixbundle(version: '2.0.2196.0', inner: '2.0.2196.0'),
        file: 'app.msixbundle',
      );

      expect(result.code, 0);
      expect(sentPackages().map((o) => o['fileStatus']), [
        'PendingDelete',
        'Uploaded',
        'PendingUpload',
      ]);
    });

    test('goes to every tester at once, and keeps the rest', () async {
      await upload();

      expect(store.sent!['targetPublishMode'], 'Immediate');
      expect(store.sent!['packageDeliveryOptions'], {
        'packageRollout': {
          'isPackageRollout': false,
          'packageRolloutPercentage': 10.0,
        },
        'isMandatoryUpdate': false,
      });
      expect(store.sent!['notesForCertification'], 'a note');
      expect(store.sent!['fieldNobodyKnows'], 7);
    });

    test('never prints the upload address', () async {
      store
        ..failOnce('update', 400)
        ..failOnce('update', 400);

      for (final result in [await upload(), await upload()]) {
        expect(result.out + result.err, isNot(contains('sig=')));
      }
      expect('${const UploadAddress('https://x/?sig=a')}', 'an upload address');
      // Nor sends it back, in a run that gets as far as sending something.
      await upload();
      expect(store.sent, isNot(contains('fileUploadUrl')));
    });

    test('a dry run reads, and writes nothing', () async {
      final result = await upload(args: ['--dry-run']);

      expect(result.code, 0);
      expect(result.out, contains('nothing was sent'));
      expect(result.out, contains('app.msix, 2.0.2196.0 for x64'));
      expect(store.writes, ['record']);
    });
  });

  group('what is in the way', () {
    Future<void> pendingIs(
      String status,
      List<_Json> packages, {
      List<_Json> live = const [],
    }) async {
      store.pending = store.submission('old', status, packages);
      if (live.isNotEmpty) {
        store.published = store.submission('live', 'Published', live);
      }
    }

    test('another build in certification is exit 7, and is kept', () async {
      for (final state in [
        'CommitStarted',
        'PreProcessing',
        'Certification',
        'PendingPublication',
        'Release',
        'Publishing',
      ]) {
        await pendingIs(state, [_package('2.0.2195.0')]);

        final result = await upload(args: ['--replace-pending']);

        expect(result.code, storeBusyExit, reason: state);
        expect(result.err, contains('2.0.2195.0'));
        expect(store.writes, isEmpty);
      }
    });

    test('this build, accepted already, is done', () async {
      await pendingIs('Certification', [_package('2.0.2196.0')]);

      final result = await upload();

      expect(result.code, 0);
      expect(result.out, contains('Microsoft already has 2.0.2196.0'));
      expect(store.writes, isEmpty);
    });

    test('this version for another processor is another build', () async {
      await pendingIs('Certification', [
        _package('2.0.2196.0', architecture: 'arm64'),
      ]);

      expect((await upload()).code, storeBusyExit);
    });

    test('this build, still being committed, is waited for', () async {
      await pendingIs('CommitStarted', [_package('2.0.2196.0')]);

      final result = await upload();

      expect(result.code, 0);
      expect(result.out, contains('Microsoft accepted 2.0.2196.0'));
      expect(store.writes, isEmpty);
    });

    test('a leftover naming this very build was never sent', () async {
      for (final state in ['PendingCommit', 'CommitFailed', 'Canceled']) {
        await pendingIs(state, [_package('2.0.2196.0')]);

        final result = await upload();

        expect(result.code, 1, reason: state);
        expect(result.err, contains('--replace-pending'));
        expect(store.writes, isEmpty);
      }
    });

    test('--replace-pending deletes a leftover', () async {
      await pendingIs('CertificationFailed', [_package('2.0.2195.0')]);

      final result = await upload(args: ['--replace-pending']);

      expect(result.code, 0);
      expect(store.writes.take(4), [
        'confirm',
        'record',
        'delete old',
        'create',
      ]);
    });

    test('a leftover that is gone by then is not missed', () async {
      await pendingIs('CommitFailed', [_package('2.0.2195.0')]);
      store.failOnce('delete old', 404, after: true);

      expect((await upload(args: ['--replace-pending'])).code, 0);
    });

    test('an empty draft needs no flag', () async {
      await pendingIs('PendingCommit', []);

      final result = await upload();

      expect(result.code, 0);
      expect(store.writes, contains('delete old'));
    });

    test('a draft whose packages somebody removed does', () async {
      await pendingIs('PendingCommit', [
        _package('2.0.2100.0', fileStatus: 'PendingDelete'),
      ]);

      expect((await upload()).code, 1);
      expect(store.writes, isEmpty);
    });

    test('an empty failed one does', () async {
      await pendingIs('CommitFailed', []);

      expect((await upload()).code, 1);
      expect(store.writes, isEmpty);
    });

    test('a state nobody knows is never deleted', () async {
      await pendingIs('Resting', []);

      expect((await upload(args: ['--replace-pending'])).code, 1);
      expect(store.writes, isEmpty);
    });

    test('a build testers have already is done', () async {
      await pendingIs(
        'Certification',
        [_package('2.0.2197.0')],
        live: [_package('2.0.2196.0')],
      );

      final result = await upload();

      expect(result.code, 0);
      expect(result.out, contains('flight Testers already has 2.0.2196.0'));
    });

    test('the fourth number is the Store\'s own', () async {
      for (final version in ['2.0.2196.1', '2.0.2196.0']) {
        store.published = store.submission('1', 'Published', [
          _package(version),
        ]);
        expect((await upload()).code, 0, reason: version);

        store.published = null;
        await pendingIs('Certification', [_package(version)]);
        expect((await upload()).code, 0, reason: version);
        store.pending = null;
      }
      expect(store.writes, isEmpty);
    });

    test('one that changed since it was looked at is kept', () async {
      for (final change in [
        () => store.pending!['status'] = 'Certification',
        () => (store.pending!['flightPackages']! as List<_Json>).add(
          _package('2.0.2100.0'),
        ),
      ]) {
        store.writes.clear();
        await pendingIs('PendingCommit', []);

        final result = await upload(confirm: (_) => change());

        expect(result.code, 1);
        expect(result.err, contains('changed in the meantime'));
        expect(store.writes, ['confirm']);
      }
    });

    test('a build older than what testers have is refused', () async {
      store.published = store.submission('1', 'Published', [
        _package('2.0.2197.0'),
        _package('2.0.2190.0'),
      ]);

      final result = await upload();

      expect(result.code, 1);
      expect(result.err, contains('already has 2.0.2197.0'));
      expect(store.writes, isEmpty);
    });

    test('a newer one for another processor does not count', () async {
      store.published = store.submission('1', 'Published', [
        _package('2.0.2197.0', architecture: 'arm64'),
      ]);

      expect((await upload()).code, 0);
    });
  });

  group('a flight that never published anything', () {
    setUp(() {
      store
        ..published = null
        ..pending = store.submission('first', 'PendingCommit', []);
    });

    test('has its first draft filled in, and not deleted', () async {
      expect(
        (await upload(args: ['--dry-run'])).out,
        contains('fills in the first submission: no packages'),
      );
      store.writes.clear();

      final result = await upload();

      expect(result.err, isEmpty);
      expect(result.code, 0);
      expect(store.writes.where((w) => w != 'block'), [
        'confirm',
        'record',
        'update',
        'blocklist',
        'commit',
      ]);
      expect(store.pending!['id'], 'first');
      expect(sentPackages().single['fileName'], _storeName);
    });

    test('keeps nothing of a leftover', () async {
      for (final state in ['PendingCommit', 'CommitFailed']) {
        store
          ..writes.clear()
          ..pending = store.submission('first', state, [
            _package('2.0.2100.0', fileStatus: 'PendingUpload'),
            _package('2.0.2101.0', architecture: 'arm64'),
          ]);
        expect((await upload()).code, 1);
        expect(store.writes, isEmpty);

        await upload(args: ['--replace-pending']);

        expect(store.writes, isNot(contains('delete first')));
        expect(
          [
            for (final o in sentPackages()) ...[
              (o['version'], o['fileStatus']),
            ],
          ],
          [('2.0.2101.0', 'PendingDelete'), (null, 'PendingUpload')],
          reason: state,
        );
      }
    });

    test('keeps its draft when the upload fails', () async {
      for (final what in ['update', 'block', 'commit']) {
        store
          ..writes.clear()
          ..failOnce(what, 400);

        final result = await upload(args: ['--replace-pending']);

        expect(result.code, 1, reason: what);
        expect(result.err, contains('kept the draft'));
        expect(result.err, contains('400'));
        expect(store.writes, isNot(contains('delete first')));
      }
      expect((await upload(args: ['--replace-pending'])).code, 0);
    });

    test('cannot be sent to when Partner Center made it', () async {
      store.withoutAddress = true;

      for (final args in [
        <String>[],
        ['--dry-run'],
      ]) {
        final result = await upload(args: args);

        expect(result.code, 1);
        expect(result.err, contains('was made in Partner Center'));
        expect(result.err, contains('deletes the flight with it'));
      }
      expect(store.writes, isEmpty);
    });
  });

  group('without an upload address', () {
    test('a draft has to be deleted in Partner Center', () async {
      store
        ..withoutAddress = true
        ..pending = store.submission('old', 'PendingCommit', []);

      final result = await upload();

      expect(result.code, 1);
      expect(result.err, contains('Delete it there'));
      expect(result.err, isNot(contains('the flight with it')));
      expect(store.writes, isEmpty);
    });

    test('a failed submission is still Microsoft\'s to judge', () async {
      store
        ..withoutAddress = true
        ..pending = store.submission('old', 'CommitFailed', []);

      await upload(args: ['--replace-pending']);

      expect(store.writes, contains('delete old'));
    });
  });

  group('a failure', () {
    test('before the commit takes the draft away again', () async {
      for (final (what, times) in [
        ('update', 1),
        ('block', 1),
        ('blocklist', 1),
        ('commit', 1),
      ]) {
        store.writes.clear();
        for (var i = 0; i < times; i++) {
          store.failOnce(what, 400, body: '<Code>Nope</Code>');
        }

        final result = await upload();

        expect(result.code, 1, reason: what);
        expect(result.err, contains('400'), reason: what);
        expect(store.pending, isNull, reason: what);
      }
    });

    test('of the storage is named by its code', () async {
      store.failOnce(
        'block',
        403,
        body: '<Error><Code>AuthenticationFailed</Code><X>sig=abc</X></Error>',
      );

      expect(
        (await upload()).err,
        contains('the package storage answered 403 (AuthenticationFailed)\n'),
      );
    });

    test('of one block is made good', () async {
      store
        ..failOnce('block', 503)
        ..failOnce('blocklist', 500, after: true);

      expect((await upload()).code, 0);
    });

    test('of the collision check stops before any write', () async {
      await expectLater(
        upload(record: () => throw ReleaseException('collision')),
        throwsA(isA<ReleaseException>()),
      );
      expect(store.writes, ['confirm']);
    });

    test('to create is asked again only when nothing was made', () async {
      store.failOnce('create', 503);

      expect((await upload()).code, 0);
      expect(store.writes.where((w) => w == 'create'), hasLength(2));
    });

    test('to hear about the created draft does not make two', () async {
      store.failOnce('create', 503, after: true);

      final result = await upload();

      expect(result.code, 1);
      expect(result.err, contains('There is a draft now'));
      expect(store.writes.where((w) => w == 'create'), hasLength(1));
      // It may be somebody else's.
      expect(store.pending, isNotNull);
    });

    test('that says no to a draft is not followed by looking', () async {
      store.failOnce('create', 409, after: true);

      final result = await upload();

      expect(result.err, contains('refused (409)'));
      expect(result.err, isNot(contains('--replace-pending')));
    });

    test('is a draft that cannot be used, which is deleted', () async {
      for (final (body, what) in [
        ('{"id":"new1","flightPackages":[]}', 'without an address'),
        (
          '{"id":"new2","flightPackages":["x"],"fileUploadUrl":"http://x"}',
          'cannot read',
        ),
      ]) {
        store.failOnce('create', 200, after: true, body: body);

        final result = await upload();

        expect(result.code, 1);
        expect(result.err, contains(what));
        expect(store.pending, isNull);
      }
    });

    test('to create is given up in the end', () async {
      for (var i = 0; i < 3; i++) {
        store.failOnce('create', 503);
      }

      expect((await upload()).err, contains('503'));
      expect(store.writes.where((w) => w == 'create'), hasLength(3));
    });

    test('to commit is asked again when it did not arrive', () async {
      store.failOnce('commit', 503);

      expect((await upload()).code, 0);
      expect(store.writes.where((w) => w == 'commit'), hasLength(2));
    });

    test('to hear about the commit is not a failure', () async {
      store.failOnce('commit', 503, after: true);

      expect((await upload()).code, 0);
      expect(store.writes.where((w) => w == 'commit'), hasLength(1));
    });

    test('never deletes what was committed after all', () async {
      // The answer is a refusal, and the commit happened.
      store.failOnce('commit', 409, after: true);

      final result = await upload();

      expect(result.code, 1);
      expect(result.err, contains('left the submission alone'));
      expect(store.pending, isNotNull);
    });

    test('to delete the draft is said, after the reason', () async {
      store
        ..failOnce('update', 400)
        ..failOnce('delete new1', 409);

      final result = await upload();

      expect(result.err, contains('could not delete the draft'));
      expect(result.err, contains('answered 400'));
    });

    test('too many requests is waited out, for a create too', () async {
      store
        ..failOnce('create', 429)
        ..failOnce('commit', 429);

      expect((await upload()).code, 0);
    });
  });

  group('the commit', () {
    test('that Microsoft turns down says why, and is kept', () async {
      store.afterCommit = ['CommitStarted', 'CommitFailed'];
      store.failOnce('blocklist', 201);

      final result = await upload();

      expect(result.code, 1);
      expect(result.err, contains('CommitFailed'));
      expect(result.err, contains('error MissingFiles: not all files'));
      expect(store.pending, isNotNull);
    });

    test('that turns into a draft again has failed', () async {
      store.afterCommit = ['CommitStarted', 'PendingCommit'];

      final result = await upload();

      expect(result.code, 1);
      expect(result.err, contains('PendingCommit'));
    });

    test('that never ends is not waited for', () async {
      store.afterCommit = [];

      final result = await upload(pollFor: Duration.zero);

      expect(result.code, 1);
      expect(result.err, contains('run the same command again'));
      expect(store.pending, isNotNull);
    });

    test('is recognized when the command is run again', () async {
      // Microsoft has not read the package yet, so it names no version.
      store.afterCommit = [];
      await upload(pollFor: Duration.zero);
      store.writes.clear();
      store.afterCommit = ['CommitStarted', 'PreProcessing'];

      expect((await upload()).code, 0);
      expect((await upload()).out, contains('Microsoft already has'));
      expect(store.writes, isEmpty);

      final next = await upload(
        bytes: _msix(version: '2.0.2197.0'),
        args: ['--build-number', '2197'],
      );
      expect(next.code, storeBusyExit);
    });

    test('is not asked about at once', () async {
      const wait = Duration(milliseconds: 100);

      await upload(pollEvery: wait);

      expect(store.firstAsked, greaterThanOrEqualTo(wait));
    });

    test('that cannot be asked about says that it was sent', () async {
      for (var i = 0; i < 3; i++) {
        store.failOnce('status', 503);
      }

      final result = await upload();

      expect(result.code, 1);
      expect(result.err, contains('the package was sent'));
      expect(store.writes, isNot(contains('delete new1')));
    });
  });

  group('the package', () {
    Matcher refused(String text) => throwsA(
      isA<ReleaseException>().having(
        (e) => e.message,
        'message',
        contains(text),
      ),
    );

    test('needs its build number in the version', () async {
      await expectLater(
        upload(bytes: _msix(version: '2.0.1.0')),
        refused('has to be 2.0.2196.0'),
      );
      expect(store.writes, isEmpty);
    });

    test('a bundle needs it twice', () async {
      for (final (version, inner, what) in [
        ('2026.1228.900.0', '2.0.2196.0', 'the version of'),
        ('2.0.2196.0', '2.0.1.0', 'the application inside of'),
      ]) {
        await expectLater(
          upload(
            bytes: _msixbundle(version: version, inner: inner),
            file: 'app.msixbundle',
          ),
          refused(what),
        );
      }
    });

    test('has to be a package, and there', () async {
      await expectLater(upload(file: 'app.zip'), refused('not an .msix'));
      await expectLater(
        upload(args: ['--artifact', '${dir.path}/none.msix']),
        refused('no artifact at'),
      );
    });

    test('has to be of this app', () async {
      for (final (bytes, what) in [
        (_msix(name: 'Other.App'), 'its name is "Other.App"'),
        (_msix(publisher: 'CN=Other'), 'its publisher is "CN=Other"'),
      ]) {
        final result = await upload(bytes: bytes);

        expect(result.code, 1);
        expect(result.err, contains(what));
        expect(store.writes, isEmpty);
      }
    });
  });

  group('a public submission', () {
    late File changelog;

    setUp(() {
      changelog = File('${dir.path}/CHANGELOG.md')
        ..writeAsStringSync(
          '## 2.0.1\n\n- New for all.\n- [windows] On Android phones too.\n'
          '- [android] Not here.\n',
        );
      store.published = store.submission('live', 'Published', [
        _package('2.0.2196.0'),
      ]);
      store.publicPublished = store.publicSubmission('public', 'Published', [
        _package('1.10.0.0'),
        _package('1.9.0.0', architecture: 'arm64'),
      ]);
    });

    Future<({int code, String out, String err})> submit({
      List<String> args = const [],
      MicrosoftWriteDefaults? defaults,
      void Function(String)? confirm,
    }) => upload(
      cmd: MicrosoftWrite.submit,
      args: args,
      defaults: defaults,
      confirm: confirm,
    );

    _Json listing(String language) =>
        ((store.sent!['listings']! as _Json)[language]!
                as _Json)['baseListing']!
            as _Json;

    test('sends the package to everyone, and touches no flight', () async {
      final flight = jsonEncode(store.published);
      final result = await submit();

      expect(result.err, isEmpty);
      expect(result.code, 0);
      expect(store.writes.take(4), ['confirm', 'record', 'create', 'update']);
      expect(store.writes.last, 'commit');
      expect(store.publicPending!['status'], 'PreProcessing');
      expect(
        [
          for (final o
              in (store.sent!['applicationPackages']! as List)
                  .cast<_Json>()) ...[
            '${o['fileName']} ${o['architecture']} ${o['fileStatus']}',
          ],
        ],
        [
          'old.msix x64 PendingDelete',
          'old.msix arm64 Uploaded',
          '$_storeName null PendingUpload',
        ],
      );
      expect(store.sent, isNot(contains('flightPackages')));
      expect(store.pending, isNull);
      expect(jsonEncode(store.published), flight);
      expect(result.out, contains('when it is public'));
    });

    test('keeps the price, and everything else it does not set', () async {
      await submit();

      expect(store.sent!['pricing'], {
        'priceId': 'Tier1012',
        'sales': <Object?>[],
      });
      expect(store.sent!['fieldNobodyKnows'], 7);
      expect(store.sent!['targetPublishMode'], 'Immediate');
      expect(
        ((store.sent!['packageDeliveryOptions']! as Map)['packageRollout']
            as Map)['isPackageRollout'],
        isFalse,
      );
    });

    test("writes What's new in every language of the listing", () async {
      await submit();

      for (final language in ['en-us', 'de-de']) {
        expect(listing(language), {
          'title': 'Test App',
          'description': 'in $language',
          'releaseNotes': '- New for all.\n- On Android phones too.',
        });
      }
    });

    test('leaves no old text in a listing for Windows 8', () async {
      final english =
          (store.publicPublished!['listings']! as Map)['en-us'] as Map;
      english['platformOverrides'] = <String, Object?>{
        'Windows81': {'title': 'Old', 'releaseNotes': 'what it said'},
        'Windows80': {'title': 'Older'},
      };
      await submit();

      expect(
        ((store.sent!['listings']! as Map)['en-us']
            as Map)['platformOverrides'],
        {
          'Windows81': {
            'title': 'Old',
            'releaseNotes': '- New for all.\n- On Android phones too.',
          },
          'Windows80': {'title': 'Older'},
        },
      );
    });

    test('takes a translation, however its file spells the language', () async {
      File(
        '${dir.path}/CHANGELOG.de-DE.md',
      ).writeAsStringSync('## 2.0.1\n\n- Neu.\n');
      var asked = '';
      final result = await submit(confirm: (o) => asked = o);

      expect(listing('de-de')['releaseNotes'], '- Neu.');
      expect(listing('en-us')['releaseNotes'], contains('New for all'));
      expect(asked, contains("What's new in de-de:\n    - Neu."));
      // On a file system that ignores case, only this shows which was asked for.
      expect(result.out, contains('de-DE ← CHANGELOG.de-DE.md'));
    });

    test('without words of its own, or with too many, is not sent', () async {
      for (final (text, why) in [
        ('## 1.0.0\n\n- Old.\n', 'has no section for 2.0.1'),
        ('## 2.0.1\n\n- ${'x' * 1499}\n', 'allows 1500'),
      ]) {
        changelog.writeAsStringSync(text);
        await expectLater(
          submit(),
          throwsA(
            isA<ReleaseException>().having(
              (e) => e.message,
              'message',
              contains(why),
            ),
          ),
        );
      }
      changelog.writeAsStringSync('## 2.0.1\n\n- ${'x' * 1498}\n');
      expect((await submit(args: ['--dry-run'])).code, 0);
      expect(store.writes, ['record']);
    });

    test('of an app whose price would be lost is not started', () async {
      for (final pricing in [
        {'priceId': 'Base'},
        {'priceId': ''},
        {'priceId': null},
        <String, Object?>{},
        null,
      ]) {
        store.publicPublished!['pricing'] = pricing;
        for (final args in [
          <String>[],
          ['--dry-run'],
        ]) {
          final result = await submit(args: args);
          expect(result.code, 1, reason: '$pricing');
          expect(result.err, contains('make the app free'));
        }
      }
      expect(store.writes, isEmpty);
    });

    test('whose draft lost the price is taken back', () async {
      final result = await submit(
        confirm: (_) => store.publicPublished!['pricing'] = <String, Object?>{},
      );

      expect(result.code, 1);
      expect(result.err, contains('make the app free'));
      expect(store.writes, ['confirm', 'record', 'create', 'delete new1']);
    });

    test('of a listing that cannot be read is not started', () async {
      store.publicPublished!['listings'] = <String, Object?>{};
      final result = await submit();

      expect(result.code, 1);
      expect(result.err, contains('listing this tool cannot read'));
      expect(store.writes, isEmpty);
    });

    test('needs testers who have this very build', () async {
      final others = [
        store.submission('live', 'Published', [_package('2.0.2195.0')]),
        store.submission('live', 'Published', []),
      ];
      for (final live in others) {
        store.published = live;
        final result = await submit();
        expect(result.code, 1);
        expect(result.err, contains('testers do not have 2.0.2196.0'));
      }
      // On its way to them is not there yet.
      store.pending = store.submission('next', 'Certification', [
        _package('2.0.2196.0'),
      ]);
      expect((await submit()).code, 1);
      expect(store.writes, isEmpty);
    });

    test('goes without them when told to, and says so', () async {
      store.published = null;
      var asked = '';
      final result = await submit(
        args: ['--untested'],
        defaults: MicrosoftWriteDefaults(
          appId: _appId,
          artifact: '${dir.path}/app.msix',
          versionName: '2.0.1',
          buildNumber: '2196',
          changelog: changelog.path,
        ),
        confirm: (o) => asked = o,
      );

      expect(result.err, isEmpty);
      expect(result.code, 0);
      expect(asked, contains('--untested'));
      expect(asked, contains('EVERYONE'));
    });

    test('of another build in certification is exit 7', () async {
      store.publicPending = store.publicSubmission('next', 'Certification', [
        _package('2.0.2195.0'),
      ]);
      final result = await submit(args: ['--replace-pending']);

      expect(result.code, storeBusyExit);
      expect(result.err, contains('microsoft submit:'));
      expect(store.writes, isEmpty);
    });

    test('that is there already is done, whatever testers have now', () async {
      store.published = store.submission('live', 'Published', [
        _package('2.0.2200.0'),
      ]);
      store.publicPublished = store.publicSubmission('public', 'Published', [
        _package('2.0.2196.0'),
      ]);
      expect((await submit()).code, 0);
      store.publicPublished = store.publicSubmission('public', 'Published', []);
      store.publicPending = store.publicSubmission('next', 'Certification', [
        _package('2.0.2196.0'),
      ]);
      expect((await submit()).code, 0);
      expect(store.writes, isEmpty);
    });

    test('is not the first one of an app', () async {
      store.publicPublished = null;
      final result = await submit();

      expect(result.code, 1);
      expect(result.err, contains('never published'));
      expect(store.writes, isEmpty);
    });

    test('says what is missing', () async {
      for (final (defaults, what) in [
        (const MicrosoftWriteDefaults(appId: 'a'), '--untested'),
        (
          const MicrosoftWriteDefaults(
            appId: 'a',
            flight: 'f',
            artifact: 'x.msix',
            versionName: '1.0.0',
            buildNumber: '1',
          ),
          'which changelog?',
        ),
        (
          const MicrosoftWriteDefaults(
            appId: 'a',
            flight: 'f',
            artifact: 'x.msix',
            versionName: '1.0.0',
            buildNumber: '1',
            changelog: 'NONE.md',
          ),
          'no such changelog: NONE.md',
        ),
      ]) {
        final result = await submit(defaults: defaults);
        expect(result.code, 1);
        expect(result.err, contains(what));
      }
    });
  });

  test('what is missing is asked for', () async {
    for (final (defaults, what) in [
      (const MicrosoftWriteDefaults(), 'which app?'),
      (const MicrosoftWriteDefaults(appId: 'a'), 'which flight?'),
      (const MicrosoftWriteDefaults(appId: 'a', flight: 'f'), 'which package?'),
      (
        const MicrosoftWriteDefaults(
          appId: 'a',
          flight: 'f',
          artifact: 'x.msix',
          versionName: '1.0.0',
        ),
        'which build',
      ),
    ]) {
      final result = await upload(defaults: defaults);
      expect(result.code, 1);
      expect(result.err, contains(what));
    }
  });

  for (final cmd in MicrosoftWrite.values) {
    test('the record of ${cmd.name} names this build', () {
      final artifact = File('${dir.path}/app.msix')..writeAsBytesSync(_msix());
      final parser = buildMicrosoftWriteParser(cmd);

      final request = uploadRecordFor(
        commandName: cmd.name,
        parser: parser,
        args: parser.parse([
          '--artifact',
          artifact.path,
          '--build-number',
          '2196',
          '--commit',
          'abc',
          '--dry-run',
        ]),
        fallbackVersionName: () => '2.0.1',
      )!;

      expect(
        (request.version, request.build, request.commit, request.dryRun),
        ('2.0.1', '2196', 'abc', true),
      );
    });
  }

  test('the command names what is missing, before it asks the Store', () {
    Process.runSync('git', ['init', '-q'], workingDirectory: dir.path);
    File('${dir.path}/pubspec.yaml').writeAsStringSync(
      'name: app\nversion: 2.0.1+1\nenvironment:\n  sdk: ^3.6.0\n',
    );
    File(
      '${dir.path}/.cux-ship.yaml',
    ).writeAsStringSync('microsoft:\n  app-id: "9X"\n  flight: Testers\n');
    File('${dir.path}/app.msix').writeAsBytesSync(_msix());
    ProcessResult run(List<String> args, {String cmd = 'upload'}) =>
        Process.runSync(
          Platform.resolvedExecutable,
          [cliSnapshot, 'microsoft', cmd, ...args],
          workingDirectory: dir.path,
          environment: {
            for (final name in [
              MicrosoftStoreCredentials.tenantIdVar,
              MicrosoftStoreCredentials.clientIdVar,
              MicrosoftStoreCredentials.clientSecretPathVar,
            ]) ...{name: ''},
          },
        );

    final result = run(['--artifact', 'app.msix', '--build-number', '2196']);
    expect(result.exitCode, 1);
    expect(result.stderr, contains('MICROSOFT_STORE_TENANT_ID'));

    File('${dir.path}/CHANGELOG.md').writeAsStringSync('## 2.0.1\n\n- Yes.\n');
    final submit = run([
      '--artifact',
      'app.msix',
      '--build-number',
      '2196',
    ], cmd: 'submit');
    expect(submit.exitCode, 1);
    expect(submit.stderr, contains('microsoft submit: MICROSOFT_STORE_TENANT'));

    final wrong = run(['--artifact', 'app.msix', '--build-number', '9']);
    expect(wrong.exitCode, 1);
    expect(wrong.stderr, contains('has to be 2.0.9.0'));
  });
}
