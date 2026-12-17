// What a verb runs for when `--build` and `--release` are left out.
//
// **Through a probe rather than through each verb**, because the defaults are
// `CandidateCommand`'s and every verb asks them the same way: release first,
// then the build for that release. Which source a verb asks is one getter, and
// the last group pins the two that matter — `internal`'s and everybody
// else's — so the wiring is not something only the verbs' own suites know.
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:cux_ship/provenance.dart' show Git;
import 'package:cux_train/src/candidate_command.dart';
import 'package:cux_train/src/internal_command.dart';
import 'package:cux_train/src/status_command.dart';
import 'package:test/test.dart';

late Directory _root;
late Directory _origin;
late Git _git;

/// Prints `version+build`, asked the way every verb asks.
class _Probe extends CandidateCommand {
  _Probe(this.source, {required super.output, required super.root});

  final CandidateBuildSource source;

  @override
  CandidateBuildSource get buildSource => source;

  @override
  String get name => 'probe';

  @override
  String get description => 'Prints the candidate.';

  @override
  Future<void> run() async {
    final version = candidateRelease();
    final build = candidateBuild(version: version);
    output.write('$version+$build');
  }
}

Future<String> _probe(
  List<String> args, {
  CandidateBuildSource source = CandidateBuildSource.recordedAtInternal,
}) async {
  final output = StringBuffer();
  final runner = CommandRunner<void>('cux_train', 'under test')
    ..addCommand(_Probe(source, output: output, root: _root.path));
  await runner.run(['probe', ...args]);
  return output.toString();
}

void _write(String relative, String text) {
  final file = File('${_root.path}/$relative')..createSync(recursive: true);
  file.writeAsStringSync(text);
}

void _commit(String message) {
  File('${_root.path}/file.txt').writeAsStringSync(message);
  _git.run(['add', '-A']);
  _git.run(['commit', '-q', '-m', message]);
}

void _tag(String name) => _git.run(['tag', '-a', name, '-m', name]);

/// Gives HEAD [number] the way git-buildnumber does, and publishes it.
void _numberHead(int number) {
  _git.run([
    'notes',
    '--ref=refs/notes/buildnumbers',
    'add',
    '-f',
    '-m',
    '$number',
    'HEAD',
  ]);
  _git.run(['push', '-q', 'origin', 'refs/notes/buildnumbers']);
}

/// Matches a refusal whose message contains every one of [parts].
Matcher _refusal(List<String> parts) => throwsA(
  isA<UsageException>().having(
    (e) => e.message,
    'message',
    allOf([for (final part in parts) contains(part)]),
  ),
);

void main() {
  setUp(() {
    _root = Directory.systemTemp.createTempSync('cux_train_defaults');
    _origin = Directory.systemTemp.createTempSync('cux_train_origin');
    Git(_origin.path).run(['init', '-q', '--bare']);
    _git = Git(_root.path);
    _git.run(['init', '-q', '-b', 'main']);
    _git.run(['config', 'user.email', 'test@example.com']);
    _git.run(['config', 'user.name', 'Test']);
    _git.run(['remote', 'add', 'origin', _origin.path]);
    _commit('a release');
    _write('pubspec.yaml', 'name: app\nversion: 1.9.13+167\n');
  });

  tearDown(() {
    _root.deleteSync(recursive: true);
    _origin.deleteSync(recursive: true);
  });

  group('the release, without --release', () {
    test('is the pubspec version, without its +build', () async {
      _tag('promoted/play/internal/v1.9.13+2300');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is read from the app-dir .cux-ship.yaml declares', () async {
      // The root's pubspec says one thing and the app's another: the app's is
      // the one `cux_ship` uploads under, so it is the one that names the
      // release.
      _write('.cux-ship.yaml', 'app-dir: app\n');
      _write('app/pubspec.yaml', 'name: app\nversion: 2.0.0+3\n');
      _tag('promoted/play/internal/v2.0.0+2400');
      expect(await _probe([]), '2.0.0+2400');
    });

    test('is refused when there is no pubspec, naming the path', () async {
      _write('.cux-ship.yaml', 'app-dir: app\n');
      await expectLater(
        _probe(['--build', '2300']),
        _refusal(['app/pubspec.yaml', '--release']),
      );
    });

    test('is refused when the pubspec has no version line', () async {
      _write('pubspec.yaml', 'name: app\n');
      await expectLater(
        _probe(['--build', '2300']),
        _refusal(['version: X.Y.Z', '--release']),
      );
    });

    test('is not read when --release is given empty', () async {
      // `--release "$VERSION"` with the variable unset. The pubspec has an
      // answer, and using it would run for a release nobody named.
      await expectLater(
        _probe(['--build', '2300', '--release', '']),
        _refusal(['empty value']),
      );
    });
  });

  group('the build, from the records at internal', () {
    test('is the newest build of the release recorded there', () async {
      _tag('promoted/play/internal/v1.9.13+2300');
      _tag('promoted/appstore/ios/internal/v1.9.13+2310');
      expect(await _probe([]), '1.9.13+2310');
    });

    test('is never one a destination refused', () async {
      _tag('promoted/play/internal/v1.9.13+2300');
      _tag('refused/play/internal/v1.9.13+2310');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is never another release\'s', () async {
      _tag('promoted/play/internal/v1.9.13+2300');
      _tag('promoted/play/internal/v1.9.14+2320');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is never one recorded at another stage', () async {
      // A build promoted to beta was at internal first, so this only differs
      // from the internal record when the internal record is missing — which
      // is the case where guessing from beta would be guessing.
      _tag('promoted/play/internal/v1.9.13+2300');
      _tag('promoted/play/beta/v1.9.13+2310');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is refused when nothing is recorded, naming --build', () async {
      await expectLater(
        _probe([]),
        _refusal(['promoted/<destination>/internal/v1.9.13+N', '--build']),
      );
    });

    test('is not looked up when --build is given', () async {
      _tag('promoted/play/internal/v1.9.13+2310');
      expect(await _probe(['--build', '2300']), '1.9.13+2300');
    });
  });

  group('the build, from HEAD\'s git-buildnumber', () {
    const head = CandidateBuildSource.head;

    test('is the number on HEAD', () async {
      _numberHead(2307);
      expect(await _probe([], source: head), '1.9.13+2307');
    });

    test('is fetched from the remote when this clone lacks it', () async {
      // A default clone does not carry the notes ref. Without the fetch this
      // reads as "HEAD has no number", and the advice that follows — claim
      // one — would allocate a second number for a numbered commit.
      _numberHead(2307);
      _git.run(['update-ref', '-d', 'refs/notes/buildnumbers']);
      expect(await _probe([], source: head), '1.9.13+2307');
    });

    test('is not a number some earlier commit had', () async {
      _numberHead(2307);
      _commit('moved on');
      await expectLater(
        _probe([], source: head),
        _refusal(['HEAD has no build number', 'buildnumber generate']),
      );
    });

    test('is refused when the remote cannot be reached', () async {
      _git.run(['remote', 'set-url', 'origin', '${_origin.path}-missing']);
      await expectLater(
        _probe([], source: head),
        _refusal(['failed', '--build']),
      );
    });

    test('is not looked up when --build is given', () async {
      _numberHead(2307);
      expect(await _probe(['--build', '2300'], source: head), '1.9.13+2300');
    });
  });

  group('which verb asks which source', () {
    test('internal asks HEAD, because it builds HEAD', () {
      expect(InternalCommand().buildSource, CandidateBuildSource.head);
    });

    test('status asks the records, as every later verb does', () {
      expect(
        StatusCommand().buildSource,
        CandidateBuildSource.recordedAtInternal,
      );
    });
  });
}
