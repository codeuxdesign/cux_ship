// SPDX-License-Identifier: Apache-2.0
//
// What the Microsoft Store holds, as objects: who can install which build, and
// what is on its way to them.
import 'package_version.dart';
import 'store_client.dart';

/// Where a submission stands, in words of our own.
enum SubmissionState {
  draft('a draft nobody committed'),
  committing('being committed'),
  processing('being processed'),
  certification('in certification'),
  waiting('certified, waiting to be published by hand'),
  publishing('being published'),
  published('published'),
  failed('failed'),
  canceled('canceled'),
  unknown('in a state this tool does not know');

  const SubmissionState(this.says);

  final String says;

  /// Reads Microsoft's word for it.
  static SubmissionState of(String? raw) => switch (raw) {
    'PendingCommit' => draft,
    'CommitStarted' => committing,
    'PreProcessing' => processing,
    'Certification' => certification,
    'PendingPublication' => waiting,
    'Release' || 'Publishing' => publishing,
    'Published' => published,
    'CommitFailed' ||
    'PreProcessingFailed' ||
    'CertificationFailed' ||
    'ReleaseFailed' ||
    'PublishFailed' => failed,
    'Canceled' => canceled,
    _ => unknown,
  };

  /// Whether Microsoft has taken the package and not turned it down.
  ///
  /// `committing` is not yet: a commit can still end in `CommitFailed`.
  bool get isAccepted => switch (this) {
    processing || certification || waiting || publishing || published => true,
    draft || committing || failed || canceled || unknown => false,
  };
}

/// One package in a submission.
class StorePackage {
  const StorePackage({
    required this.version,
    required this.architecture,
    this.fileName,
  });

  factory StorePackage.fromJson(Map<String, dynamic> json) => StorePackage(
    version: _text(json['version']),
    architecture: _text(json['architecture']),
    fileName: _text(json['fileName']),
  );

  /// As Microsoft reports it. Null for a package it has not read yet.
  final String? version;
  final String? architecture;
  final String? fileName;

  /// Whether this is for one of the same devices as a package for
  /// [architectures], so that the newer of the two takes its place.
  ///
  /// [bundle] says the other is an `.msixbundle`. Microsoft does not document
  /// what it calls the architecture of a bundle, so one always replaces
  /// another. A package Microsoft names no architecture for matches too.
  bool sharesDevicesWith(Set<String> architectures, {required bool bundle}) {
    final mine = architecture?.toLowerCase().split(RegExp('[^a-z0-9]+'));
    if (mine == null || architectures.contains('neutral')) {
      return true;
    }
    if (bundle && (fileName?.toLowerCase().endsWith('bundle') ?? false)) {
      return true;
    }
    return mine.any(architectures.contains);
  }

  @override
  String toString() =>
      [version ?? 'not read yet', ?architecture?.toLowerCase()].join(' ');
}

/// One submission, public or of a flight.
class StoreSubmission {
  const StoreSubmission({
    required this.id,
    required this.rawState,
    required this.packages,
    required this.isEmpty,
    required this.rolloutPercentage,
    required this.problems,
    required this.reports,
  });

  factory StoreSubmission.fromJson(Map<String, dynamic> json) {
    List<Map<String, dynamic>> list(Object? value) =>
        value is List ? value.whereType<Map<String, dynamic>>().toList() : [];
    final details = json['statusDetails'];
    final options = json['packageDeliveryOptions'];
    final rollout = options is Map ? options['packageRollout'] : null;
    final percentage = rollout is Map && rollout['isPackageRollout'] == true
        ? rollout['packageRolloutPercentage']
        : null;
    return StoreSubmission(
      id: '${json['id']}',
      rawState: _text(json['status']),
      packages: [
        for (final package in list(
          json['flightPackages'] ?? json['applicationPackages'],
        )) ...[
          // On its way out: it is listed until the submission is published.
          if (package['fileStatus'] != 'PendingDelete') ...[
            StorePackage.fromJson(package),
          ],
        ],
      ],
      isEmpty: list(
        json['flightPackages'] ?? json['applicationPackages'],
      ).isEmpty,
      rolloutPercentage: percentage is num ? percentage : null,
      // A set, because Microsoft repeats itself.
      problems: {
        for (final kind in ['errors', 'warnings']) ...[
          for (final problem in list(
            details is Map ? details[kind] : null,
          )) ...[
            '${kind == 'errors' ? 'error' : 'warning'} '
                '${problem['code']}: ${_said(problem['details'])}',
          ],
        ],
      }.toList(),
      reports: [
        for (final report in list(
          details is Map ? details['certificationReports'] : null,
        )) ...[?_text(report['reportUrl'])],
      ],
    );
  }

  /// A message without the dash Microsoft ends it with when it has nothing to
  /// add: `Validation error: NoValidPackages - `.
  static String _said(Object? details) =>
      '$details'.replaceFirst(RegExp(r'\s+-\s*$'), '');

  final String id;

  /// Microsoft's own word, printed beside ours.
  final String? rawState;
  final List<StorePackage> packages;

  /// Whether it lists no package at all, not even one marked for deletion.
  final bool isEmpty;

  /// Set while the packages go to a part of the audience only.
  final num? rolloutPercentage;
  final List<String> problems;
  final List<String> reports;

  SubmissionState get state => SubmissionState.of(rawState);

  /// The highest version in it, or null when no package has one yet.
  ///
  /// Highest because that is what a device is given, and because a draft starts
  /// as a copy: packages for a processor nobody builds for any more stay in it.
  PackageVersion? get newest => newestWhere((_) => true);

  /// The highest version among the packages [test] picks.
  PackageVersion? newestWhere(bool Function(StorePackage) test) {
    PackageVersion? newest;
    for (final package in packages.where(test)) {
      final text = package.version;
      if (text == null) {
        continue;
      }
      final PackageVersion version;
      try {
        version = PackageVersion.parse(text);
      } on FormatException catch (e) {
        throw MicrosoftStoreException('submission $id: ${e.message}');
      }
      if (newest == null || version.compareTo(newest) > 0) {
        newest = version;
      }
    }
    return newest;
  }
}

/// Who a submission is for: everyone, or the testers of one flight.
class StoreAudience {
  const StoreAudience({
    required this.flightId,
    required this.flightName,
    required this.published,
    required this.pending,
  });

  /// Null for the public, like [flightName].
  final String? flightId;
  final String? flightName;

  /// What they can install now.
  final StoreSubmission? published;

  /// What is on its way, in any state, failed ones included.
  final StoreSubmission? pending;

  String get name => flightName == null ? 'public' : 'flight $flightName';

  /// The version this audience has, or null for none.
  ///
  /// [submitted] also counts one that Microsoft has accepted but not published.
  PackageVersion? newest({required bool submitted}) {
    final live = published?.newest;
    final next = submitted && (pending?.state.isAccepted ?? false)
        ? pending!.newest
        : null;
    if (live == null || next == null) {
      return live ?? next;
    }
    return next.compareTo(live) > 0 ? next : live;
  }

  /// What `microsoft status` prints.
  List<String> get lines => [
    name,
    ..._describe('live', published, 'nothing yet'),
    ..._describe('pending', pending, 'nothing'),
  ];

  static List<String> _describe(
    String label,
    StoreSubmission? submission,
    String none,
  ) {
    final head = '  ${label.padRight(9)}';
    if (submission == null) {
      return ['$head$none'];
    }
    final packages = submission.packages.isEmpty
        ? 'no packages'
        : submission.packages.join(', ');
    final percentage = submission.rolloutPercentage;
    final rollout = percentage == null ? '' : ', rolled out to $percentage%';
    return [
      '$head$packages — ${submission.state.says} '
          '(${submission.rawState ?? 'no status'})$rollout',
      for (final problem in submission.problems) ...['           $problem'],
      for (final report in submission.reports) ...[
        '           certification report: $report',
      ],
    ];
  }
}

/// Everything the Store holds for one app.
class StoreStatus {
  const StoreStatus({required this.name, required this.audiences});

  /// The app's name in the Store.
  final String? name;

  /// The public first, then each flight in Microsoft's order.
  final List<StoreAudience> audiences;
}

/// Reads the public submissions and those of every flight.
Future<StoreStatus> readStoreStatus(
  MicrosoftStoreClient client,
  String appId,
) async {
  final app = await client.app(appId);
  return StoreStatus(
    name: _text(app['primaryName']),
    audiences: [
      await _public(client, appId, app),
      for (final flight in await client.flights(appId)) ...[
        await _flight(client, appId, flight),
      ],
    ],
  );
}

/// Reads one audience: the flight called [flight], or the public when null.
Future<StoreAudience> readStoreAudience(
  MicrosoftStoreClient client,
  String appId, {
  required String? flight,
}) async {
  final app = await client.app(appId);
  if (flight == null) {
    return _public(client, appId, app);
  }
  final flights = await client.flights(appId);
  final found = flights
      .where((f) => f['friendlyName'] == flight || f['flightId'] == flight)
      .toList();
  if (found.isEmpty) {
    throw MicrosoftStoreException(
      flights.isEmpty
          ? 'there is no flight called "$flight": this app has none'
          : 'there is no flight called "$flight". There is: '
                '${flights.map((f) => f['friendlyName']).join(', ')}',
    );
  }
  if (found.length > 1) {
    throw MicrosoftStoreException(
      '${found.length} flights are called "$flight". Name one by its id: '
      '${found.map((f) => f['flightId']).join(', ')}',
    );
  }
  return _flight(client, appId, found.single);
}

Future<StoreAudience> _public(
  MicrosoftStoreClient client,
  String appId,
  Map<String, dynamic> app,
) async => StoreAudience(
  flightId: null,
  flightName: null,
  published: await _submission(
    client,
    appId,
    app['lastPublishedApplicationSubmission'],
  ),
  pending: await _submission(
    client,
    appId,
    app['pendingApplicationSubmission'],
  ),
);

Future<StoreAudience> _flight(
  MicrosoftStoreClient client,
  String appId,
  Map<String, dynamic> flight,
) async {
  final id = _text(flight['flightId']);
  if (id == null) {
    throw MicrosoftStoreException(
      'the Microsoft Store named a flight without '
      'an id',
    );
  }
  return StoreAudience(
    flightId: id,
    flightName: _text(flight['friendlyName']) ?? id,
    published: await _submission(
      client,
      appId,
      flight['lastPublishedFlightSubmission'],
      flightId: id,
    ),
    pending: await _submission(
      client,
      appId,
      flight['pendingFlightSubmission'],
      flightId: id,
    ),
  );
}

String? _text(Object? value) =>
    value is String && value.isNotEmpty ? value : null;

/// The submission a `{id, resourceLocation}` names, or null when there is none.
Future<StoreSubmission?> _submission(
  MicrosoftStoreClient client,
  String appId,
  Object? reference, {
  String? flightId,
}) async {
  if (reference == null) {
    return null;
  }
  // There is a submission, so not being able to name it is a failure. Passing
  // it off as none would tell a script that the build is not there.
  final id = reference is Map ? _text(reference['id']) : null;
  if (id == null) {
    throw MicrosoftStoreException(
      'the Microsoft Store named a submission without an id',
    );
  }
  return StoreSubmission.fromJson(
    await client.submission(appId, id, flightId: flightId),
  );
}
