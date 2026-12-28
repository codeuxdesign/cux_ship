// SPDX-License-Identifier: Apache-2.0
//
//   cux_ship microsoft package-version --version-name 2.0.1 --build-number 2196
//   2.0.2196.0
//
// The Microsoft Store. So far only the part that needs no account; the uploads
// and reads are designed in docs/design/microsoft-store.md and not built.
import 'dart:io';

import 'package:args/args.dart';

import '../release.dart' show ReleaseException;
import 'package_version.dart';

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
