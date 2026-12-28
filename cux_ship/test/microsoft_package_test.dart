// SPDX-License-Identifier: Apache-2.0
//
// The version of a Windows package: made from a build, read back out of the
// package, and compared with the manifest beside it.
//
// The packages here are built by these tests. The shape of the two documents is
// Microsoft's published schema, and no package a real build made has been
// through this reader yet — docs/design/microsoft-store.md says so too.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' hide ZLibEncoder;
import 'package:cux_ship/src/baked_facts.dart';
import 'package:cux_ship/src/build_manifest.dart';
import 'package:cux_ship/src/microsoft/package_identity.dart';
import 'package:cux_ship/src/microsoft/package_version.dart';
import 'package:cux_ship/src/release.dart' show ReleaseException;
import 'package:test/test.dart';

import 'cli_snapshot.dart';

String _package({
  String version = '2.0.2196.0',
  String? architecture = 'x64',
  String prefix = '',
}) {
  final p = prefix.isEmpty ? '' : '$prefix:';
  final xmlns = prefix.isEmpty ? 'xmlns' : 'xmlns:$prefix';
  final arch = architecture == null
      ? ''
      : ' ProcessorArchitecture="$architecture"';
  return '<?xml version="1.0" encoding="utf-8"?>\n'
      '<${p}Package $xmlns="http://schemas.microsoft.com/appx/manifest/'
      'foundation/windows10">\n'
      '  <${p}Identity Name="1234Example.App" Publisher="CN=Example" '
      'Version="$version"$arch/>\n'
      '</${p}Package>\n';
}

String _bundle({String version = '2.0.2196.0', String? packages}) =>
    '<?xml version="1.0" encoding="utf-8"?>\n'
    '<Bundle xmlns="http://schemas.microsoft.com/appx/2013/bundle">\n'
    '  <Identity Name="1234Example.App" Publisher="CN=Example" '
    'Version="$version"/>\n'
    '  <Packages>\n'
    '${packages ?? '${_inner('x64')}${_inner('arm64')}'}'
    '  </Packages>\n'
    '</Bundle>\n';

String _inner(String architecture, {String version = '2.0.2196.0'}) =>
    '    <Package Type="application" Version="$version" '
    'Architecture="$architecture" FileName="app_$architecture.msix"/>\n';

/// A zip of one entry with its sizes in zip64 fields and after the data, which
/// is how `makeappx` writes one and `ZipEncoder` does not.
///
/// [sizeAt] is where the end record keeps the size of the central directory.
({Uint8List bytes, int sizeAt}) _zip64(String name, List<int> data) {
  Uint8List n(List<(int width, int value)> fields) {
    final out = BytesBuilder();
    for (final (width, value) in fields) {
      final field = ByteData(8)..setUint64(0, value, Endian.little);
      out.add(field.buffer.asUint8List(0, width));
    }
    return out.toBytes();
  }

  const unknown = 0xFFFFFFFF;
  final file = utf8.encode(name);
  final packed = ZLibEncoder(raw: true).convert(data);
  final crc = getCrc32(data);

  final out = BytesBuilder()
    ..add(n([(4, 0x04034b50), (2, 45), (2, 8), (2, 8), (4, 0), (4, 0)]))
    ..add(n([(4, 0), (4, 0), (2, file.length), (2, 0)]))
    ..add(file)
    ..add(packed)
    ..add(n([(4, 0x08074b50), (4, crc), (8, packed.length), (8, data.length)]));
  final directoryAt = out.length;
  out
    ..add(n([(4, 0x02014b50), (2, 45), (2, 45), (2, 8), (2, 8), (4, 0)]))
    ..add(n([(4, crc), (4, unknown), (4, unknown), (2, file.length), (2, 28)]))
    ..add(n([(2, 0), (2, 0), (2, 0), (4, 0), (4, unknown)]))
    ..add(file)
    ..add(n([(2, 1), (2, 24), (8, data.length), (8, packed.length), (8, 0)]));
  final endAt = out.length;
  out
    ..add(n([(4, 0x06064b50), (8, 44), (2, 45), (2, 45), (4, 0), (4, 0)]))
    ..add(n([(8, 1), (8, 1), (8, endAt - directoryAt), (8, directoryAt)]))
    ..add(n([(4, 0x07064b50), (4, 0), (8, endAt), (4, 1)]))
    ..add(n([(4, 0x06054b50), (2, 0), (2, 0), (2, 0xFFFF), (2, 0xFFFF)]))
    ..add(n([(4, unknown), (4, unknown), (2, 0)]));
  return (bytes: out.toBytes(), sizeAt: endAt + 40);
}

Matcher _refusal(String text) => throwsA(
  isA<ReleaseException>().having((e) => e.message, 'message', contains(text)),
);

Matcher _malformed(String text) => throwsA(
  isA<FormatException>().having((e) => e.message, 'message', contains(text)),
);

void main() {
  group('the version of a build', () {
    PackageVersion make(String name, String build) =>
        PackageVersion.forBuild(versionName: name, buildNumber: build);

    test('the build number takes the third place, and the fourth is 0', () {
      expect('${make('2.0.1', '2196')}', '2.0.2196.0');
      expect('${make('2.0.1-beta.1', '2196')}', '2.0.2196.0');
    });

    test('the largest build number there is room for is 65535', () {
      expect('${make('2.0.1', '65535')}', '2.0.65535.0');
      expect(() => make('2.0.1', '65536'), _malformed('from 1 to 65535'));
    });

    test('a build number that is not a plain positive number is refused', () {
      for (final build in ['0', '-1', '+5', '0x10', '', 'abc']) {
        expect(() => make('2.0.1', build), _malformed('build number'));
      }
    });

    test('a version the Store cannot take is refused', () {
      expect(() => make('0.9.0', '5'), _malformed('first number is 0'));
      expect(() => make('65536.0.0', '5'), _malformed('above 65535'));
      expect(() => make('1.65536.0', '5'), _malformed('above 65535'));
      expect(() => make('two', '5'), _malformed('not of the form'));
    });

    test('a version reads back as what was written', () {
      expect(PackageVersion.parse('2.0.2196.0'), make('2.0.1', '2196'));
      for (final text in ['2.0.1', '2.0.1.65536', '2.0.1.0.0', '2.0.x.0']) {
        expect(() => PackageVersion.parse(text), _malformed('four numbers'));
      }
    });
  });

  group('the two documents', () {
    test('a package says who it is', () {
      final identity = readPackageManifest(_package());

      expect(identity.name, '1234Example.App');
      expect(identity.publisher, 'CN=Example');
      expect('${identity.version}', '2.0.2196.0');
      expect(identity.architectures, {'x64'});
    });

    test('a package that names no processor is neutral', () {
      final identity = readPackageManifest(_package(architecture: null));
      expect(identity.architectures, {'neutral'});
    });

    test('a namespace bound to a prefix reads the same', () {
      final identity = readPackageManifest(_package(prefix: 'f'));
      expect(identity.name, '1234Example.App');
    });

    test('a bundle runs on what its application packages run on', () {
      final identity = readBundleManifest(
        _bundle(
          packages:
              '${_inner('x64')}${_inner('arm64')}'
              '<Package Type="resource" Version="1.0.0.0" '
              'FileName="language-de.msix"/>',
        ),
      );

      expect('${identity.version}', '2.0.2196.0');
      expect(identity.architectures, {'x64', 'arm64'});
    });

    test('a bundle of applications that disagree is refused', () {
      expect(
        () => readBundleManifest(
          _bundle(
            packages:
                '${_inner('x64')}${_inner('arm64', version: '2.0.2195.0')}',
          ),
        ),
        _malformed('different versions (2.0.2196.0, 2.0.2195.0)'),
      );
    });

    test('a bundle stamped with the date still says which build it holds', () {
      final identity = readBundleManifest(_bundle(version: '2026.1228.1415.0'));

      expect('${identity.version}', '2026.1228.1415.0');
      expect('${identity.applicationVersion}', '2.0.2196.0');
    });

    test('a bundle with no application in it is refused', () {
      expect(
        () => readBundleManifest(_bundle(packages: '')),
        _malformed('no application package'),
      );
    });

    test('the wrong document, or one with no identity, is refused', () {
      expect(() => readPackageManifest(_bundle()), _malformed('<Bundle>'));
      expect(
        () => readPackageManifest('<Package/>'),
        _malformed('0 Identity elements'),
      );
      expect(
        () => readPackageManifest(
          '<Package><Identity Version="1.0.0.0"/></Package>',
        ),
        _malformed('no Name'),
      );
    });
  });

  group('files', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('cux_ship_msix'));
    tearDown(() => dir.deleteSync(recursive: true));

    String write(String name, Map<String, List<int>> entries) {
      final archive = Archive();
      for (final MapEntry(key: entry, value: bytes) in entries.entries) {
        archive.add(ArchiveFile.bytes(entry, bytes));
      }
      final path = '${dir.path}/$name';
      File(path).writeAsBytesSync(ZipEncoder().encode(archive));
      return path;
    }

    String msix({String version = '2.0.2196.0'}) => write('app.msix', {
      'app.exe': List.filled(5000, 7),
      'AppxManifest.xml': utf8.encode(_package(version: version)),
    });

    test('an msix and an msixbundle both read', () {
      expect('${readBakedFacts(msix(), 'msix')?.packageVersion}', '2.0.2196.0');

      final bundle = write('app.msixbundle', {
        'AppxMetadata/AppxBundleManifest.xml': utf8.encode(_bundle()),
      });
      final facts = readBakedFacts(bundle, 'msixbundle');
      expect('${facts?.packageVersion}', '2.0.2196.0');
      expect(facts?.source, 'AppxMetadata/AppxBundleManifest.xml');
    });

    test('a bundle is compared by its application, and its own is said', () {
      final facts = readBakedFacts(
        write('app.msixbundle', {
          'AppxMetadata/AppxBundleManifest.xml': utf8.encode(
            _bundle(version: '2026.1228.1415.0'),
          ),
        }),
        'msixbundle',
      );

      expect('${facts?.packageVersion}', '2.0.2196.0');
      expect(facts?.source, contains('in a bundle versioned 2026.1228.1415.0'));
    });

    test('a package laid out as makeappx does reads, and damaged refuses', () {
      final path = '${dir.path}/zip64.msix';
      final (:bytes, :sizeAt) = _zip64(
        'AppxManifest.xml',
        utf8.encode(_package()),
      );
      File(path).writeAsBytesSync(bytes);
      expect('${readPackageIdentity(path, 'msix').version}', '2.0.2196.0');

      // The top byte of a 64-bit size, which makes it negative.
      bytes[sizeAt + 7] = 0xFF;
      File(path).writeAsBytesSync(bytes);
      expect(
        () => readPackageIdentity(path, 'msix'),
        _refusal('sizes that run past its own bytes'),
      );
    });

    test('a manifest that starts with a byte order mark reads', () {
      final path = write('bom.msix', {
        'AppxManifest.xml': [0xEF, 0xBB, 0xBF, ...utf8.encode(_package())],
      });
      expect('${readPackageIdentity(path, 'msix').version}', '2.0.2196.0');
    });

    test('a bundle named as a package is refused', () {
      final path = write('app.msix', {
        'AppxMetadata/AppxBundleManifest.xml': utf8.encode(_bundle()),
      });
      expect(
        () => readBakedFacts(path, 'msix'),
        _refusal('there is no AppxManifest.xml'),
      );
    });

    test('a file cut short anywhere is a refusal, never a crash', () {
      final whole = File(msix()).readAsBytesSync();
      final path = '${dir.path}/cut.msix';
      for (var length = 0; length < whole.length; length += 7) {
        File(path).writeAsBytesSync(whole.sublist(0, length));
        expect(
          () => readPackageIdentity(path, 'msix'),
          throwsA(isA<ReleaseException>()),
          reason: 'cut to $length of ${whole.length} bytes',
        );
      }
    });

    test('a package whose manifest is damaged is a refusal', () {
      final path = msix();
      final bytes = File(path).readAsBytesSync();
      // The name appears first in the entry's own header, with the compressed
      // document straight after it, so this lands on its first byte.
      const name = 'AppxManifest.xml';
      final at = latin1.decode(bytes).indexOf(name) + name.length;
      bytes[at] = 0xFF;
      File(path).writeAsBytesSync(bytes);

      expect(
        () => readBakedFacts(path, 'msix'),
        _refusal('AppxManifest.xml could not be read out of it'),
      );
    });

    test('a file that is not a zip is a refusal', () {
      final path = '${dir.path}/text.msix';
      File(path).writeAsStringSync('not a package');
      expect(
        () => readBakedFacts(path, 'msix'),
        _refusal('cannot cross-check text.msix'),
      );
    });

    test('a manifest the reader cannot walk names the file', () {
      final path = msix(version: 'latest');
      expect(
        () => readBakedFacts(path, 'msix'),
        _refusal('could not read AppxManifest.xml out of app.msix'),
      );
    });

    ProcessResult writeManifest(String artifact) =>
        Process.runSync(Platform.resolvedExecutable, [
          '--enable-asserts',
          cliSnapshot,
          'manifest',
          'write',
          '--artifact',
          artifact,
          '--platform',
          'windows',
          '--format',
          'msix',
          '--version-name',
          '2.0.1',
          '--build-number',
          '2196',
          '--git-sha',
          'd9c394bd9c394bd9c394bd9c394bd9c394bd9c39',
          '--no-dirty',
        ], workingDirectory: dir.path);

    test('manifest write takes this build and says what it checked', () {
      final artifact = msix();
      final result = writeManifest(artifact);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        '${result.stdout}',
        contains('build number and major.minor agree with AppxManifest.xml'),
      );
      expect(File('$artifact.manifest.json').existsSync(), isTrue);
    });

    test('manifest write takes a default version, and names the gap', () {
      final artifact = msix(version: '2.0.1.0');
      final result = writeManifest(artifact);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect('${result.stdout}', contains('carries no build number'));
      expect(File('$artifact.manifest.json').existsSync(), isTrue);
    });

    test('manifest write refuses another build, and writes nothing', () {
      final artifact = msix(version: '2.0.2195.0');
      final result = writeManifest(artifact);

      expect(result.exitCode, 1);
      expect('${result.stderr}', contains('2.0.2195.0'));
      expect(File('$artifact.manifest.json').existsSync(), isFalse);
    });
  });

  group('the comparison', () {
    String check(
      String found, {
      String versionName = '2.0.1',
      String buildNumber = '2196',
    }) => describeCrossCheck(
      versionName: versionName,
      buildNumber: buildNumber,
      format: 'msix',
      baked: BakedFacts(
        versionName: null,
        buildNumber: null,
        source: 'AppxManifest.xml',
        packageVersion: PackageVersion.parse(found),
      ),
    );

    test('a match proves the build number and not the patch', () {
      expect(
        check('2.0.2196.0'),
        'cross-check: build number and major.minor agree with AppxManifest.xml '
        '(2.0.2196.0), patch taken on trust',
      );
    });

    test('a default version is written, without claiming the build number', () {
      expect(check('2.0.1.0'), contains('build number taken on trust'));
      // The case that used to work and must go on working: no package version
      // exists for a 0.x app, and the default form still names it.
      expect(
        check('0.9.0.0', versionName: '0.9.0'),
        contains('build number taken on trust'),
      );
    });

    test('a patch equal to the build number counts as the build number', () {
      expect(
        check('2.0.5.0', versionName: '2.0.5', buildNumber: '5'),
        contains('build number and major.minor agree'),
      );
    });

    test('anything else is another build', () {
      for (final found in [
        '2.0.2195.0',
        '2.1.2196.0',
        '3.0.2196.0',
        '2.0.2196.1',
        '2.0.1.1',
      ]) {
        expect(
          () => check(found),
          _refusal('manifest 2.0.1 (2196) makes 2.0.2196.0, artifact $found'),
        );
      }
    });

    test('a version name of four numbers has no default form', () {
      expect(
        () => check('2.0.1.0', versionName: '2.0.1.5'),
        _refusal('none possible: the version name "2.0.1.5"'),
      );
      expect(
        check('2.0.1.0', versionName: '2.0.1-beta.1'),
        contains('build number taken on trust'),
      );
    });

    test('a refusal says when the manifest has no package version at all', () {
      expect(
        () => check('1.0.0.0', versionName: '0.9.0'),
        _refusal('none possible: the version name is "0.9.0"'),
      );
    });
  });

  group('microsoft package-version', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('cux_ship_pkgv'));
    tearDown(() => dir.deleteSync(recursive: true));

    ProcessResult run(List<String> args) =>
        Process.runSync(Platform.resolvedExecutable, [
          '--enable-asserts',
          cliSnapshot,
          'microsoft',
          'package-version',
          ...args,
        ], workingDirectory: dir.path);

    test('prints the version and nothing else, away from any project', () {
      final result = run(['--version-name', '2.0.1', '--build-number', '2196']);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect('${result.stdout}'.trimRight(), '2.0.2196.0');
      expect('${result.stderr}', isEmpty);
    });

    test('takes the version name from pubspec.yaml', () {
      File('${dir.path}/pubspec.yaml').writeAsStringSync(
        'name: consumer\nversion: 3.4.5+1\nenvironment:\n  sdk: ^3.12.2\n',
      );
      Process.runSync('git', ['init', '-q'], workingDirectory: dir.path);

      final result = run(['--build-number', '2196']);

      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect('${result.stdout}'.trimRight(), '3.4.2196.0');
    });

    test('prints nothing on stdout when it refuses', () {
      for (final args in [
        ['--version-name', '2.0.1'],
        ['--version-name', '2.0.1', '--build-number', '65536'],
      ]) {
        final result = run(args);

        expect(result.exitCode, 1);
        expect('${result.stdout}', isEmpty);
        expect('${result.stderr}', contains('microsoft package-version:'));
      }
    });
  });
}
