// SPDX-License-Identifier: Apache-2.0
//
// This is the one place in the tool that turns ciphertext into a private key on
// disk, so most of what matters here is what happens *afterwards* and in the
// failure cases: that the plaintext is removed however the run ends, and that a
// credential which did not arrive is loud rather than absent.
//
// sops is faked with a script that cats the file. That is not a shortcut around
// the interesting part — nothing below is about decryption, which sops does and
// is tested by sops. Everything below is about what this does with the result.
import 'dart:convert';
import 'dart:io';

import 'package:cux_ship/src/project.dart';
import 'package:cux_ship/src/secrets.dart';
import 'package:test/test.dart';

import 'cli_snapshot.dart';

late Directory _root;

void write(String relative, String contents) {
  final file = File('${_root.path}/$relative');
  file.parent.createSync(recursive: true);
  file.writeAsStringSync(contents);
}

void executable(String relative, String script) {
  write(relative, script);
  Process.runSync('chmod', ['755', '${_root.path}/$relative']);
}

/// A `sops` that decrypts nothing — `sops -d FILE` becomes `cat FILE`.
void fakeSops() => executable('.bin/sops', '#!/bin/sh\ncat "\$2"\n');

/// A `sops` that fails, the way a machine with no usable identity does.
void brokenSops() =>
    executable('.bin/sops', '#!/bin/sh\necho "no key" >&2\nexit 1\n');

void secrets(String contents) => write('secrets/release.yaml', contents);

File get _secretsFile => File('${_root.path}/secrets/release.yaml');

LoadedSecrets load({Set<String> withhold = const {}}) => loadSecrets(
  repoRoot: _root.path,
  secretsFile: _secretsFile,
  withhold: withhold,
);

String b64(String value) => base64.encode(utf8.encode(value));

Matcher throwsSaying(Object fragment) => throwsA(
  isA<ProjectException>().having((e) => e.message, 'message', fragment),
);

void main() {
  setUp(() {
    _root = Directory.systemTemp.createTempSync('cux_ship_secrets_test');
    fakeSops();
  });

  tearDown(() {
    _root.deleteSync(recursive: true);
  });

  group('the Android signing key', () {
    test('is materialized and pointed at', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ${b64('a keystore')}\n'
        '      password: hunter2\n'
        '      key_alias: upload\n',
      );
      final loaded = load();
      final path = loaded.environment['ANDROID_KEYSTORE_PATH']!;
      expect(File(path).readAsStringSync(), 'a keystore');
      expect(loaded.environment['ANDROID_KEYSTORE_PASSWORD'], 'hunter2');
      expect(loaded.environment['ANDROID_KEY_ALIAS'], 'upload');
      // PKCS12 uses one password for both unless told otherwise.
      expect(loaded.environment['ANDROID_KEY_PASSWORD'], 'hunter2');
      loaded.dispose();
    });

    test('a named instance arrives — it does not merely validate', () {
      // The defect this pins: a credential under a name used to pass every
      // check, report nothing amiss, and set no variables at all.
      secrets(
        'android:\n'
        '  keystores:\n'
        '    amazon:\n'
        '      base64: ${b64('the amazon keystore')}\n'
        '      password: p\n'
        '      key_alias: amazon-key\n',
      );
      final loaded = load();
      expect(loaded.environment['ANDROID_KEYSTORE_PATH'], isNotNull);
      expect(
        File(loaded.environment['ANDROID_KEYSTORE_PATH']!).readAsStringSync(),
        'the amazon keystore',
      );
      expect(loaded.loaded, contains('android.keystores.amazon'));
      loaded.dispose();
    });

    test('two keystores refuse to guess, and name the choices', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload: { base64: ${b64('a')}, password: p, key_alias: x }\n'
        '    amazon: { base64: ${b64('b')}, password: p, key_alias: y }\n',
      );
      expect(load, throwsSaying(contains('--keystore')));
      expect(load, throwsSaying(contains('upload')));
      expect(load, throwsSaying(contains('amazon')));
    });

    test('half configured is refused, naming what is missing', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ${b64('a keystore')}\n'
        '      key_alias: upload\n',
      );
      expect(load, throwsSaying(contains('half configured')));
      expect(load, throwsSaying(contains('password')));
    });
  });

  group('the App Store Connect key', () {
    test('an individual key keeps the name Apple gave it', () {
      // The filename is the only signal of which claims Apple is sent, and it
      // is derived rather than stored — so the assertion is on the file that
      // reaches disk, not on the field round-tripping.
      secrets(
        'apple:\n'
        '  api_keys:\n'
        '    upload:\n'
        '      id: 4LJJBK4Z86KR\n'
        '      kind: individual\n'
        '      private_key_base64: ${b64('the key')}\n',
      );
      final loaded = load();
      final dir = Directory(loaded.environment['API_PRIVATE_KEYS_DIR']!);
      expect(dir.listSync().map((e) => e.uri.pathSegments.last), [
        'ApiKey_4LJJBK4Z86KR.p8',
      ]);
      expect(
        loaded.environment['APPLE_API_PRIVATE_KEY_PATH'],
        endsWith('ApiKey_4LJJBK4Z86KR.p8'),
      );
      loaded.dispose();
    });

    test('a team key is named the other way', () {
      secrets(
        'apple:\n'
        '  api_keys:\n'
        '    team:\n'
        '      id: S5PTZMY9P8\n'
        '      kind: team\n'
        '      private_key_base64: ${b64('the key')}\n',
      );
      final loaded = load();
      expect(
        Directory(
          loaded.environment['API_PRIVATE_KEYS_DIR']!,
        ).listSync().map((e) => e.uri.pathSegments.last),
        ['AuthKey_S5PTZMY9P8.p8'],
      );
      loaded.dispose();
    });

    test('a kind that is neither is refused, saying why it matters', () {
      secrets(
        'apple:\n'
        '  api_keys:\n'
        '    upload:\n'
        '      id: X\n'
        '      kind: personal\n'
        '      private_key_base64: ${b64('k')}\n',
      );
      expect(load, throwsSaying(contains('team or individual')));
    });

    test('an issuer is optional, and says nothing about the kind', () {
      secrets(
        'apple:\n'
        '  api_keys:\n'
        '    upload:\n'
        '      id: X\n'
        '      kind: individual\n'
        '      issuer_id: an-issuer\n'
        '      private_key_base64: ${b64('k')}\n',
      );
      final loaded = load();
      expect(loaded.environment['APPLE_API_ISSUER_ID'], 'an-issuer');
      expect(
        loaded.environment['APPLE_API_PRIVATE_KEY_PATH'],
        endsWith('ApiKey_X.p8'),
      );
      loaded.dispose();
    });
  });

  group('Apple certificates', () {
    test('every one is materialized — a release needs more than one', () {
      secrets(
        'apple:\n'
        '  certificates:\n'
        '    distribution: { p12_base64: ${b64('app store')}, password: a }\n'
        '    developer_id: { p12_base64: ${b64('direct')}, password: b }\n',
      );
      final loaded = load();
      expect(
        File(
          loaded.environment['APPLE_DISTRIBUTION_P12_PATH']!,
        ).readAsStringSync(),
        'app store',
      );
      expect(
        File(
          loaded.environment['APPLE_DEVELOPER_ID_P12_PATH']!,
        ).readAsStringSync(),
        'direct',
      );
      expect(loaded.environment['APPLE_DEVELOPER_ID_P12_PASSWORD'], 'b');
      loaded.dispose();
    });

    test('a misspelt certificate kind is refused, since they are a set', () {
      secrets(
        'apple:\n'
        '  certificates:\n'
        '    developr_id: { p12_base64: ${b64('x')}, password: a }\n',
      );
      expect(load, throwsSaying(contains('developr_id')));
      expect(load, throwsSaying(contains('developer_id')));
    });
  });

  group('the project\'s own', () {
    test('a token goes to the variable it declares', () {
      secrets('tokens:\n  fosshub: { env: FOSSHUB_TOKEN, value: shh }\n');
      final loaded = load();
      expect(loaded.environment['FOSSHUB_TOKEN'], 'shh');
      loaded.dispose();
    });

    test('a token cannot take a name this tool sets', () {
      // Otherwise a token silently redirects a real credential's path.
      secrets(
        'tokens:\n'
        '  sneaky: { env: ANDROID_KEYSTORE_PATH, value: /tmp/mine }\n',
      );
      expect(load, throwsSaying(contains('a name this tool sets')));
    });

    test('a variable name that is not one is refused', () {
      secrets('tokens:\n  x: { env: "not a name", value: v }\n');
      expect(load, throwsSaying(contains('usable variable name')));
    });

    test('an ssh key is written and pointed at', () {
      secrets(
        'ssh_keys:\n'
        '  github_deploy:\n'
        '    base64: ${b64('a private key')}\n'
        '    env: GITHUB_DEPLOY_KEY_PATH\n',
      );
      final loaded = load();
      final path = loaded.environment['GITHUB_DEPLOY_KEY_PATH']!;
      expect(File(path).readAsStringSync(), 'a private key');
      loaded.dispose();
    });
  });

  group('structure', () {
    test('an unknown key names its path and what is legal there', () {
      secrets('apple:\n  certifcates:\n    distribution: { p12_base64: x }\n');
      expect(load, throwsSaying(contains('apple.certifcates')));
      expect(load, throwsSaying(contains('certificates')));
    });

    test('a typo at the top is not read as a credential', () {
      secrets('androd:\n  keystores:\n    upload: { base64: x }\n');
      expect(load, throwsSaying(contains('androd')));
    });

    test('an unknown field of a known credential is refused', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ${b64('a')}\n'
        '      password: p\n'
        '      key_alias: x\n'
        '      passphrase: p\n',
      );
      expect(load, throwsSaying(contains('passphrase')));
    });

    test('an instance name that would not make a filename is refused', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    "../escape": { base64: ${b64('a')}, password: p, key_alias: x }\n',
      );
      expect(load, throwsSaying(contains('usable name')));
    });

    test('everything wrong is reported at once', () {
      secrets(
        'androd:\n'
        '  keystores: {}\n'
        'apple:\n'
        '  certifcates: {}\n',
      );
      expect(load, throwsSaying(contains('androd')));
      expect(load, throwsSaying(contains('certifcates')));
    });
  });

  group('inspecting without decrypting', () {
    test('reports credentials by path, with their fields', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ENC[whatever]\n'
        '      password: ENC[whatever]\n'
        '      key_alias: ENC[whatever]\n',
      );
      final report = inspectSecretKeys(_secretsFile);
      expect(report.problems, isEmpty);
      expect(report.credentials.single.path, 'android.keystores.upload');
      expect(report.credentials.single.fields, [
        'base64',
        'key_alias',
        'password',
      ]);
      expect(report.credentials.single.missing, isEmpty);
    });

    test('sees half configuration without an identity', () {
      // A missing field is a missing *name*, so this is knowable from the
      // encrypted file — which makes this the whole pre-flight, not half of it.
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ENC[whatever]\n',
      );
      final report = inspectSecretKeys(_secretsFile);
      expect(report.credentials.single.missing, ['password', 'key_alias']);
    });

    test('skips the sops block, and only at the top', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ENC[x]\n'
        '      password: ENC[x]\n'
        '      key_alias: ENC[x]\n'
        'sops:\n'
        '  age: []\n',
      );
      expect(inspectSecretKeys(_secretsFile).problems, isEmpty);
    });

    test('agrees with what secrets exec accepts, for the same file', () {
      // NOT a comparison against a shared set — that formulation cannot fail
      // for any input, which is how the previous version of this test stayed
      // green while the two disagreed. One fixture, both paths, diffed.
      const fixtures = {
        'good':
            'android:\n'
            '  keystores:\n'
            '    upload:\n'
            '      base64: YQ==\n'
            '      password: p\n'
            '      key_alias: x\n',
        'unknown section': 'androd:\n  keystores: {}\n',
        'unknown field':
            'android:\n'
            '  keystores:\n'
            '    upload: { base64: YQ==, password: p, key_alias: x, oops: 1 }\n',
        'half configured':
            'android:\n'
            '  keystores:\n'
            '    upload: { base64: YQ== }\n',
      };
      for (final entry in fixtures.entries) {
        secrets(entry.value);
        final report = inspectSecretKeys(_secretsFile);
        final inspectorHappy =
            report.problems.isEmpty &&
            report.credentials.every((c) => c.missing.isEmpty);

        var parserHappy = true;
        try {
          load().dispose();
        } on ProjectException {
          parserHappy = false;
        }

        expect(
          inspectorHappy,
          parserHappy,
          reason:
              'inspect and exec disagree about "${entry.key}" — the '
              'pre-flight is only worth running if it predicts the thing it '
              'runs before',
        );
      }
    });
  });

  group('the Microsoft Store key', () {
    test('travels as a private file, and the ids as they are', () {
      secrets(
        'microsoft:\n'
        '  store_api:\n'
        '    tenant_id: the-tenant\n'
        '    client_id: the-client\n'
        '    client_secret: "s3cret~with.odd-chars"\n',
      );
      final loaded = load();
      addTearDown(loaded.dispose);
      final environment = loaded.environment;

      expect(environment['MICROSOFT_STORE_TENANT_ID'], 'the-tenant');
      expect(environment['MICROSOFT_STORE_CLIENT_ID'], 'the-client');
      expect(
        environment.values.where((v) => v.contains('s3cret')),
        isEmpty,
        reason: 'a process that echoes its environment must not print it',
      );
      final file = File(environment['MICROSOFT_STORE_CLIENT_SECRET_PATH']!);
      expect(file.readAsStringSync(), 's3cret~with.odd-chars');
      expect(file.statSync().modeString(), 'rw-------');
      expect(loaded.loaded, contains('microsoft.store_api'));
    });

    test('is not placed for a caller that does not publish there', () {
      secrets(
        'microsoft:\n'
        '  store_api: { tenant_id: t, client_id: c, client_secret: s }\n',
      );
      final held = load(withhold: {'microsoft.store_api'});
      addTearDown(held.dispose);

      expect(
        held.environment.keys.where((k) => k.startsWith('MICROSOFT_')),
        isEmpty,
      );
      // The variables are also stripped at the end, so this is what shows that
      // the secret was never written out, and that somebody is told.
      expect(held.loaded, isEmpty);
      expect(held.unresolved.single, contains('microsoft.store_api'));
    });

    test('is refused when a part of it is missing', () {
      secrets('microsoft:\n  store_api: { tenant_id: t, client_id: c }\n');

      expect(load, throwsSaying(contains('client_secret')));
    });

    group('added', () {
      /// A `sops set` that writes what it is handed, so the read-back is real.
      void writableSops() => executable('.bin/sops', r'''
#!/bin/sh
case "$1" in
  set)
    [ "$3" = '["microsoft"]["store_api"]' ] && [ "$4" = --value-stdin ] || exit 9
    printf '{"microsoft":{"store_api":%s}}' "$(cat)" > "$2"
    ;;
  *) cat "$2" ;;
esac
''');

      Future<AddResult> add({
        String? tenant = 't',
        String? secret = 's3cret',
      }) => addCredential(
        repoRoot: _root.path,
        secretsFile: _secretsFile,
        kindName: 'microsoft-store',
        instance: '',
        tenantId: tenant,
        clientId: 'c',
        password: secret,
      );

      setUp(() {
        writableSops();
        secrets('{}');
      });

      test('in one write, and says that it expires', () async {
        final result = await add();

        expect(result.path, 'microsoft.store_api');
        expect(result.notes.join(), contains('expires'));
        final loaded = load();
        addTearDown(loaded.dispose);
        expect(loaded.environment['MICROSOFT_STORE_CLIENT_ID'], 'c');

        await expectLater(add(), throwsSaying(contains('--replace')));
      });

      test('not without all three parts', () async {
        await expectLater(
          add(tenant: null),
          throwsSaying(contains('--tenant-id and --client-id')),
        );
        await expectLater(
          add(secret: ''),
          throwsSaying(contains('no client secret')),
        );
        expect(_secretsFile.readAsStringSync(), '{}');
      });

      test('and checked without claiming that it works', () async {
        await add();
        final row = checkCredentials(
          repoRoot: _root.path,
          secretsFile: _secretsFile,
        ).single;

        expect(row.path, 'microsoft.store_api');
        expect(row.state, CheckState.opaque);
        expect(row.detail, contains('never authenticated'));
      });

      test('never from the command line, and the slip is not repeated', () {
        final result = Process.runSync(Platform.resolvedExecutable, [
          '--enable-asserts',
          cliSnapshot,
          ...['secrets', 'add', 'microsoft-store', 's3cret'],
        ], workingDirectory: _root.path);

        expect(result.exitCode, isNot(0));
        final said = '${result.stdout}${result.stderr}';
        expect(said, contains('takes nothing after it'));
        expect(said, isNot(contains('s3cret')));
      });
    });

    test('its secret is never a field sops leaves readable', () {
      expect(
        () => assertSchemaKeepsSecretsEncrypted(
          cleartextFields: {'client_secret'},
        ),
        throwsStateError,
      );
    });
  });

  group('withholding a family the caller does not consume', () {
    // The Play service account is the only credential passed by *value* rather
    // than as a path to a temp file that is gone by the time anyone reads the
    // output. So it is the only one that can escape through something that
    // echoes its environment — and an Xcode script build phase writes its whole
    // environment into the build log. This exact variable reached a public CI
    // log in a sibling project that way.
    test('the Play private key can be kept out of the environment', () {
      secrets('''
android:
  play_service_account:
    json_base64: ${b64('{"private_key":"-----BEGIN PRIVATE KEY-----"}')}
''');
      final result = load();
      final loaded = result.environment;
      expect(
        loaded,
        contains('GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH'),
        reason: 'a path, since 2.0.0',
      );
      expect(
        loaded,
        isNot(contains('GOOGLE_PLAY_SERVICE_ACCOUNT_JSON')),
        reason: 'the by-value name is gone rather than deprecated',
      );
      // The point of the whole change: what a process echoing its environment
      // would print is a filename, not the key.
      expect(
        loaded.values.where((v) => v.contains('BEGIN PRIVATE KEY')),
        isEmpty,
      );
      expect(
        File(
          loaded['GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH']!,
        ).readAsStringSync(),
        contains('BEGIN PRIVATE KEY'),
        reason: 'the file still holds what the caller needs',
      );
      // After the file has been read: dispose takes the directory with it.
      result.dispose();

      final held = load(withhold: {'android.play_service_account'});
      expect(
        held.environment,
        isNot(contains('GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH')),
      );
      // Announced rather than silently absent, the same as every other
      // credential that does not arrive.
      expect(held.unresolved, isNotEmpty);
      held.dispose();
    });

    test('an Apple-only caller gets no Android keystore', () {
      secrets('''
android:
  keystores:
    upload:
      base64: ${b64('keystore')}
      password: pw
      key_alias: upload
''');
      expect(load().environment, contains('ANDROID_KEYSTORE_PATH'));
      expect(
        load(withhold: {'android.keystores'}).environment,
        isNot(contains('ANDROID_KEYSTORE_PATH')),
      );
    });

    // A name that withholds nothing because it is misspelled would put a
    // credential in the environment the caller believes it excluded, and for
    // the Play account that credential is a private key. Silence is the one
    // response this must not have.
    test('a misspelled family is refused rather than ignored', () {
      secrets('''
android:
  keystores:
    upload:
      base64: ${b64('keystore')}
      password: pw
      key_alias: upload
''');
      expect(
        () => load(withhold: {'android.play_service_accounts'}),
        throwsSaying(contains('no such credential family')),
      );
      expect(
        () => load(withhold: {'android.keystores', 'apple.certificates'}),
        throwsSaying(contains('apple.certificates')),
      );
    });

    // The collision guard is derived from the same table the withholding uses,
    // so this proves the derivation rather than a second list. Letting the two
    // drift is silent both ways: a name missing from the guard lets a token
    // overwrite a real credential, and one missing from the table leaves a
    // secret in a child's environment the caller believes it withheld.
    test('a token cannot take a name a credential family already sets', () {
      secrets('''
tokens:
  sneaky:
    env: GOOGLE_PLAY_SERVICE_ACCOUNT_JSON_PATH
    value: not-the-real-one
''');
      expect(load, throwsSaying(contains('a name this tool sets itself')));
    });

    test('every withholdable name is one the materializer acts on', () {
      // Guards the constant against drifting from the code that reads it: a
      // name accepted here but never checked would withhold nothing while
      // reporting success.
      expect(withholdableFamilies, {
        'android.keystores',
        'android.play_service_account',
        'apple.api_keys',
        'microsoft.store_api',
      });
    });
  });

  group('running a command', () {
    test('the plaintext is gone when the run ends', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ${b64('a keystore')}\n'
        '      password: p\n'
        '      key_alias: x\n',
      );
      final loaded = load();
      final path = loaded.environment['ANDROID_KEYSTORE_PATH']!;
      expect(File(path).existsSync(), isTrue);
      loaded.dispose();
      expect(File(path).existsSync(), isFalse);
    });

    test('what was loaded is reported by path', () {
      secrets(
        'android:\n'
        '  keystores:\n'
        '    upload:\n'
        '      base64: ${b64('a')}\n'
        '      password: p\n'
        '      key_alias: x\n'
        '  play_service_account:\n'
        '    json_base64: ${b64('{}')}\n',
      );
      final loaded = load();
      expect(loaded.loaded, [
        'android.keystores.upload',
        'android.play_service_account',
      ]);
      loaded.dispose();
    });

    test('a sops that cannot decrypt says so, and writes nothing', () {
      brokenSops();
      secrets('android:\n  keystores:\n    upload: { base64: YQ== }\n');
      expect(load, throwsA(isA<ProjectException>()));
    });
  });

  group('--only against the materializer', () {
    /// Two keystores and two api keys, which is the shape that makes selection
    /// ambiguous. Neither consuming project holds it, so it only exists here.
    void everyFamily() => secrets(
      'android:\n'
      '  keystores:\n'
      '    upload:\n'
      '      base64: ${b64('one')}\n'
      '      password: p\n'
      '      key_alias: a\n'
      '    mirror:\n'
      '      base64: ${b64('two')}\n'
      '      password: p\n'
      '      key_alias: a\n'
      '  play_service_account:\n'
      '    json_base64: ${b64('{}')}\n'
      'microsoft:\n'
      '  store_api:\n'
      '    tenant_id: t\n'
      '    client_id: c\n'
      '    client_secret: s\n'
      'apple:\n'
      '  api_keys:\n'
      '    upload:\n'
      '      id: AAA\n'
      '      kind: individual\n'
      '      private_key_base64: ${b64('k1')}\n'
      '    admin:\n'
      '      id: BBB\n'
      '      kind: team\n'
      '      issuer_id: iii\n'
      '      private_key_base64: ${b64('k2')}\n'
      '  certificates:\n'
      '    distribution:\n'
      '      p12_base64: ${b64('c')}\n'
      '      password: p\n'
      '  profiles:\n'
      '    ios_appstore:\n'
      '      base64: ${b64('p')}\n'
      'tokens:\n'
      '  wanted:\n'
      '    env: WANTED_TOKEN\n'
      '    value: v\n'
      '  unwanted:\n'
      '    env: UNWANTED_TOKEN\n'
      '    value: v\n'
      'ssh_keys:\n'
      '  deploy:\n'
      '    env: DEPLOY_KEY_PATH\n'
      '    base64: ${b64('k')}\n'
      'placed:\n'
      '  env_production:\n'
      '    path: lib/env/production.dart\n'
      '    base64: ${b64('// generated')}\n',
    );

    Set<String> placed(LoadedSecrets loaded) => loaded.environment.keys
        .toSet()
        .difference(Platform.environment.keys.toSet());

    // The assertion a comment in secrets_only.dart claimed existed and did not.
    // A filter that disagrees with the placer either strips something live or
    // fails to strip something present, and both are silent.
    test('every placed variable is one variablesForCredential names', () {
      everyFamily();
      final loaded = loadSecrets(
        repoRoot: _root.path,
        secretsFile: _secretsFile,
        keystore: 'upload',
        apiKey: 'upload',
      );
      final derived = {
        for (final entry in variablesByCredential(_secretsFile).entries)
          ...entry.value,
      };
      expect(
        placed(loaded).difference(derived),
        isEmpty,
        reason: 'materialization exports something the filter cannot see',
      );

      // The other direction, which the doc comment also promises and which was
      // unasserted: a name the filter derives but nothing ever exports would
      // strip an *ambient* variable out of a child, silently.
      //
      // Checked over the families whose names do not depend on which instance
      // was selected — the singular ANDROID_*/APPLE_API_* names are filled by
      // one chosen instance, so the union legitimately exceeds what is placed.
      final instanceNamed = {
        for (final entry in variablesByCredential(_secretsFile).entries)
          if (entry.key.startsWith('apple.certificates.') ||
              entry.key.startsWith('apple.profiles.') ||
              entry.key.startsWith('tokens.') ||
              entry.key.startsWith('ssh_keys.'))
            ...entry.value,
      };
      expect(
        instanceNamed.difference(placed(loaded)),
        isEmpty,
        reason: 'the filter names something materialization never exports',
      );
      loaded.dispose();
    });

    test('an unnamed credential is not placed', () {
      everyFamily();
      final loaded = loadSecrets(
        repoRoot: _root.path,
        secretsFile: _secretsFile,
        only: {'tokens.wanted'},
      );
      expect(placed(loaded), contains('WANTED_TOKEN'));
      expect(placed(loaded), isNot(contains('UNWANTED_TOKEN')));
      expect(placed(loaded), isNot(contains('ANDROID_KEYSTORE_PATH')));
      loaded.dispose();
    });

    // The deadlock: --only names an instance, and _select must take it rather
    // than demanding the flag that is refused alongside --only.
    test('an instance named in --only resolves the ambiguity', () {
      everyFamily();
      final loaded = loadSecrets(
        repoRoot: _root.path,
        secretsFile: _secretsFile,
        only: {'android.keystores.mirror'},
      );
      expect(placed(loaded), contains('ANDROID_KEYSTORE_PATH'));
      expect(
        File(loaded.environment['ANDROID_KEYSTORE_PATH']!).readAsStringSync(),
        'two',
        reason: 'the instance --only named must be the one materialized',
      );
      loaded.dispose();
    });

    // Reported rather than reproduced by a consumer: neither project holds two
    // of anything, so this shape exists only in this fixture.
    test('a family with two members points at --only, not --keystore', () {
      everyFamily();
      expect(
        () => loadSecrets(
          repoRoot: _root.path,
          secretsFile: _secretsFile,
          only: {'android.keystores.upload', 'android.keystores.mirror'},
        ),
        throwsSaying(
          allOf(
            contains('--only android.keystores.<name>'),
            isNot(contains('--keystore')),
          ),
        ),
      );
    });

    // Storyteller's finding: the directory handed the child every key.
    test('only the named api key reaches the key directory', () {
      everyFamily();
      final loaded = loadSecrets(
        repoRoot: _root.path,
        secretsFile: _secretsFile,
        only: {'apple.api_keys.upload'},
      );
      final dir = Directory(loaded.environment['API_PRIVATE_KEYS_DIR']!);
      expect(dir.listSync().map((f) => f.path.split('/').last).toList(), [
        'ApiKey_AAA.p8',
      ], reason: 'the unnamed key was materialized beside the named one');
      loaded.dispose();
    });
  });

  group('spawnFor', () {
    // **A shebang is a POSIX kernel feature.** `./ci-release.sh` runs on Linux
    // and macOS because the kernel reads the `#!` line; Windows has no such
    // step, so CreateProcess is handed a `.sh` it cannot execute and Dart
    // reports "The system cannot find the file specified" — naming a file that
    // is right there. Third POSIX-only seam found on that platform, each one
    // chokepoint deeper than the last: the probe path, then the PATH fallback,
    // then this.
    //
    // Only the pass-through half is assertable here; the bash-prefixing half
    // needs Windows, and saying so beats a test that pretends otherwise.

    test('leaves a command alone on this platform', () {
      expect(spawnFor(['./ci-release.sh', 'windowsportable']), [
        './ci-release.sh',
        'windowsportable',
      ]);
      expect(spawnFor(['flutter', 'build']), ['flutter', 'build']);
    }, testOn: '!windows');

    test('an empty command is not rewritten into one', () {
      // `command.first` on an empty list throws, and an exec with no child is
      // a usage error that belongs upstream rather than a crash here.
      expect(spawnFor([]), isEmpty);
    });

    test('the WSL shim is told apart from a real bash, by location', () {
      // **Layer four, and the one that looked like the script failing.** A
      // GitHub Windows runner has two `bash.exe`: Git Bash, and the WSL
      // launcher in System32. With no distribution installed the launcher
      // exits 255 saying so — which reads as the child failing rather than as
      // bash never having run. GitHub's own `shell: bash` steps name Git Bash
      // absolutely, so the parent rode the right one and the child, spawned as
      // bare `bash`, got the shim.
      //
      // Location is what actually separates them, so location is what is
      // tested — and this half is pure, which is why it is assertable here.
      expect(isWslShim(r'C:\Windows\System32\bash.exe'), isTrue);
      expect(isWslShim(r'c:\windows\system32\BASH.EXE'), isTrue);
      expect(isWslShim('C:/Windows/System32/bash.exe'), isTrue);
      expect(isWslShim(r'C:\Windows\SysWOW64\bash.exe'), isTrue);

      expect(isWslShim(r'C:\Program Files\Git\bin\bash.exe'), isFalse);
      expect(
        isWslShim(r'C:\Users\me\scoop\apps\git\current\bin\bash.exe'),
        isFalse,
      );
      expect(isWslShim('/bin/bash'), isFalse);
    });

    test('a path merely mentioning system32 is not the shim', () {
      // The check is a path-segment question, not a substring one — a project
      // checked out somewhere unfortunate must not lose its bash.
      expect(isWslShim(r'C:\src\system32-notes\bin\bash.exe'), isFalse);
      expect(isWslShim(r'D:\windows-builds\bin\bash.exe'), isFalse);
    });

    test('a non-script child is never wrapped, on any platform', () {
      // The rule is scoped to shell scripts on purpose: wrapping anything else
      // in bash would change how every ordinary binary is launched, on the one
      // platform nobody here runs day to day.
      expect(spawnFor(['flutter', 'build', 'windows']).first, 'flutter');
      expect(spawnFor(['dart', 'run', 'x.dart']).first, 'dart');
    });
  });
}
