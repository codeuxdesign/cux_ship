// SPDX-License-Identifier: Apache-2.0
//
//   cux_ship microsoft package-version --version-name 2.0.1 --build-number 2196
//   2.0.2196.0
//   cux_ship microsoft status
//   cux_ship microsoft build-number --submitted
//
// The Microsoft Store. Reads only so far; the uploads are designed in
// docs/design/microsoft-store.md and not built.
import 'dart:io';

import 'package:args/args.dart';

import '../release.dart' show ReleaseException;
import 'package_version.dart';
import 'reads.dart';
import 'store_client.dart';

/// The arguments `microsoft package-version` accepts.
ArgParser buildPackageVersionParser() => ArgParser()
  ..addOption(
    'version-name',
    help:
        'The marketing version, e.g. 2.0.1. Defaults to the one in '
        'pubspec.yaml.',
  )
  ..addOption(
    'build-number',
    help:
        'The allocated build number, which becomes the third number. Required: '
        'it is what tells two builds of one version apart.',
  );

/// Prints the package version of one build, and nothing else, so that a build
/// script can hand it straight to the packager.
///
/// [projectVersionName] is the one in `pubspec.yaml`, or null away from a
/// project, where `--version-name` has to say it.
void runPackageVersion(ArgResults args, {required String? projectVersionName}) {
  final versionName = args.option('version-name') ?? projectVersionName;
  if (versionName == null || versionName.isEmpty) {
    throw ReleaseException(
      'needs --version-name, and there is no pubspec.yaml version to use',
    );
  }
  final buildNumber = args.option('build-number');
  if (buildNumber == null || buildNumber.isEmpty) {
    throw ReleaseException('needs --build-number');
  }
  try {
    stdout.writeln(
      PackageVersion.forBuild(
        versionName: versionName,
        buildNumber: buildNumber,
      ),
    );
  } on FormatException catch (e) {
    throw ReleaseException(e.message);
  }
}

/// The commands that ask the Store something.
enum MicrosoftRead {
  status('status'),
  buildNumber('build-number');

  const MicrosoftRead(this.name);

  /// The subcommand as typed.
  final String name;
}

/// The arguments [cmd] accepts.
ArgParser buildMicrosoftReadParser(MicrosoftRead cmd) {
  final parser = ArgParser()
    ..addOption(
      'app-id',
      help:
          'The Store ID of the app, e.g. 9NBLGGH4R315. Defaults to '
          'microsoft.app-id in .cux-ship.yaml.',
    );
  if (cmd == MicrosoftRead.buildNumber) {
    parser
      ..addOption(
        'flight',
        help:
            'The package flight to read, by name or id. Defaults to '
            'microsoft.flight in .cux-ship.yaml.',
      )
      ..addFlag(
        'public',
        negatable: false,
        help: 'Read what everyone gets, rather than a flight.',
      )
      ..addFlag(
        'submitted',
        negatable: false,
        help:
            'Also count a build Microsoft has accepted and not published yet. '
            'Certification can take days, and without this the answer is what '
            'can be installed now.',
      );
  }
  return parser;
}

/// Runs one read, and returns the exit code.
///
/// [appId] and [flight] are the configured defaults. [client] is asked for only
/// once the arguments are known to be good, since making one needs the
/// credential.
Future<int> runMicrosoftRead(
  MicrosoftRead cmd,
  ArgResults args, {
  required String? appId,
  required String? flight,
  required MicrosoftStoreClient Function() client,
  required StringSink out,
  required StringSink err,
}) async {
  int fail(String message) {
    err.writeln('cux_ship microsoft ${cmd.name}: $message');
    return 1;
  }

  final app = args.option('app-id') ?? appId;
  if (app == null || app.isEmpty) {
    return fail(
      'which app? Pass --app-id, or set microsoft.app-id in .cux-ship.yaml',
    );
  }
  try {
    switch (cmd) {
      case MicrosoftRead.status:
        final status = await readStoreStatus(client(), app);
        out.writeln('==> ${status.name ?? 'unnamed app'} ($app)');
        for (final audience in status.audiences) {
          audience.lines.forEach(out.writeln);
        }
      case MicrosoftRead.buildNumber:
        final everyone = args.flag('public');
        final named = args.option('flight');
        if (everyone && named != null) {
          return fail('--public and --flight name two different audiences');
        }
        final group = named ?? flight;
        if (!everyone && (group == null || group.isEmpty)) {
          return fail(
            'which audience? Pass --flight or --public, or set '
            'microsoft.flight in .cux-ship.yaml',
          );
        }
        final audience = await readStoreAudience(
          client(),
          app,
          flight: everyone ? null : group,
        );
        final submitted = args.flag('submitted');
        final version = audience.newest(submitted: submitted);
        // Nothing on stdout, and exit 0, is how a read says "no build". A build
        // number is at least 1, so a 0 is a version made without one. The older
        // `2.0.1.0` cannot be told from build 1, and is printed as that.
        if (version == null) {
          err.writeln(
            '==> ${audience.name} holds no build'
            '${submitted ? '' : ' that is published'}',
          );
        } else if (version.build == 0) {
          err.writeln(
            '==> ${audience.name} holds $version, which carries no build '
            'number',
          );
        } else {
          err.writeln('==> ${audience.name} holds $version');
          out.writeln(version.build);
        }
    }
    return 0;
  } on MicrosoftStoreException catch (e) {
    return fail(e.message);
  }
}
