// SPDX-License-Identifier: GPL-3.0-or-later
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

/// Persisted OAuth 2.0 session for desktop platforms (Windows / Linux), where
/// `google_sign_in` has no native plugin implementation.
class DesktopOAuthSession {
  const DesktopOAuthSession({
    required this.email,
    required this.accessToken,
    required this.expiresAt,
    this.refreshToken,
  });

  final String email;
  final String accessToken;
  final String? refreshToken;
  final DateTime expiresAt;

  /// True when the access token has expired or is within 2 minutes of expiry.
  bool get isExpired =>
      DateTime.now().toUtc().isAfter(expiresAt.toUtc().subtract(const Duration(minutes: 2)));

  Map<String, Object?> toJson() => {
        'email': email,
        'accessToken': accessToken,
        'refreshToken': refreshToken,
        'expiresAt': expiresAt.toUtc().toIso8601String(),
      };

  static DesktopOAuthSession? tryFromJson(String? raw) {
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final email = decoded['email'];
      final accessToken = decoded['accessToken'];
      final expiresAtRaw = decoded['expiresAt'];
      final refreshToken = decoded['refreshToken'];
      if (email is! String ||
          email.isEmpty ||
          accessToken is! String ||
          accessToken.isEmpty ||
          expiresAtRaw is! String) {
        return null;
      }
      final expiresAt = DateTime.tryParse(expiresAtRaw);
      if (expiresAt == null) return null;
      return DesktopOAuthSession(
        email: email,
        accessToken: accessToken,
        refreshToken: refreshToken is String && refreshToken.isNotEmpty ? refreshToken : null,
        expiresAt: expiresAt.toUtc(),
      );
    } catch (_) {
      return null;
    }
  }
}

/// Failure during desktop OAuth token exchange or refresh.
class DesktopOAuthException implements Exception {
  const DesktopOAuthException(this.message, {this.isConfigError = false});

  final String message;
  final bool isConfigError;

  @override
  String toString() => message;
}

typedef DesktopUrlLauncher = Future<bool> Function(Uri uri);

/// RFC 8252 loopback OAuth 2.0 + PKCE helper for Google Drive on Windows/Linux.
class DesktopOAuthClient {
  DesktopOAuthClient({
    http.Client? httpClient,
    DesktopUrlLauncher? urlLauncher,
    this.timeout = const Duration(minutes: 3),
    Uri? authEndpoint,
    Uri? tokenEndpoint,
    Uri? userInfoEndpoint,
  })  : _injectedHttpClient = httpClient,
        _urlLauncher = urlLauncher ?? _defaultLaunchUrl,
        _authEndpoint = authEndpoint ?? Uri.parse('https://accounts.google.com/o/oauth2/v2/auth'),
        _tokenEndpoint = tokenEndpoint ?? Uri.parse('https://oauth2.googleapis.com/token'),
        _userInfoEndpoint =
            userInfoEndpoint ?? Uri.parse('https://www.googleapis.com/oauth2/v2/userinfo');

  final http.Client? _injectedHttpClient;
  final DesktopUrlLauncher _urlLauncher;
  final Duration timeout;
  final Uri _authEndpoint;
  final Uri _tokenEndpoint;
  final Uri _userInfoEndpoint;

  static Future<bool> _defaultLaunchUrl(Uri uri) =>
      launchUrl(uri, mode: LaunchMode.externalApplication);

  static String _randomUrlSafe(int byteCount) {
    final rng = Random.secure();
    final bytes = List<int>.generate(byteCount, (_) => rng.nextInt(256));
    return base64UrlEncode(bytes).replaceAll('=', '');
  }

  static Future<({String verifier, String challenge})> generatePkcePair() async {
    final verifier = _randomUrlSafe(32);
    final hash = await Sha256().hash(ascii.encode(verifier));
    final challenge = base64UrlEncode(hash.bytes).replaceAll('=', '');
    return (verifier: verifier, challenge: challenge);
  }

  /// Launches the user's browser for Google OAuth consent and returns a
  /// [DesktopOAuthSession], or `null` if the user canceled or timed out.
  Future<DesktopOAuthSession?> authorize({
    required String clientId,
    required String clientSecret,
    required List<String> scopes,
  }) async {
    final trimmedId = clientId.trim();
    final trimmedSecret = clientSecret.trim();
    if (trimmedId.isEmpty || trimmedSecret.isEmpty) {
      throw const DesktopOAuthException(
        'Missing Google Desktop OAuth Client ID or Client Secret.',
        isConfigError: true,
      );
    }

    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    try {
      final redirectUri = 'http://127.0.0.1:${server.port}/callback';
      final pkce = await generatePkcePair();
      final state = _randomUrlSafe(24);
      final requestedScopes = <String>{...scopes, 'email'}.join(' ');

      final authUri = _authEndpoint.replace(queryParameters: {
        'client_id': trimmedId,
        'redirect_uri': redirectUri,
        'response_type': 'code',
        'scope': requestedScopes,
        'access_type': 'offline',
        'prompt': 'consent',
        'code_challenge': pkce.challenge,
        'code_challenge_method': 'S256',
        'state': state,
      });

      final launched = await _urlLauncher(authUri);
      if (!launched) {
        throw const DesktopOAuthException('Could not open the system browser for Google sign-in.');
      }

      final callbackParams = await _waitForCallback(server, expectedState: state);
      if (callbackParams == null) return null;

      final code = callbackParams['code'];
      if (code == null || code.isEmpty) return null;

      return await _exchangeCode(
        code: code,
        codeVerifier: pkce.verifier,
        redirectUri: redirectUri,
        clientId: trimmedId,
        clientSecret: trimmedSecret,
      );
    } finally {
      await server.close(force: true);
    }
  }

  Future<Map<String, String>?> _waitForCallback(
    HttpServer server, {
    required String expectedState,
  }) async {
    final completer = Completer<Map<String, String>?>();
    late final StreamSubscription<HttpRequest> sub;
    sub = server.listen(
      (request) async {
        if (request.uri.path != '/callback') {
          request.response
            ..statusCode = HttpStatus.notFound
            ..write('Not found');
          await request.response.close();
          return;
        }
        final params = request.uri.queryParameters;
        final error = params['error'];
        final state = params['state'];
        final ok = error == null && state == expectedState && (params['code']?.isNotEmpty ?? false);

        request.response
          ..statusCode = ok ? HttpStatus.ok : HttpStatus.badRequest
          ..headers.contentType = ContentType.html
          ..write(_callbackHtml(success: ok, error: error));
        await request.response.close();

        if (!completer.isCompleted) {
          if (error != null) {
            completer.complete(null);
          } else if (state != expectedState) {
            completer.completeError(
              const DesktopOAuthException('OAuth state mismatch. Please try signing in again.'),
            );
          } else {
            completer.complete(params);
          }
        }
      },
      onError: (Object e) {
        if (!completer.isCompleted) completer.completeError(e);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(null);
      },
    );

    try {
      return await completer.future.timeout(timeout, onTimeout: () => null);
    } finally {
      await sub.cancel();
    }
  }

  Future<DesktopOAuthSession> _exchangeCode({
    required String code,
    required String codeVerifier,
    required String redirectUri,
    required String clientId,
    required String clientSecret,
  }) async {
    final client = _injectedHttpClient ?? http.Client();
    try {
      final res = await client.post(
        _tokenEndpoint,
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'code': code,
          'client_id': clientId,
          'client_secret': clientSecret,
          'redirect_uri': redirectUri,
          'grant_type': 'authorization_code',
          'code_verifier': codeVerifier,
        },
      ).timeout(const Duration(seconds: 30));

      final body = _decodeJsonMap(res.body);
      if (res.statusCode != 200) {
        final err = body['error']?.toString() ?? 'http_${res.statusCode}';
        final desc = body['error_description']?.toString() ?? res.body;
        throw DesktopOAuthException(
          '$err: $desc',
          isConfigError: err == 'invalid_client' || err == 'unauthorized_client',
        );
      }

      final accessToken = body['access_token']?.toString() ?? '';
      if (accessToken.isEmpty) {
        throw const DesktopOAuthException('Google did not return an access token.');
      }
      final refreshToken = body['refresh_token']?.toString();
      final expiresIn = (body['expires_in'] as num?)?.toInt() ?? 3600;
      final expiresAt = DateTime.now().toUtc().add(Duration(seconds: expiresIn));
      final email = await _fetchUserEmail(client, accessToken);

      return DesktopOAuthSession(
        email: email,
        accessToken: accessToken,
        refreshToken: (refreshToken != null && refreshToken.isNotEmpty) ? refreshToken : null,
        expiresAt: expiresAt,
      );
    } finally {
      if (_injectedHttpClient == null) client.close();
    }
  }

  /// Refreshes an expired [session] using its stored `refreshToken`.
  Future<DesktopOAuthSession?> refresh({
    required DesktopOAuthSession session,
    required String clientId,
    required String clientSecret,
  }) async {
    final refreshToken = session.refreshToken;
    if (refreshToken == null || refreshToken.isEmpty) return null;
    final trimmedId = clientId.trim();
    final trimmedSecret = clientSecret.trim();
    if (trimmedId.isEmpty || trimmedSecret.isEmpty) return null;

    final client = _injectedHttpClient ?? http.Client();
    try {
      final res = await client.post(
        _tokenEndpoint,
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: {
          'client_id': trimmedId,
          'client_secret': trimmedSecret,
          'refresh_token': refreshToken,
          'grant_type': 'refresh_token',
        },
      ).timeout(const Duration(seconds: 30));

      if (res.statusCode != 200) return null;
      final body = _decodeJsonMap(res.body);
      final accessToken = body['access_token']?.toString() ?? '';
      if (accessToken.isEmpty) return null;
      final newRefresh = body['refresh_token']?.toString();
      final expiresIn = (body['expires_in'] as num?)?.toInt() ?? 3600;
      return DesktopOAuthSession(
        email: session.email,
        accessToken: accessToken,
        refreshToken: (newRefresh != null && newRefresh.isNotEmpty) ? newRefresh : refreshToken,
        expiresAt: DateTime.now().toUtc().add(Duration(seconds: expiresIn)),
      );
    } finally {
      if (_injectedHttpClient == null) client.close();
    }
  }

  Future<String> _fetchUserEmail(http.Client client, String accessToken) async {
    try {
      final res = await client.get(
        _userInfoEndpoint,
        headers: {'Authorization': 'Bearer $accessToken'},
      ).timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) {
        final body = _decodeJsonMap(res.body);
        final email = body['email']?.toString();
        if (email != null && email.isNotEmpty) return email;
      }
    } catch (_) {}
    return 'Google Drive';
  }

  static Map<String, dynamic> _decodeJsonMap(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : const {};
    } catch (_) {
      return const {};
    }
  }

  static String _callbackHtml({required bool success, String? error}) {
    final title = success ? 'Connected to Inklus-kataza' : 'Sign-in not completed';
    final detail = success
        ? 'You can close this browser tab and return to Inklus-kataza.'
        : 'Google returned: ${error ?? 'invalid_request'}. You can close this tab and try again.';
    return '<!doctype html><html><head><meta charset="utf-8"><title>$title</title>'
        '<style>body{font-family:system-ui,sans-serif;max-width:460px;margin:64px auto;'
        'padding:0 24px;color:#1f2937}h2{margin-bottom:8px}</style></head>'
        '<body><h2>$title</h2><p>$detail</p></body></html>';
  }
}
