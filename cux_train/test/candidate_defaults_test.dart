// What a verb runs for when `--build` and `--release` are left out.
//
// **Through a probe rather than through each verb**, because the defaults are
// `CandidateCommand`'s and every verb asks them the same way: the table, then
// the release, then the build for that release. Which source a verb asks is
// one getter, and the last group pins the two that matter — `internal`'s and
// everybody else's — so the wiring is not something only the verbs' own suites
// know.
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

/// Two destinations that record at internal, and two that never do.
const _table = '''
destinations:
  play:
    internal: {kind: run, command: "upload play"}
  appstore:ios:
    internal: {kind: manual, console: "https://appstoreconnect.apple.com"}
  snap:
    read: "snap-build"
    internal: {kind: wait}
  flathub: {}
''';

/// Prints `version+build`, asked the way every verb asks.
class _Probe extends CandidateCommand {
  _Probe(
    this.source, {
    required super.output,
    required super.root,
    required super.environment,
  });

  final CandidateBuildSource source;

  @override
  CandidateBuildSource get buildSource => source;

  @override
  String get name => 'probe';

  @override
  String get description => 'Prints the candidate.';

  @override
  Future<void> run() async {
    final table = readTable();
    final version = candidateRelease();
    final build = candidateBuild(version: version, table: table);
    output.write('$version+$build');
  }
}

/// Runs the probe with [environment] and nothing else set, so a variable the
/// machine running the tests happens to have cannot answer for one of them.
Future<String> _probe(
  List<String> args, {
  CandidateBuildSource source = CandidateBuildSource.recordedAtInternal,
  Map<String, String> environment = const {},
  String? root,
}) async {
  final output = StringBuffer();
  final runner = CommandRunner<void>('cux_train', 'under test')
    ..addCommand(
      _Probe(
        source,
        output: output,
        root: root ?? _root.path,
        environment: environment,
      ),
    );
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

/// Records [build] at internal for both destinations that record there.
void _finishInternal(int build, {String version = '1.9.13'}) {
  _tag('promoted/play/internal/v$version+$build');
  _tag('promoted/appstore/ios/internal/v$version+$build');
}

/// Gives HEAD [number] the way git-buildnumber does, and publishes it.
void _numberHead(Object number, {String remote = 'origin'}) {
  _git.run([
    'notes',
    '--ref=refs/notes/buildnumbers',
    'add',
    '-f',
    '-m',
    '$number',
    'HEAD',
  ]);
  _git.run(['push', '-q', '-f', remote, 'refs/notes/buildnumbers']);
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
    Git(_origin.path).run(['init', '-q', '--bare', '-b', 'main']);
    _git = Git(_root.path);
    _git.run(['init', '-q', '-b', 'main']);
    _git.run(['config', 'user.email', 'test@example.com']);
    _git.run(['config', 'user.name', 'Test']);
    _git.run(['remote', 'add', 'origin', _origin.path]);
    _write(defaultTableFile, _table);
    _write('pubspec.yaml', 'name: app\nversion: 1.9.13+167\n');
    _commit('a release');
  });

  tearDown(() {
    _root.deleteSync(recursive: true);
    _origin.deleteSync(recursive: true);
  });

  group('the release, without --release', () {
    test('is the pubspec version, without its +build', () async {
      expect(await _probe(['--build', '2300']), '1.9.13+2300');
    });

    test('is read from the app-dir .cux-ship.yaml declares', () async {
      // The root's pubspec says one thing and the app's another: the app's is
      // the one `cux_ship` uploads under, so it is the one that names the
      // release.
      _write('.cux-ship.yaml', 'app-dir: app\n');
      _write('app/pubspec.yaml', 'name: app\nversion: 2.0.0+3\n');
      expect(await _probe(['--build', '2400']), '2.0.0+2400');
    });

    test('is read from CUX_SHIP_APP_DIR ahead of the file', () async {
      _write('.cux-ship.yaml', 'app-dir: app\n');
      _write('app/pubspec.yaml', 'name: app\nversion: 2.0.0+3\n');
      _write('other/pubspec.yaml', 'name: other\nversion: 3.0.0+1\n');
      expect(
        await _probe(
          ['--build', '2400'],
          environment: {'CUX_SHIP_APP_DIR': 'other'},
        ),
        '3.0.0+2400',
      );
    });

    test('treats an empty CUX_SHIP_APP_DIR as unset', () async {
      _write('.cux-ship.yaml', 'app-dir: app\n');
      _write('app/pubspec.yaml', 'name: app\nversion: 2.0.0+3\n');
      expect(
        await _probe(
          ['--build', '2400'],
          environment: {'CUX_SHIP_APP_DIR': ''},
        ),
        '2.0.0+2400',
      );
    });

    test('is found from the top level when run in a subdirectory', () async {
      _write('.cux-ship.yaml', 'app-dir: app\n');
      _write('app/pubspec.yaml', 'name: app\nversion: 2.0.0+3\n');
      _write('tool/$defaultTableFile', _table);
      expect(
        await _probe(['--build', '2400'], root: '${_root.path}/tool'),
        '2.0.0+2400',
      );
    });

    test('is read from the root when .cux-ship.yaml is empty', () async {
      _write('.cux-ship.yaml', '# app-dir: app\n');
      expect(await _probe(['--build', '2300']), '1.9.13+2300');
    });

    test('is refused when there is no pubspec, naming the path', () async {
      _write('.cux-ship.yaml', 'app-dir: app\n');
      _write('app/README.md', 'no pubspec beside this\n');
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

  // The root's own pubspec has an answer in every one of these, which is what
  // makes falling back to it the failure they are about.
  group('an app-dir cux_ship would refuse', () {
    test('one that does not exist', () async {
      _write('.cux-ship.yaml', 'app-dir: ap\n');
      await expectLater(
        _probe(['--build', '2300']),
        _refusal(['app-dir in .cux-ship.yaml', '`ap`', 'no such directory']),
      );
    });

    test('one outside the repository, naming the variable', () async {
      File(
        '${_origin.path}/pubspec.yaml',
      ).writeAsStringSync('name: other\nversion: 9.9.9\n');
      await expectLater(
        _probe(
          ['--build', '2300'],
          environment: {'CUX_SHIP_APP_DIR': _origin.path},
        ),
        _refusal(['CUX_SHIP_APP_DIR', 'outside the repository']),
      );
    });

    test('one that is not a string', () async {
      _write('.cux-ship.yaml', 'app-dir: 123\n');
      await expectLater(
        _probe(['--build', '2300']),
        _refusal(['app-dir is a string']),
      );
    });

    test('a file that is not a mapping', () async {
      _write('.cux-ship.yaml', '- app-dir\n');
      await expectLater(
        _probe(['--build', '2300']),
        _refusal(['has to be a mapping']),
      );
    });

    test('a file that is not YAML', () async {
      _write('.cux-ship.yaml', 'app-dir: [\n');
      await expectLater(
        _probe(['--build', '2300']),
        _refusal(['.cux-ship.yaml could not be read', '--release']),
      );
    });
  });

  group('the build, from the records at internal', () {
    test('is the newest build of the release that finished there', () async {
      _finishInternal(2300);
      _finishInternal(2310);
      expect(await _probe([]), '1.9.13+2310');
    });

    test('is not one only some destinations recorded', () async {
      // `internal --store play` from a branch that has moved on. The other
      // destination never had 2310, so it is not the release's candidate.
      _finishInternal(2300);
      _tag('promoted/play/internal/v1.9.13+2310');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is refused when none finished, naming what is missing', () async {
      _tag('promoted/play/internal/v1.9.13+2310');
      await expectLater(
        _probe([]),
        _refusal(['2310, has no record from appstore:ios', '--build']),
      );
    });

    test('is never one a destination refused', () async {
      _finishInternal(2300);
      _tag('refused/play/internal/v1.9.13+2310');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is never one refused after it was handed over', () async {
      // Handed over Monday, turned down Thursday. The ledger reads that as
      // refused, and so does the default.
      _finishInternal(2300);
      _finishInternal(2310);
      _tag('refused/play/internal/v1.9.13+2310');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is refused when the only one was, naming who refused it', () async {
      _finishInternal(2310);
      _tag('refused/appstore/ios/internal/v1.9.13+2310');
      await expectLater(
        _probe([]),
        _refusal(['2310, was refused by appstore:ios', 'a new build']),
      );
    });

    test('is never another release\'s', () async {
      _finishInternal(2300);
      _finishInternal(2320, version: '1.9.14');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is never one recorded at another stage', () async {
      // A build promoted to beta was at internal first, so this only differs
      // from the internal record when the internal record is missing — which
      // is the case where guessing from beta would be guessing.
      _finishInternal(2300);
      _tag('promoted/play/beta/v1.9.13+2310');
      _tag('promoted/appstore/ios/beta/v1.9.13+2310');
      expect(await _probe([]), '1.9.13+2300');
    });

    test('is refused when nothing is recorded, naming --build', () async {
      await expectLater(
        _probe([]),
        _refusal([
          'promoted/<destination>/internal/v1.9.13+N',
          'fetch the tags',
          '--build',
        ]),
      );
    });

    test('is refused when no destination in the table records one', () async {
      // Without this an empty requirement is one every build meets, and the
      // record of a destination since dropped from the table would answer.
      _write(defaultTableFile, '''
destinations:
  snap:
    read: "snap-build"
    internal: {kind: wait}
''');
      _tag('promoted/play/internal/v1.9.13+2310');
      await expectLater(
        _probe([]),
        _refusal(['no destination in the table', '--build']),
      );
    });

    test('does not need the version bump to be committed', () async {
      // Only HEAD's number is about HEAD. A record names its own release.
      _write('pubspec.yaml', 'name: app\nversion: 1.9.14+168\n');
      _finishInternal(2320, version: '1.9.14');
      expect(await _probe([]), '1.9.14+2320');
    });

    test('is not looked up when --build is given', () async {
      _finishInternal(2310);
      expect(await _probe(['--build', '2300']), '1.9.13+2300');
    });
  });

  group('the build, from HEAD\'s git-buildnumber', () {
    const head = CandidateBuildSource.head;

    /// A second remote, whose number for HEAD is [number].
    Directory addRemote(String name, int number) {
      final remote = Directory.systemTemp.createTempSync('cux_train_$name');
      addTearDown(() => remote.deleteSync(recursive: true));
      Git(remote.path).run(['init', '-q', '--bare']);
      _git.run(['remote', 'add', name, remote.path]);
      _numberHead(number, remote: name);
      return remote;
    }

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

    test('is fetched from the remote the environment names', () async {
      addRemote('push', 2400);
      addRemote('mirror', 2500);
      _numberHead(2307);

      expect(
        await _probe([], source: head, environment: {'GIT_REMOTE': 'push'}),
        '1.9.13+2400',
      );
      expect(
        await _probe(
          [],
          source: head,
          environment: {'GIT_REMOTE': 'push', 'GIT_FETCH_REMOTE': 'mirror'},
        ),
        '1.9.13+2500',
      );
      expect(
        await _probe(
          [],
          source: head,
          environment: {'GIT_REMOTE': '', 'GIT_FETCH_REMOTE': ''},
        ),
        '1.9.13+2307',
      );
    });

    test('is found in a shallow clone, which stays shallow', () async {
      // The number refs carry every built commit's ancestry as parents, so a
      // fetch that forgot the depth would pull all of it into a CI checkout.
      _git.run(['push', '-q', 'origin', 'main']);
      _numberHead(2307);
      // Commits the clone does not have, or there is nothing extra to pull.
      _git.run(['checkout', '-q', '-b', 'chain']);
      _commit('one');
      _commit('two');
      _git.run(['push', '-q', 'origin', 'HEAD:refs/buildnumbers/commits']);
      final parent = Directory.systemTemp.createTempSync('cux_train_shallow');
      addTearDown(() => parent.deleteSync(recursive: true));
      final clone = '${parent.path}/clone';
      _git.run(['clone', '-q', '--depth=1', 'file://${_origin.path}', clone]);

      expect(await _probe([], source: head, root: clone), '1.9.13+2307');
      expect(
        Git(clone).run(['rev-list', '--count', 'refs/buildnumbers/commits']),
        '1',
      );
    });

    test('is not a number some earlier commit had', () async {
      _numberHead(2307);
      _commit('moved on');
      await expectLater(
        _probe([], source: head),
        _refusal(['HEAD has no build number', 'buildnumber generate']),
      );
    });

    test('is refused when the note is not a number', () async {
      _numberHead('0x10');
      await expectLater(
        _probe([], source: head),
        _refusal(['`0x10`', 'not a number', '--build']),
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

    test('is refused for a version bumped and not committed', () async {
      // HEAD's number belongs to 1.9.13, whatever the working tree says next.
      _numberHead(2307);
      _write('pubspec.yaml', 'name: app\nversion: 1.9.14+168\n');
      await expectLater(
        _probe([], source: head),
        _refusal(['1.9.14 here and 1.9.13 in HEAD', '--release']),
      );
    });

    test('is not compared with HEAD\'s version when one is named', () async {
      _numberHead(2307);
      _write('pubspec.yaml', 'name: app\nversion: 1.9.14+168\n');
      expect(
        await _probe(['--release', '1.9.13'], source: head),
        '1.9.13+2307',
      );
      expect(await _probe(['--build', '2310'], source: head), '1.9.14+2310');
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
