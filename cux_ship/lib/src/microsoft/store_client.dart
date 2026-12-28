// SPDX-License-Identifier: Apache-2.0
//
// The Microsoft Store submission API, and nothing above it.
//
// Reads only so far. Written from Microsoft's documentation and the source of
// its own CLI; docs/design/microsoft-store.md lists what no document answers.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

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

/// The reads, as the seam a test of what is above them replaces.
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
    final flight = flightId == null
        ? ''
        : '/flights/${Uri.encodeComponent(flightId)}';
    final document = await _get(
      'applications/${Uri.encodeComponent(appId)}$flight'
      '/submissions/${Uri.encodeComponent(submissionId)}',
    );
    // Write access to the package storage, in every answer. No reader needs it,
    // so nothing that prints ever holds it.
    document.remove('fileUploadUrl');
    return document;
  }

  Future<Map<String, dynamic>> _get(String path) async {
    final uri = Uri.parse('$_my/$path');
    Future<http.Response> ask() async {
      final token = _token ??= await _signIn();
      return _send(
        () => _http.get(uri, headers: {'Authorization': 'Bearer $token'}),
        uri.host,
      );
    }

    var response = await ask();
    if (response.statusCode == 401) {
      // A token lasts an hour. Once, because a second refusal is about the
      // credential and asking again would never end.
      _token = null;
      response = await ask();
    }
    if (response.statusCode != 200) {
      throw MicrosoftStoreException(
        _refusal(response),
        status: response.statusCode,
      );
    }
    return _object(response, 'the Microsoft Store');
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
  /// **Only for requests that change nothing.** Repeating a create or a commit
  /// after a lost answer can do it twice.
  Future<http.Response> _send(
    Future<http.Response> Function() request,
    String host,
  ) async {
    for (var attempt = 1; ; attempt++) {
      final last = attempt == _attempts;
      try {
        final response = await request().timeout(_timeout);
        final passing =
            response.statusCode == 429 || response.statusCode >= 500;
        if (!passing || last) {
          return response;
        }
      } on TimeoutException {
        if (last) {
          throw MicrosoftStoreException(
            '$host did not answer within ${_timeout.inSeconds} seconds',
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
            '  Its API does not work for an app that uses mandatory updates.',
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
