// SPDX-License-Identifier: Apache-2.0
//
// Reading the Microsoft Store, against a server that behaves as Microsoft
// documents. `microsoft status` was run once against a real account, on 28
// December 2026, and the answer for a new flight below is taken from it. The
// rest follows the documentation, which nothing has confirmed.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cux_ship/src/microsoft/cli.dart';
import 'package:cux_ship/src/microsoft/package_version.dart';
import 'package:cux_ship/src/microsoft/reads.dart';
import 'package:cux_ship/src/microsoft/store_client.dart';
import 'package:test/test.dart';

import 'cli_snapshot.dart';

const _appId = '9TESTAPP';
const _secret = 'the-client-secret';
const _signature = 'c2lnbmF0dXJl';

/// Partner Center for one app: it hands out tokens and refuses any but the
/// newest, names submissions by reference, and puts a signed upload address in
/// every one of them.
class _FakeStore {
  _FakeStore._(this._server) {
    unawaited(_server.forEach(_answer));
  }

  static Future<_FakeStore> start() async =>
      _FakeStore._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  String get host => 'http://${_server.address.host}:${_server.port}';
  Future<void> stop() => _server.close(force: true);

  final requests = <String>[];
  var _tokens = 0;
  String? signInBody;

  /// Answers to give before the real one, in order: a status and a body.
  final failFirst = <(int, String)>[];

  /// What the sign-in hands out in place of a token of its own.
  String? oddToken;

  /// Makes every token so far stop working for good, as one does after an hour.
  void expireToken() => _expired = _tokens;
  var _expired = 0;
  bool refuseEveryToken = false;

  final submissions = <String, Map<String, Object?>>{};
  final app = <String, Object?>{'id': _appId, 'primaryName': 'Test App'};
  final flights = <Map<String, Object?>>[];

  /// How many flights go on one page.
  int pageSize = 10;

  Map<String, Object?>? _reference(String? id) =>
      id == null ? null : {'id': id, 'resourceLocation': 'elsewhere/$id'};

  void publicly({String? published, String? pending}) {
    app.addAll({
      'lastPublishedApplicationSubmission': ?_reference(published),
      'pendingApplicationSubmission': ?_reference(pending),
    });
  }

  void flight(String id, String name, {String? published, String? pending}) {
    flights.add({
      'flightId': id,
      'friendlyName': name,
      'lastPublishedFlightSubmission': ?_reference(published),
      'pendingFlightSubmission': ?_reference(pending),
    });
  }

  /// Files a submission. [at] is null for a public one.
  void submission(
    String id, {
    String? at,
    String status = 'Published',
    List<Map<String, Object?>> packages = const [],
    Map<String, Object?> details = const {},
    Map<String, Object?>? rollout,
  }) {
    submissions['${at ?? ''}/$id'] = {
      'id': id,
      'status': status,
      'statusDetails': details,
      at == null ? 'applicationPackages' : 'flightPackages': packages,
      'packageDeliveryOptions': {'packageRollout': ?rollout},
      'fileUploadUrl':
          'https://bin.blob.core.windows.net/x?sv=1&sig=$_signature&sp=rwl',
    };
  }

  Future<void> _answer(HttpRequest request) async {
    final body = await utf8.decodeStream(request);
    final path = request.uri.path;
    requests.add('${request.method} ${request.uri}');
    final (int status, Object? answer) = _route(request, path, body);
    request.response.statusCode = status;
    request.response.headers.contentType = ContentType.json;
    request.response.write(answer is String ? answer : jsonEncode(answer));
    await request.response.close();
  }

  (int, Object?) _route(HttpRequest request, String path, String body) {
    if (failFirst.isNotEmpty) {
      return failFirst.removeAt(0);
    }
    if (path == '/the-tenant/oauth2/token') {
      signInBody = body;
      if (Uri.splitQueryString(body)['client_secret'] != _secret) {
        return (
          401,
          {
            'error': 'invalid_client',
            'error_description':
                'AADSTS7000215: Invalid client secret.\r\nTrace ID: abc',
          },
        );
      }
      _tokens++;
      return (200, {'access_token': oddToken ?? 'token-$_tokens'});
    }
    final token = request.headers.value('authorization');
    if (refuseEveryToken ||
        _tokens <= _expired ||
        token != 'Bearer token-$_tokens') {
      return (401, {'message': 'no'});
    }
    final match = RegExp(
      '^/v1.0/my/applications/$_appId'
      r'(?:/(listflights)|(?:/flights/([^/]+))?/submissions/([^/]+))?$',
    ).firstMatch(path);
    if (match == null) {
      return (404, {'message': 'nothing at $path'});
    }
    final id = match.group(3);
    if (id != null) {
      final found = submissions['${match.group(2) ?? ''}/$id'];
      return found == null ? (404, {'message': 'no $id'}) : (200, found);
    }
    if (match.group(1) == null) {
      return (200, app);
    }
    if (flights.isEmpty) {
      return (404, {'message': 'No package flights were found.'});
    }
    final skip = int.parse(request.uri.queryParameters['skip'] ?? '0');
    final end = skip + pageSize;
    return (
      200,
      {
        'value': flights.skip(skip).take(pageSize).toList(),
        'totalCount': flights.length,
        if (end < flights.length) ...{
          '@nextLink': 'applications/$_appId/listflights?skip=$end',
        },
      },
    );
  }
}

Map<String, Object?> _package(
  String version, {
  String architecture = 'X64',
  String fileStatus = 'Uploaded',
}) => {
  'fileName': 'app.msix',
  'fileStatus': fileStatus,
  'version': version,
  'architecture': architecture,
};

Matcher _refusal(String text) => throwsA(
  isA<MicrosoftStoreException>().having(
    (e) => e.message,
    'message',
    contains(text),
  ),
);

void main() {
  late _FakeStore store;
  late SubmissionApiClient client;

  SubmissionApiClient connect({String secret = _secret, Duration? timeout}) =>
      SubmissionApiClient(
        MicrosoftStoreCredentials(
          tenantId: 'the-tenant',
          clientId: 'the-client',
          clientSecret: secret,
        ),
        apiHost: store.host,
        loginHost: store.host,
        retryDelay: Duration.zero,
        timeout: timeout ?? const Duration(seconds: 5),
      );

  setUp(() async {
    store = await _FakeStore.start();
    client = connect();
  });
  tearDown(() async {
    client.close();
    await store.stop();
  });

  Future<({int code, String out, String err})> run(
    MicrosoftRead cmd,
    List<String> args, {
    String? appId = _appId,
    String? flight = 'Testers',
  }) async {
    final out = StringBuffer();
    final err = StringBuffer();
    final code = await runMicrosoftRead(
      cmd,
      buildMicrosoftReadParser(cmd).parse(args),
      appId: appId,
      flight: flight,
      client: () => client,
      out: out,
      err: err,
    );
    return (code: code, out: '$out', err: '$err');
  }

  Future<({int code, String out, String err})> buildNumber([
    List<String> args = const [],
  ]) => run(MicrosoftRead.buildNumber, args);

  group('signing in', () {
    test('asks for a token for the Store, once for several reads', () async {
      await client.app(_appId);
      await client.app(_appId);

      expect(
        store.requests.where((r) => r.contains('oauth2/token')),
        hasLength(1),
      );
      expect(Uri.splitQueryString(store.signInBody!), {
        'grant_type': 'client_credentials',
        'client_id': 'the-client',
        'client_secret': _secret,
        'resource': 'https://manage.devcenter.microsoft.com',
      });
    });

    test('a token that ran out is replaced', () async {
      await client.app(_appId);
      store.expireToken();

      expect((await client.app(_appId))['id'], _appId);
      expect(
        store.requests.where((r) => r.contains('oauth2/token')),
        hasLength(2),
      );
    });

    test('a token that cannot be sent is not quoted in the error', () {
      store.oddToken = 'half\nother-half';

      return expectLater(
        client.app(_appId),
        throwsA(
          isA<MicrosoftStoreException>().having(
            (e) => e.message,
            'message',
            allOf(contains('cannot be sent'), isNot(contains('half'))),
          ),
        ),
      );
    });

    test('a credential the Store refuses is refused, not asked again', () {
      store.refuseEveryToken = true;

      return expectLater(
        client.app(_appId).whenComplete(() {
          expect(store.requests.where((r) => r.startsWith('GET')).length, 2);
        }),
        _refusal('needs a role in Partner Center'),
      );
    });

    test('a wrong secret says what Microsoft said, and not the secret', () {
      client = connect(secret: 'wrong-secret');

      return expectLater(
        client.app(_appId),
        throwsA(
          isA<MicrosoftStoreException>().having(
            (e) => e.message,
            'message',
            allOf(
              endsWith('(401): AADSTS7000215: Invalid client secret.'),
              isNot(contains('wrong-secret')),
            ),
          ),
        ),
      );
    });
  });

  group('failures', () {
    test('a failure that passes is asked again', () async {
      store.failFirst.addAll([(503, 'busy'), (429, '{}')]);

      expect((await client.app(_appId))['id'], _appId);
    });

    test('one that does not pass is reported', () {
      store.failFirst.addAll([for (var i = 0; i < 3; i++) (503, 'busy')]);

      return expectLater(client.app(_appId), _refusal('(503)'));
    });

    test('a refusal is not asked again', () async {
      await expectLater(client.app('9OTHER'), _refusal('microsoft.app-id'));
      expect(store.requests.where((r) => r.startsWith('GET')), hasLength(1));
    });

    test('an app the API does not serve is told why', () async {
      await client.app(_appId);
      store.failFirst.add((409, '{"message":"unsupported"}'));

      await expectLater(client.app(_appId), _refusal('mandatory updates'));
    });

    test('an answer that is not JSON is a sentence', () async {
      await client.app(_appId);
      for (final body in ['<html>', '[]', '\u{0}']) {
        store.failFirst.add((200, body));
        await expectLater(client.app(_appId), _refusal('JSON object'));
      }
    });

    test('a server nobody answers at is named', () async {
      await store.stop();

      await expectLater(client.app(_appId), _refusal('could not reach'));
    });

    test('a server that never answers is not waited for', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(silent.close);
      silent.listen((_) {});
      final waiting = SubmissionApiClient(
        const MicrosoftStoreCredentials(
          tenantId: 't',
          clientId: 'c',
          clientSecret: 's',
        ),
        apiHost: 'http://127.0.0.1:${silent.port}',
        loginHost: 'http://127.0.0.1:${silent.port}',
        retryDelay: Duration.zero,
        timeout: const Duration(milliseconds: 50),
      );
      addTearDown(waiting.close);

      await expectLater(waiting.app(_appId), _refusal('did not answer'));
    });
  });

  group('an answer of another shape', () {
    // Never an empty answer with exit 0: a script reads that as "no build yet".
    Future<void> refused(String text) async {
      for (final cmd in MicrosoftRead.values) {
        final result = await run(cmd, []);
        expect(result.code, 1, reason: cmd.name);
        expect(result.out, isEmpty, reason: cmd.name);
        expect(result.err, contains(text), reason: cmd.name);
      }
    }

    test('a submission that cannot be named', () async {
      for (final reference in [
        {'id': 42},
        <String, Object?>{},
        'one',
      ]) {
        store.flights
          ..clear()
          ..add({
            'flightId': 'f1',
            'friendlyName': 'Testers',
            'pendingFlightSubmission': reference,
          });
        await refused('a submission without an id');
      }
    });

    test('a flight that cannot be named', () async {
      store.flights.add({'friendlyName': 'Testers'});

      await refused('a flight without an id');
    });

    test('a list of flights that is not one', () async {
      for (final page in [
        '{}',
        '{"value": {}}',
        '{"value": ["Testers"]}',
        '{"value": [], "@nextLink": 2}',
      ]) {
        await client.app(_appId);
        store.failFirst.add((200, page));
        await expectLater(client.flights(_appId), _refusal('list of flights'));
      }
    });

    test('a page of flights that goes missing', () async {
      await client.app(_appId);
      store.failFirst.addAll([
        (200, '{"value": [], "@nextLink": "applications/x/listflights"}'),
        (404, '{}'),
      ]);

      await expectLater(client.flights(_appId), _refusal('(404)'));
    });

    test('a list of flights without an end', () async {
      await client.app(_appId);
      const page = '{"value": [], "@nextLink": "again"}';
      store.failFirst.addAll([(200, page), (200, page), (500, '')]);

      await expectLater(client.flights(_appId), _refusal('has no end'));
    });

    test('names that are not text are left out', () async {
      store.app['primaryName'] = 42;
      store.flights.add({'flightId': 'f1', 'friendlyName': 42});

      final result = await run(MicrosoftRead.status, []);

      expect(result.code, 0);
      expect(result.out, startsWith('==> unnamed app'));
      expect(result.out, contains('flight f1\n'));
    });
  });

  group('the upload address', () {
    test('is taken out of every submission', () async {
      store
        ..submission('1')
        ..submission('2', at: 'f1');

      for (final document in [
        await client.submission(_appId, '1'),
        await client.submission(_appId, '2', flightId: 'f1'),
      ]) {
        expect(document['status'], 'Published');
        expect(jsonEncode(document), isNot(contains(_signature)));
      }
    });

    test('loses its signature in an error that quotes it', () {
      final e = MicrosoftStoreException(
        'could not reach https://bin/x?sv=1&sig=$_signature&sp=rwl today',
      );
      expect(
        e.message,
        'could not reach https://bin/x?sv=1&sig=REDACTED&sp=rwl today',
      );
    });
  });

  group('status', () {
    test('shows the public and every flight, over several pages', () async {
      store
        ..pageSize = 1
        ..publicly(published: '1')
        ..submission('1', packages: [_package('2.0.0.0')])
        ..flight('f1', 'Testers', published: '2', pending: '3')
        ..submission('2', at: 'f1', packages: [_package('2.0.2196.0')])
        ..submission(
          '3',
          at: 'f1',
          status: 'Certification',
          packages: [
            _package('2.0.2201.0'),
            _package('2.0.2196.0', fileStatus: 'PendingDelete'),
          ],
        )
        ..flight('f2', 'Empty');

      final result = await run(MicrosoftRead.status, []);

      expect(result.err, isEmpty);
      expect(result.code, 0);
      expect(
        result.out,
        '==> Test App (9TESTAPP)\n'
        'public\n'
        '  live     2.0.0.0 x64 — published (Published)\n'
        '  pending  nothing\n'
        'flight Testers\n'
        '  live     2.0.2196.0 x64 — published (Published)\n'
        '  pending  2.0.2201.0 x64 — in certification (Certification)\n'
        'flight Empty\n'
        '  live     nothing yet\n'
        '  pending  nothing\n',
      );
    });

    test(
      'says why something was turned down, and how far a rollout is',
      () async {
        store
          ..publicly(published: '1', pending: '2')
          ..submission(
            '1',
            packages: [_package('2.0.1.0')],
            rollout: {
              'isPackageRollout': true,
              'packageRolloutPercentage': 10.0,
            },
          )
          ..submission(
            '2',
            status: 'CertificationFailed',
            details: {
              'errors': [
                {'code': 'Other', 'details': 'it crashed'},
              ],
              'warnings': [
                {'code': 'Listing', 'details': 'no screenshot'},
              ],
              'certificationReports': [
                {'date': '2026-12-28', 'reportUrl': 'https://partner/report'},
              ],
            },
          );

        final result = await run(MicrosoftRead.status, []);

        expect(result.out, contains('rolled out to 10.0%'));
        expect(
          result.out,
          contains(
            '  pending  no packages — failed (CertificationFailed)\n'
            '           error Other: it crashed\n'
            '           warning Listing: no screenshot\n'
            '           certification report: https://partner/report\n',
          ),
        );
      },
    );

    // Partner Center opens this draft by itself when a flight is created there.
    test('a new flight holds an empty draft, told without repeats', () async {
      const empty = {
        'code': 'InvalidParameterValue',
        'details': 'Validation error: NoValidPackages - ',
      };
      store
        ..flight('f1', 'Testers', pending: '1')
        ..submission(
          '1',
          at: 'f1',
          status: 'PendingCommit',
          details: {
            'errors': [empty, empty],
          },
        );

      final result = await run(MicrosoftRead.status, []);

      expect(
        result.out,
        endsWith(
          'flight Testers\n'
          '  live     nothing yet\n'
          '  pending  no packages — a draft nobody committed (PendingCommit)\n'
          '           error InvalidParameterValue: Validation error: '
          'NoValidPackages\n',
        ),
      );
      expect((await buildNumber(['--submitted'])).out, isEmpty);
    });

    test('an app without flights is not an error', () async {
      final result = await run(MicrosoftRead.status, []);

      expect(result.code, 0);
      expect(result.out, isNot(contains('flight')));
    });

    test('a word Microsoft adds later is printed as it is', () async {
      store
        ..publicly(pending: '1')
        ..submission('1', status: 'Quarantined');

      final result = await run(MicrosoftRead.status, []);

      expect(result.out, contains('does not know (Quarantined)'));
    });
  });

  group('build-number', () {
    void testers({String status = 'Certification'}) => store
      ..flight('f1', 'Testers', published: '2', pending: '3')
      ..submission('2', at: 'f1', packages: [_package('2.0.2196.0')])
      ..submission(
        '3',
        at: 'f1',
        status: status,
        packages: [_package('2.0.2201.0')],
      );

    test('prints what testers can install, and nothing else', () async {
      testers();
      final result = await buildNumber();

      expect(result.out, '2196\n');
      expect(result.err, '==> flight Testers holds 2.0.2196.0\n');
      expect(result.code, 0);
    });

    test('counts an accepted build only when asked to', () async {
      const accepted = {
        'PreProcessing',
        'Certification',
        'PendingPublication',
        'Release',
        'Publishing',
        'Published',
      };
      const not = {
        'None',
        'Canceled',
        'PendingCommit',
        'CommitStarted',
        'CommitFailed',
        'PreProcessingFailed',
        'CertificationFailed',
        'ReleaseFailed',
        'PublishFailed',
        'SomethingNew',
      };
      testers();
      for (final status in [...accepted, ...not]) {
        store.submissions['f1/3']!['status'] = status;
        expect(
          (await buildNumber(['--submitted'])).out,
          accepted.contains(status) ? '2201\n' : '2196\n',
          reason: status,
        );
      }
    });

    test('the higher version wins, whichever was sent last', () async {
      testers();
      store.submissions['f1/3']!['packages'] = null;
      store.submissions['f1/3']!['flightPackages'] = [
        _package('1.9.9999.0'),
        _package('2.0.300.0', architecture: 'ARM64'),
      ];

      expect((await buildNumber(['--submitted'])).out, '2196\n');
    });

    test('of several packages the highest counts', () async {
      testers();
      store.submissions['f1/2']!['flightPackages'] = [
        _package('2.0.2100.0', architecture: 'X86'),
        _package('2.0.2196.0'),
        _package('2.0.2050.0', architecture: 'ARM64'),
      ];

      expect((await buildNumber()).out, '2196\n');
    });

    test('a package on its way out does not count', () async {
      testers();
      store.submissions['f1/2']!['flightPackages'] = [
        _package('2.0.2196.0'),
        _package('2.0.2300.0', fileStatus: 'PendingDelete'),
      ];

      expect((await buildNumber()).out, '2196\n');
    });

    test('--public reads what everyone gets', () async {
      testers();
      store
        ..publicly(published: '1')
        ..submission('1', packages: [_package('2.0.2100.0')]);

      expect((await buildNumber(['--public'])).out, '2100\n');
    });

    test('no build is an empty answer, and not a failure', () async {
      store.flight('f1', 'Testers', pending: '3');
      store.submission(
        '3',
        at: 'f1',
        status: 'PreProcessing',
        packages: [
          {'fileName': 'app.msix', 'fileStatus': 'Uploaded', 'version': ''},
        ],
      );

      final result = await buildNumber(['--submitted']);

      expect(result.out, isEmpty);
      expect(result.err, contains('holds no build'));
      expect(result.code, 0);
    });

    test('a version without a build number is not reported as 0', () async {
      store
        ..flight('f1', 'Testers', published: '2')
        ..submission('2', at: 'f1', packages: [_package('2.0.0.0')]);

      final result = await buildNumber();

      expect(result.out, isEmpty);
      expect(result.err, contains('2.0.0.0, which carries no build number'));
      expect(result.code, 0);
    });

    test('a version it cannot read is a failure, not no build', () async {
      store
        ..flight('f1', 'Testers', published: '2')
        ..submission('2', at: 'f1', packages: [_package('2.0')]);

      final result = await buildNumber();

      expect(result.out, isEmpty);
      expect(result.err, contains('"2.0"'));
      expect(result.code, 1);
    });

    test('a flight is found by name or id, and never guessed', () async {
      testers();
      store.flight('f2', 'Staff');

      expect((await buildNumber(['--flight', 'f1'])).out, '2196\n');
      final missing = await buildNumber(['--flight', 'testers']);
      expect(missing.code, 1);
      expect(missing.err, contains('There is: Testers, Staff'));

      store.flight('f3', 'Testers');
      final twice = await buildNumber();
      expect(twice.code, 1);
      expect(twice.err, contains('f1, f3'));
    });

    test('an audience and an app have to be named', () async {
      const cmd = MicrosoftRead.buildNumber;
      final neither = await run(cmd, [], flight: null);
      final both = await run(cmd, ['--public', '--flight', 'x']);
      final noApp = await run(cmd, [], appId: null);

      expect([neither.code, both.code, noApp.code], [1, 1, 1]);
      expect(neither.err, contains('which audience?'));
      expect(both.err, contains('two different audiences'));
      expect(noApp.err, contains('which app?'));
      expect(store.requests, isEmpty);
    });
  });

  test('versions are ordered number by number', () {
    final sorted = [
      for (final text in ['2.0.100.0', '10.0.1.0', '2.0.99.0', '2.1.1.0']) ...[
        PackageVersion.parse(text),
      ],
    ]..sort();
    expect(sorted.map((v) => '$v'), [
      '2.0.99.0',
      '2.0.100.0',
      '2.1.1.0',
      '10.0.1.0',
    ]);
  });

  group('the credential', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('cux_ship_ms'));
    tearDown(() => dir.deleteSync(recursive: true));

    Map<String, String> environment(String? secret) {
      final file = File('${dir.path}/secret');
      if (secret != null) {
        file.writeAsStringSync(secret);
      }
      return {
        'MICROSOFT_STORE_TENANT_ID': 'tenant',
        'MICROSOFT_STORE_CLIENT_ID': 'client',
        'MICROSOFT_STORE_CLIENT_SECRET_PATH': file.path,
      };
    }

    test('is read from the environment, without the trailing newline', () {
      final read = MicrosoftStoreCredentials.fromEnvironment(
        environment('$_secret\n'),
      );
      expect(
        [read.tenantId, read.clientId, read.clientSecret],
        ['tenant', 'client', _secret],
      );
    });

    test('says what is missing', () {
      expect(
        () => MicrosoftStoreCredentials.fromEnvironment(const {
          'MICROSOFT_STORE_CLIENT_ID': 'client',
        }),
        _refusal(
          'MICROSOFT_STORE_TENANT_ID, MICROSOFT_STORE_CLIENT_SECRET_PATH are '
          'not set',
        ),
      );
      expect(
        () => MicrosoftStoreCredentials.fromEnvironment(environment(null)),
        _refusal('does not exist'),
      );
      expect(
        () => MicrosoftStoreCredentials.fromEnvironment(environment(' \n')),
        _refusal('is empty'),
      );
      File('${dir.path}/secret').writeAsBytesSync([0xff, 0xfe]);
      expect(
        () => MicrosoftStoreCredentials.fromEnvironment(environment(null)),
        _refusal('cannot be read'),
      );
    });

    test('the commands read .cux-ship.yaml, then ask for it', () {
      File(
        '${dir.path}/.cux-ship.yaml',
      ).writeAsStringSync('microsoft:\n  app-id: $_appId\n  flight: Testers\n');
      Process.runSync('git', ['init', '-q'], workingDirectory: dir.path);

      for (final command in ['status', 'build-number']) {
        final result = Process.runSync(
          Platform.resolvedExecutable,
          ['--enable-asserts', cliSnapshot, 'microsoft', command],
          workingDirectory: dir.path,
          environment: {
            'MICROSOFT_STORE_TENANT_ID': '',
            'MICROSOFT_STORE_CLIENT_ID': '',
            'MICROSOFT_STORE_CLIENT_SECRET_PATH': '',
          },
        );

        expect(result.exitCode, 1);
        expect('${result.stdout}', isEmpty);
        expect(
          '${result.stderr}',
          startsWith('cux_ship microsoft $command: MICROSOFT_STORE_TENANT_ID'),
        );
      }
    });
  });

  test('only what was accepted counts as accepted', () {
    expect(SubmissionState.of(null), SubmissionState.unknown);
    expect(SubmissionState.unknown.isAccepted, isFalse);
  });
}
