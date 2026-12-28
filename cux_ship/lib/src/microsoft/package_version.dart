// SPDX-License-Identifier: Apache-2.0
//
// The version a Windows package carries, and how a build's number gets into it.
//
// A package version is four numbers and the Store keeps the fourth for itself,
// so there is nowhere to append a build number: `major.minor.patch.0` is the
// same for every build of one version, and a tester who has the first is never
// offered the second. So the build number takes the third place —
// `major.minor.<build>.0`, 2.0.1 build 2196 as `2.0.2196.0`.
//
// **What that buys is that it can be read back.** The patch cannot, and that is
// the price. Argued against the alternatives in docs/design/microsoft-store.md
// §3.
import 'package:pub_semver/pub_semver.dart';

/// The most any of the four numbers may be.
const _largest = 65535;

/// The `Version` of a package's `Identity`: four numbers, each up to 65535.
class PackageVersion implements Comparable<PackageVersion> {
  const PackageVersion(this.major, this.minor, this.build, this.revision);

  /// The version of build [buildNumber] of [versionName].
  ///
  /// Throws a [FormatException] whose message is a sentence, when the pair has
  /// no package version the Store would take.
  factory PackageVersion.forBuild({
    required String versionName,
    required String buildNumber,
  }) {
    final Version version;
    try {
      version = Version.parse(versionName);
    } on FormatException {
      throw FormatException(
        'the version name "$versionName" is not of the form 1.2.3',
      );
    }
    if (version.major == 0) {
      throw FormatException(
        'the version name is "$versionName", and the Microsoft Store refuses '
        'a package whose first number is 0',
      );
    }
    if (version.major > _largest || version.minor > _largest) {
      throw FormatException(
        'the version name "$versionName" has a number above $_largest, which '
        'is the most a package version can carry',
      );
    }
    // Digits only, because `int.tryParse` also takes `0x894` and `+2196`.
    final build = RegExp(r'^\d+$').hasMatch(buildNumber)
        ? int.tryParse(buildNumber)
        : null;
    if (build == null || build < 1 || build > _largest) {
      throw FormatException(
        'the build number is "$buildNumber", and it becomes the third number '
        'of a package version, which has to be from 1 to $_largest',
      );
    }
    return PackageVersion(version.major, version.minor, build, 0);
  }

  /// Reads `2.0.2196.0`, or throws a [FormatException].
  factory PackageVersion.parse(String text) {
    final match = RegExp(r'^(\d+)\.(\d+)\.(\d+)\.(\d+)$').firstMatch(text);
    final numbers = [
      if (match != null) ...[
        for (var i = 1; i <= 4; i++) ...[int.tryParse(match.group(i)!)],
      ],
    ];
    if (numbers.isEmpty || numbers.any((n) => n == null || n > _largest)) {
      throw FormatException(
        'its version is "$text", and a package version is four numbers from 0 '
        'to $_largest',
      );
    }
    return PackageVersion(numbers[0]!, numbers[1]!, numbers[2]!, numbers[3]!);
  }

  final int major;
  final int minor;

  /// The third number — the build number, in a version [PackageVersion.forBuild]
  /// made. In one that a packager derived from `pubspec.yaml` it is the patch.
  final int build;

  /// The fourth number, which the Store reserves: 0 in anything submitted.
  final int revision;

  /// This without the fourth number. The Store reserves that one and may change
  /// it, so two versions that differ in it alone are the same build.
  PackageVersion get asSubmitted => PackageVersion(major, minor, build, 0);

  /// Which of two a device is given: the higher one.
  @override
  int compareTo(PackageVersion other) {
    final pairs = [
      (major, other.major),
      (minor, other.minor),
      (build, other.build),
      (revision, other.revision),
    ];
    for (final (mine, theirs) in pairs) {
      if (mine != theirs) {
        return mine.compareTo(theirs);
      }
    }
    return 0;
  }

  @override
  bool operator ==(Object other) =>
      other is PackageVersion &&
      other.major == major &&
      other.minor == minor &&
      other.build == build &&
      other.revision == revision;

  @override
  int get hashCode => Object.hash(major, minor, build, revision);

  @override
  String toString() => '$major.$minor.$build.$revision';
}
