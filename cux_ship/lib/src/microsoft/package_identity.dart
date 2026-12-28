// SPDX-License-Identifier: Apache-2.0
//
// Who a Windows package says it is, read out of the package.
//
// An `.msix` is a zip with an `AppxManifest.xml` at its root; an `.msixbundle`
// is a zip of `.msix` files with a manifest of its own. Both carry an
// `Identity`, and the Store matches it exactly.
//
// **Read with `package:archive` rather than by spawning `unzip`**, which is how
// the Android and iOS readers next door do it. Those formats are built where
// `unzip` is part of the system. This one is built on Windows, where it is not
// — and a reader that cannot run refuses, so spawning would have turned a
// working `manifest write --format msix` into a failure on exactly the machine
// that builds the format.
import 'dart:convert';

import 'package:archive/archive_io.dart';
import 'package:xml/xml.dart';

import '../release.dart' show ReleaseException;
import 'package_version.dart';

/// Where an `.msix` keeps its identity.
const msixManifestEntry = 'AppxManifest.xml';

/// Where an `.msixbundle` keeps its own.
const msixBundleManifestEntry = 'AppxMetadata/AppxBundleManifest.xml';

/// What a package's `Identity` element says.
class PackageIdentity {
  const PackageIdentity({
    required this.name,
    required this.publisher,
    required this.version,
    required this.applicationVersion,
    required this.architectures,
  });

  /// The package name, e.g. `12345Publisher.App`. Case-sensitive.
  final String name;

  /// The publisher, e.g. `CN=…`. The Store compares it with the account's.
  final String publisher;

  /// The version of the file itself, which is what the Store compares.
  final PackageVersion version;

  /// The version of the application inside, which is what the build set.
  ///
  /// The same as [version] for an `.msix`. A bundle's own version is set
  /// separately, and `makeappx bundle` stamps the date and time when nobody
  /// gives it one, so it says nothing about the build.
  final PackageVersion applicationVersion;

  /// The processors this runs on. One for an `.msix`, and one per application
  /// package for a bundle.
  final Set<String> architectures;
}

/// Reads the `Package` document of an `.msix`.
///
/// Throws a [FormatException] whose message continues "could not read … :".
PackageIdentity readPackageManifest(String xml) {
  final root = _root(xml, 'Package');
  final identity = _identity(root);
  final version = PackageVersion.parse(_attribute(identity, 'Version'));
  return PackageIdentity(
    name: _attribute(identity, 'Name'),
    publisher: _attribute(identity, 'Publisher'),
    version: version,
    applicationVersion: version,
    // Optional, and absent means it carries no code for any one processor.
    architectures: {
      identity.getAttribute('ProcessorArchitecture')?.toLowerCase() ??
          'neutral',
    },
  );
}

/// Reads the `Bundle` document of an `.msixbundle`.
///
/// **The application packages inside have to agree with each other**, because
/// one of another version is a stale build for whoever has that processor. The
/// bundle's own version may differ: see [PackageIdentity.applicationVersion].
/// Resource packages — languages, image scales — hold no code and are not
/// looked at.
PackageIdentity readBundleManifest(String xml) {
  final root = _root(xml, 'Bundle');
  final identity = _identity(root);

  final applications = [
    for (final packages in _children(root, 'Packages')) ...[
      for (final package in _children(packages, 'Package')) ...[
        // `resource` is the schema's default, so an absent type is not an app.
        if (package.getAttribute('Type') == 'application') ...[package],
      ],
    ],
  ];
  if (applications.isEmpty) {
    throw const FormatException('it lists no application package');
  }
  final versions = {
    for (final application in applications) ...{
      PackageVersion.parse(_attribute(application, 'Version')),
    },
  };
  if (versions.length != 1) {
    throw FormatException(
      'the application packages in it are of different versions '
      '(${versions.join(', ')})',
    );
  }
  return PackageIdentity(
    name: _attribute(identity, 'Name'),
    publisher: _attribute(identity, 'Publisher'),
    version: PackageVersion.parse(_attribute(identity, 'Version')),
    applicationVersion: versions.single,
    architectures: {
      for (final application in applications) ...{
        application.getAttribute('Architecture')?.toLowerCase() ?? 'neutral',
      },
    },
  );
}

/// The identity of the `.msix` or `.msixbundle` at [path].
///
/// [format] is what the build manifest calls it, and decides which of the two
/// documents has to be there — so a bundle named as a package is refused rather
/// than half-read.
PackageIdentity readPackageIdentity(String path, String format) {
  final entry = packageManifestEntry(format);
  final file = path.split(RegExp(r'[/\\]')).last;
  final String document;
  final input = InputFileStream(path);
  try {
    final bytes = ZipDecoder().decodeStream(input).findFile(entry)?.readBytes();
    if (bytes == null) {
      throw ReleaseException(
        'cannot cross-check $file: there is no $entry in it, so it is not the '
        '$format it is named as, or it is truncated',
      );
    }
    document = utf8.decode(bytes);
  } on FormatException catch (e) {
    throw ReleaseException(
      'cannot cross-check $file: $entry could not be read out of it '
      '(${e.message})',
    );
  } on RangeError catch (e) {
    // The 64-bit sizes `makeappx` writes are taken as they stand, so a damaged
    // one asks for a range that does not exist.
    throw ReleaseException(
      'cannot cross-check $file: it declares sizes that run past its own '
      'bytes ($e), so it is damaged',
    );
  } finally {
    input.closeSync();
  }
  try {
    return format == 'msixbundle'
        ? readBundleManifest(document)
        : readPackageManifest(document);
  } on FormatException catch (e) {
    throw ReleaseException('could not read $entry out of $file: ${e.message}');
  }
}

/// The document that carries the identity of a [format].
String packageManifestEntry(String format) =>
    format == 'msixbundle' ? msixBundleManifestEntry : msixManifestEntry;

XmlElement _root(String xml, String expected) {
  final root = XmlDocument.parse(xml).rootElement;
  if (root.name.local != expected) {
    throw FormatException(
      'its root element is <${root.name.local}> rather than <$expected>',
    );
  }
  return root;
}

XmlElement _identity(XmlElement root) {
  final found = _children(root, 'Identity').toList();
  if (found.length != 1) {
    throw FormatException(
      'it has ${found.length} Identity elements rather than one',
    );
  }
  return found.single;
}

/// Direct children by local name: the schema's namespace may be bound to a
/// prefix, and `findElements` compares the prefix too.
Iterable<XmlElement> _children(XmlElement parent, String name) =>
    parent.childElements.where((element) => element.name.local == name);

String _attribute(XmlElement element, String name) {
  final value = element.getAttribute(name);
  if (value == null || value.isEmpty) {
    throw FormatException('its ${element.name.local} has no $name');
  }
  return value;
}
