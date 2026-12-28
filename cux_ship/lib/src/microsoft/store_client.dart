// SPDX-License-Identifier: Apache-2.0
//
// The Microsoft Store submission API, and nothing above it.
//
// Written from Microsoft's documentation and the source of its own CLI;
// docs/design/microsoft-store.md lists what no document answers.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// Where the submission API answers. Also the `resource` a token is asked for,
/// which is why it is one constant.
const _apiHost = 'https://manage.devcenter.microsoft.com';

/// Where a token comes from.
const _loginHost = 'https://login.microsoftonline.com';

/// The Store refused, or could not be asked.
class MicrosoftStoreException implements Exception {
  MicrosoftStoreException(String message, {this.status})
    : message = redactSignedUrls(message);

  /// What went wrong, as a sentence that is printed as it stands.
  final String message;

  /// The HTTP status, when there was a response.
  final int? status;

  /// Whether the Store said no, as opposed to failing or not answering — after
  /// which it may still have done what it was asked.
  bool get isRefusal {
    final status = this.status;
    return status != null && status < 500;
  }

  @override
  String toString() => message;
}

/// [text] without the signature of any signed address in it.
///
/// An upload address carries its own permission to write in `sig=`, so one
/// quoted in an error is a credential in a build log.
String redactSignedUrls(String text) => text.replaceAllMapped(
  RegExp('([?&]sig=)[^&\\s"\'<>]+', caseSensitive: false),
  (match) => '${match[1]}REDACTED',
);

/// What an application in Partner Center signs in with.
class MicrosoftStoreCredentials {
  const MicrosoftStoreCredentials({
    required this.tenantId,
    required this.clientId,
    required this.clientSecret,
  });

  static const tenantIdVar = 'MICROSOFT_STORE_TENANT_ID';
  static const clientIdVar = 'MICROSOFT_STORE_CLIENT_ID';

  /// A path and never the secret, for the reason `playServiceAccountVar` is.
  static const clientSecretPathVar = 'MICROSOFT_STORE_CLIENT_SECRET_PATH';

  /// Reads the three variables, or throws saying which are missing.
  factory MicrosoftStoreCredentials.fromEnvironment(
    Map<String, String> environment,
  ) {
    String read(String name) => (environment[name] ?? '').trim();

    final missing = [
      for (final name in [tenantIdVar, clientIdVar, clientSecretPathVar]) ...[
        if (read(name).isEmpty) ...[name],
      ],
    ];
    if (missing.isNotEmpty) {
      throw MicrosoftStoreException(
        '${missing.join(', ')} ${missing.length == 1 ? 'is' : 'are'} not set.\n'
        '  Run this through `cux_ship secrets exec --only microsoft.store_api '
        '--`, which sets them.',
      );
    }
    final path = read(clientSecretPathVar);
    final file = File(path);
    if (!file.existsSync()) {
      throw MicrosoftStoreException(
        '$clientSecretPathVar points at $path, which does not exist',
      );
    }
    final String secret;
    try {
      secret = file.readAsStringSync().trim();
    } on FileSystemException catch (e) {
      throw MicrosoftStoreException(
        'the client secret at $path cannot be read: ${e.message}',
      );
    }
    if (secret.isEmpty) {
      throw MicrosoftStoreException('the client secret at $path is empty');
    }
    return MicrosoftStoreCredentials(
      tenantId: read(tenantIdVar),
      clientId: read(clientIdVar),
      clientSecret: secret,
    );
  }

  final String tenantId;
  final String clientId;
  final String clientSecret;
}

/// Where the packages of one draft are sent.
///
/// **Itself a credential**: whoever has the address may write there. So it is
/// held here rather than as a string, and says nothing when it is printed.
class UploadAddress {
  const UploadAddress(this._url);

  final String _url;

  /// The address of one operation on it, or null when it is not an address.
  Uri? _operation(String query) {
    // A literal `+` is a space to the storage, and breaks the signature.
    // Microsoft's own CLI does the same.
    final url = _url.replaceAll('+', '%2B');
    final uri = Uri.tryParse('$url${url.contains('?') ? '&' : '?'}$query');
    return uri == null || uri.host.isEmpty ? null : uri;
  }

  @override
  String toString() => 'an upload address';
}

/// A submission that can be filled in, with the address its packages go to.
class StoreDraft {
  const StoreDraft({
    required this.id,
    required this.document,
    required this.address,
  });

  final String id;

  /// The submission as Microsoft holds it: a new one is a copy of the last
  /// published one. Never carries `fileUploadUrl`.
  final Map<String, dynamic> document;

  /// Null when the answer had none, and then nothing can be uploaded to it. That
  /// is so for a draft made in Partner Center, which the API may not even delete.
  final UploadAddress? address;
}

/// What the Store is asked, and told.
///
/// Where a `flightId` is taken, null means the public submission.
abstract interface class MicrosoftStoreClient {
  /// The app, with its published and pending submissions named.
  Future<Map<String, dynamic>> app(String appId);

  /// Every package flight of the app. Empty when it has none.
  Future<List<Map<String, dynamic>>> flights(String appId);

  /// One submission: a public one, or one of [flightId].
  ///
  /// Never carries `fileUploadUrl`.
  Future<Map<String, dynamic>> submission(
    String appId,
    String submissionId, {
    String? flightId,
  });

  /// The state of one submission and what is wrong with it, without the rest.
  Future<Map<String, dynamic>> submissionStatus(
    String appId,
    String submissionId, {
    String? flightId,
  });

  /// One submission with its upload address, for filling it in.
  Future<StoreDraft> draft(
    String appId,
    String submissionId, {
    String? flightId,
  });

  /// Makes a draft. Not repeated when the answer is lost: the caller has to
  /// look first whether it was made.
  Future<StoreDraft> createSubmission(String appId, {String? flightId});

  /// Replaces what the draft says with [document].
  Future<void> updateSubmission(
    String appId,
    String submissionId,
    Map<String, dynamic> document, {
    String? flightId,
  });

  /// Sends the archive with the packages. [onProgress] is told the bytes sent
  /// so far.
  Future<void> uploadArchive(
    UploadAddress address,
    File archive, {
    void Function(int sent, int total)? onProgress,
  });

  /// Hands the draft over. Not repeated either, for the same reason.
  Future<void> commitSubmission(
    String appId,
    String submissionId, {
    String? flightId,
  });

  /// Deletes a submission. One that is already gone is not an error.
  Future<void> deleteSubmission(
    String appId,
    String submissionId, {
    String? flightId,
  });
}

/// [MicrosoftStoreClient] over HTTP.
class SubmissionApiClient implements MicrosoftStoreClient {
  SubmissionApiClient(
    this._credentials, {
    http.Client? httpClient,
    String apiHost = _apiHost,
    String loginHost = _loginHost,
    this._retryDelay = const Duration(seconds: 2),
    this._timeout = const Duration(seconds: 60),
    this._blockSize = 4 * 1024 * 1024,
  }) : _http = httpClient ?? http.Client(),
       _my = '$apiHost/v1.0/my',
       _login = loginHost;

  static const _attempts = 3;

  final MicrosoftStoreCredentials _credentials;
  final http.Client _http;
  final String _my;
  final String _login;
  final Duration _retryDelay;
  final Duration _timeout;

  /// 4 MiB is the most a block may be under the storage version the documented
  /// upload addresses carry. The parameter is for a test with a small package.
  final int _blockSize;

  String? _token;

  /// Lets go of the connections, which would otherwise keep a command running
  /// after it has printed its answer.
  void close() => _http.close();

  @override
  Future<Map<String, dynamic>> app(String appId) =>
      _get('applications/${Uri.encodeComponent(appId)}');

  @override
  Future<List<Map<String, dynamic>>> flights(String appId) async {
    final found = <Map<String, dynamic>>[];
    final asked = <String>{};
    String? next = 'applications/${Uri.encodeComponent(appId)}/listflights';
    while (next != null) {
      if (!asked.add(next)) {
        throw MicrosoftStoreException(
          'the Microsoft Store names the same page of flights twice, so the '
          'list has no end',
        );
      }
      final Map<String, dynamic> page;
      try {
        page = await _get(next);
      } on MicrosoftStoreException catch (e) {
        // Documented as "No package flights were found", not as an error. An
        // app that does not exist has already failed in [app]. Only the first
        // page can say it: a later one going missing leaves a list with a hole.
        if (e.status == 404 && asked.length == 1) {
          return found;
        }
        rethrow;
      }
      final flights = page['value'];
      final link = page['@nextLink'];
      if (flights is! List ||
          !flights.every((f) => f is Map<String, dynamic>) ||
          link is! String?) {
        throw MicrosoftStoreException(
          'the Microsoft Store answered with a list of flights this tool '
          'cannot read',
        );
      }
      found.addAll(flights.cast<Map<String, dynamic>>());
      // Relative to `…/v1.0/my/`, and [_get] only ever appends it there, so the
      // token goes to no other host whatever this says.
      next = link;
    }
    return found;
  }

  @override
  Future<Map<String, dynamic>> submission(
    String appId,
    String submissionId, {
    String? flightId,
  }) async {
    final document = await _get(_submissions(appId, flightId, submissionId));
    // Write access to the package storage, in every answer. No reader needs it,
    // so nothing that prints ever holds it.
    document.remove('fileUploadUrl');
    return document;
  }

  @override
  Future<Map<String, dynamic>> submissionStatus(
    String appId,
    String submissionId, {
    String? flightId,
  }) => _get('${_submissions(appId, flightId, submissionId)}/status');

  @override
  Future<StoreDraft> draft(
    String appId,
    String submissionId, {
    String? flightId,
  }) async => _draft(await _get(_submissions(appId, flightId, submissionId)));

  @override
  Future<StoreDraft> createSubmission(String appId, {String? flightId}) async =>
      _draft(
        _object(
          await _ask('POST', _submissions(appId, flightId), repeatable: false),
          'the Microsoft Store',
        ),
      );

  static StoreDraft _draft(Map<String, dynamic> document) {
    final url = document.remove('fileUploadUrl');
    final id = document['id'];
    if (id is! String || id.isEmpty) {
      throw MicrosoftStoreException(
        'the Microsoft Store made a draft without saying its id',
      );
    }
    return StoreDraft(
      id: id,
      document: document,
      address: url is String && url.isNotEmpty ? UploadAddress(url) : null,
    );
  }

  @override
  Future<void> updateSubmission(
    String appId,
    String submissionId,
    Map<String, dynamic> document, {
    String? flightId,
  }) => _ask(
    'PUT',
    _submissions(appId, flightId, submissionId),
    document: document,
  );

  @override
  Future<void> commitSubmission(
    String appId,
    String submissionId, {
    String? flightId,
  }) => _ask(
    'POST',
    '${_submissions(appId, flightId, submissionId)}/commit',
    repeatable: false,
  );

  @override
  Future<void> deleteSubmission(
    String appId,
    String submissionId, {
    String? flightId,
  }) async {
    try {
      await _ask('DELETE', _submissions(appId, flightId, submissionId));
    } on MicrosoftStoreException catch (e) {
      // Also what a repeated request gets, when the first one's answer was lost.
      if (e.status != 404) {
        rethrow;
      }
    }
  }

  @override
  Future<void> uploadArchive(
    UploadAddress address,
    File archive, {
    void Function(int sent, int total)? onProgress,
  }) async {
    final total = archive.lengthSync();
    final blocks = <String>[];
    final file = await archive.open();
    try {
      for (var sent = 0; sent < total;) {
        final block = await file.read(_blockSize);
        // Ids of one length, which the storage requires.
        final id = base64.encode(
          ascii.encode('${blocks.length}'.padLeft(6, '0')),
        );
        await _store(
          address,
          'comp=block&blockid=${Uri.encodeQueryComponent(id)}',
          block,
        );
        blocks.add(id);
        sent += block.length;
        onProgress?.call(sent, total);
      }
    } finally {
      await file.close();
    }
    // Until this, the blocks are nowhere: only the list makes them a file.
    await _store(
      address,
      'comp=blocklist',
      utf8.encode(
        '<?xml version="1.0" encoding="utf-8"?><BlockList>'
        '${blocks.map((id) => '<Latest>$id</Latest>').join()}</BlockList>',
      ),
      headers: {'x-ms-blob-content-type': 'application/zip'},
    );
  }

  /// One write to the package storage. Without the token: the address is all
  /// it takes, and it is another service. Writing a block twice is writing it
  /// once, so it may be repeated.
  Future<void> _store(
    UploadAddress address,
    String operation,
    Uint8List body, {
    Map<String, String> headers = const {},
  }) async {
    final uri = address._operation(operation);
    if (uri == null) {
      throw MicrosoftStoreException(
        'the Microsoft Store named an upload address that is not one',
      );
    }
    final response = await _send(
      () => _http.put(uri, headers: headers, body: body),
      uri.host,
      // A block is 4 MiB, on whatever connection there is.
      timeout: _timeout * 5,
    );
    if (response.statusCode != 201) {
      // The code and nothing else: the rest of the answer can quote what the
      // signature was made from.
      final code = RegExp(
        r'<Code>(\w+)</Code>',
      ).firstMatch(utf8.decode(response.bodyBytes, allowMalformed: true));
      throw MicrosoftStoreException(
        'the package storage answered ${response.statusCode}'
        '${code == null ? '' : ' (${code.group(1)})'}',
        status: response.statusCode,
      );
    }
  }

  static String _submissions(String appId, String? flightId, [String? id]) => [
    'applications',
    Uri.encodeComponent(appId),
    if (flightId != null) ...['flights', Uri.encodeComponent(flightId)],
    'submissions',
    if (id != null) ...[Uri.encodeComponent(id)],
  ].join('/');

  Future<Map<String, dynamic>> _get(String path) async =>
      _object(await _ask('GET', path), 'the Microsoft Store');

  /// One request to the API, signed in. Throws unless it succeeded.
  Future<http.Response> _ask(
    String method,
    String path, {
    Map<String, dynamic>? document,
    bool repeatable = true,
  }) async {
    final uri = Uri.parse('$_my/$path');
    Future<http.Response> ask() async {
      final token = _token ??= await _signIn();
      return _send(
        () async {
          final request = http.Request(method, uri)
            ..headers['Authorization'] = 'Bearer $token';
          if (document != null) {
            request
              ..headers['Content-Type'] = 'application/json; charset=utf-8'
              ..bodyBytes = utf8.encode(jsonEncode(document));
          }
          return http.Response.fromStream(await _http.send(request));
        },
        uri.host,
        repeatable: repeatable,
      );
    }

    var response = await ask();
    if (response.statusCode == 401) {
      // A token lasts an hour. Once, because a second refusal is about the
      // credential and asking again would never end.
      _token = null;
      response = await ask();
    }
    if (response.statusCode < 200 || response.statusCode > 299) {
      throw MicrosoftStoreException(
        _refusal(response),
        status: response.statusCode,
      );
    }
    return response;
  }

  Future<String> _signIn() async {
    final uri = Uri.parse(
      '$_login/${Uri.encodeComponent(_credentials.tenantId)}/oauth2/token',
    );
    final response = await _send(
      () => _http.post(
        uri,
        body: {
          'grant_type': 'client_credentials',
          'client_id': _credentials.clientId,
          'client_secret': _credentials.clientSecret,
          'resource': _apiHost,
        },
      ),
      uri.host,
    );
    if (response.statusCode != 200) {
      // The first line only. The rest is a trace id and a time.
      final why = _field(response, 'error_description')?.split('\n').first;
      throw MicrosoftStoreException(
        'Microsoft did not accept the credential '
        '(${response.statusCode})${why == null ? '' : ': ${why.trim()}'}',
        status: response.statusCode,
      );
    }
    final token = _object(response, 'the sign-in')['access_token'];
    if (token is! String || token.isEmpty) {
      throw MicrosoftStoreException('the sign-in answered without a token');
    }
    // `http` quotes a header it cannot send in its error, token and all.
    if (!RegExp(r'^[\x21-\x7e]+$').hasMatch(token)) {
      throw MicrosoftStoreException(
        'the sign-in answered with a token that cannot be sent',
      );
    }
    return token;
  }

  /// Sends one request, again when the failure may pass: no answer, 429, 5xx.
  ///
  /// **Not [repeatable] for a create or a commit.** After a lost answer or a
  /// 5xx it may have happened, and asking again can do it twice. A 429 is sent
  /// before anything is done, so that one is repeated all the same.
  Future<http.Response> _send(
    Future<http.Response> Function() request,
    String host, {
    bool repeatable = true,
    Duration? timeout,
  }) async {
    final limit = timeout ?? _timeout;
    for (var attempt = 1; ; attempt++) {
      final last = attempt == _attempts || !repeatable;
      try {
        final response = await request().timeout(limit);
        final again = switch (response.statusCode) {
          429 => attempt < _attempts,
          >= 500 => !last,
          _ => false,
        };
        if (!again) {
          return response;
        }
      } on TimeoutException {
        if (last) {
          throw MicrosoftStoreException(
            '$host did not answer within ${limit.inSeconds} seconds',
          );
        }
      } on Exception catch (e) {
        if (last) {
          throw MicrosoftStoreException('could not reach $host: $e');
        }
      }
      await Future<void>.delayed(_retryDelay * attempt);
    }
  }

  static String _refusal(http.Response response) {
    final said = _field(response, 'message');
    final detail = said == null ? '' : ': $said';
    return switch (response.statusCode) {
      401 || 403 =>
        'the Microsoft Store refused access (${response.statusCode})$detail\n'
            '  The application needs a role in Partner Center, under User '
            'management. Developer is enough to read; Microsoft documents '
            'Manager.',
      404 =>
        'the Microsoft Store does not know this (404)$detail\n'
            '  Check microsoft.app-id, and that it is in the account the '
            'credential belongs to.',
      409 =>
        'the Microsoft Store refused (409)$detail\n'
            '  It does that while a gradual rollout is neither finalized nor '
            'halted, for a submission edited in Partner Center after the API '
            'made it, and for an app that uses mandatory updates.',
      _ => 'the Microsoft Store answered ${response.statusCode}$detail',
    };
  }

  /// A string [name] in the body, or null when the body is not that shape. Used
  /// on failures, where anything may arrive.
  static String? _field(http.Response response, String name) {
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      final value = body is Map ? body[name] : null;
      return value is String && value.isNotEmpty ? value : null;
    } on FormatException {
      return null;
    }
  }

  static Map<String, dynamic> _object(http.Response response, String who) {
    try {
      final body = jsonDecode(utf8.decode(response.bodyBytes));
      if (body is Map<String, dynamic>) {
        return body;
      }
    } on FormatException {
      // Reported below, the same as JSON of another shape.
    }
    throw MicrosoftStoreException('$who did not answer with a JSON object');
  }
}
