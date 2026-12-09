import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inklus/services/desktop_oauth.dart';
import 'package:inklus/services/drive_sync_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // Allow real localhost loopback requests to the test HttpServer.
  HttpOverrides.global = null;

  group('DesktopOAuthClient', () {
    test('completes loopback PKCE flow and fetches user email', () async {
      String? exchangedCode;
      String? exchangedVerifier;
      String? exchangedClientId;
      String? exchangedSecret;

      final mockHttp = MockClient((request) async {
        if (request.url.path == '/token') {
          final body = request.bodyFields;
          exchangedCode = body['code'];
          exchangedVerifier = body['code_verifier'];
          exchangedClientId = body['client_id'];
          exchangedSecret = body['client_secret'];
          return http.Response(
            jsonEncode({
              'access_token': 'ya29.test-access',
              'refresh_token': '1//test-refresh',
              'expires_in': 3600,
              'token_type': 'Bearer',
            }),
            200,
          );
        }
        if (request.url.path == '/userinfo') {
          expect(request.headers['Authorization'], 'Bearer ya29.test-access');
          return http.Response(
            jsonEncode({'email': 'kataza@example.com'}),
            200,
          );
        }
        return http.Response('not found', 404);
      });

      final client = DesktopOAuthClient(
        httpClient: mockHttp,
        tokenEndpoint: Uri.parse('https://oauth.test/token'),
        userInfoEndpoint: Uri.parse('https://oauth.test/userinfo'),
        urlLauncher: (authUri) async {
          expect(authUri.queryParameters['code_challenge_method'], 'S256');
          expect(authUri.queryParameters['code_challenge'], isNotEmpty);
          expect(authUri.queryParameters['access_type'], 'offline');
          final redirect = Uri.parse(authUri.queryParameters['redirect_uri']!);
          final state = authUri.queryParameters['state']!;
          // Simulate the browser hitting the local loopback server.
          unawaited(
            HttpClient().getUrl(redirect.replace(queryParameters: {
              'code': 'auth-code-123',
              'state': state,
            })).then((req) => req.close()),
          );
          return true;
        },
      );

      final session = await client.authorize(
        clientId: 'desktop-id.apps.googleusercontent.com',
        clientSecret: 'GOCSPX-secret',
        scopes: const ['https://www.googleapis.com/auth/drive.file'],
      );

      expect(session, isNotNull);
      expect(session!.email, 'kataza@example.com');
      expect(session.accessToken, 'ya29.test-access');
      expect(session.refreshToken, '1//test-refresh');
      expect(session.isExpired, isFalse);
      expect(exchangedCode, 'auth-code-123');
      expect(exchangedVerifier, isNotEmpty);
      expect(exchangedClientId, 'desktop-id.apps.googleusercontent.com');
      expect(exchangedSecret, 'GOCSPX-secret');
    });

    test('returns null when user cancels consent', () async {
      final client = DesktopOAuthClient(
        urlLauncher: (authUri) async {
          final redirect = Uri.parse(authUri.queryParameters['redirect_uri']!);
          unawaited(
            HttpClient()
                .getUrl(redirect.replace(queryParameters: {'error': 'access_denied'}))
                .then((req) => req.close()),
          );
          return true;
        },
      );

      final session = await client.authorize(
        clientId: 'desktop-id',
        clientSecret: 'secret',
        scopes: const ['https://www.googleapis.com/auth/drive.file'],
      );
      expect(session, isNull);
    });

    test('throws on OAuth state mismatch', () async {
      final client = DesktopOAuthClient(
        urlLauncher: (authUri) async {
          final redirect = Uri.parse(authUri.queryParameters['redirect_uri']!);
          unawaited(
            HttpClient()
                .getUrl(redirect.replace(queryParameters: {
                  'code': 'code-xyz',
                  'state': 'wrong-state',
                }))
                .then((req) => req.close()),
          );
          return true;
        },
      );

      await expectLater(
        () => client.authorize(
          clientId: 'desktop-id',
          clientSecret: 'secret',
          scopes: const ['https://www.googleapis.com/auth/drive.file'],
        ),
        throwsA(isA<DesktopOAuthException>()),
      );
    });

    test('refresh preserves refreshToken and email', () async {
      final mockHttp = MockClient((request) async {
        expect(request.bodyFields['grant_type'], 'refresh_token');
        expect(request.bodyFields['refresh_token'], '1//keep-me');
        return http.Response(
          jsonEncode({
            'access_token': 'ya29.refreshed',
            'expires_in': 3600,
          }),
          200,
        );
      });

      final client = DesktopOAuthClient(
        httpClient: mockHttp,
        tokenEndpoint: Uri.parse('https://oauth.test/token'),
      );

      final expired = DesktopOAuthSession(
        email: 'kataza@example.com',
        accessToken: 'ya29.old',
        refreshToken: '1//keep-me',
        expiresAt: DateTime.now().toUtc().subtract(const Duration(hours: 1)),
      );
      expect(expired.isExpired, isTrue);

      final refreshed = await client.refresh(
        session: expired,
        clientId: 'desktop-id',
        clientSecret: 'secret',
      );
      expect(refreshed, isNotNull);
      expect(refreshed!.accessToken, 'ya29.refreshed');
      expect(refreshed.refreshToken, '1//keep-me');
      expect(refreshed.email, 'kataza@example.com');
      expect(refreshed.isExpired, isFalse);
    });
  });

  group('DriveSyncService desktop OAuth integration', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({});
    });

    test('signs in, persists session, restores silently, and signs out', () async {
      final mockHttp = MockClient((request) async {
        if (request.url.path == '/token') {
          return http.Response(
            jsonEncode({
              'access_token': 'ya29.desktop-token',
              'refresh_token': '1//desktop-refresh',
              'expires_in': 3600,
            }),
            200,
          );
        }
        return http.Response(jsonEncode({'email': 'win@example.com'}), 200);
      });

      final oauthClient = DesktopOAuthClient(
        httpClient: mockHttp,
        tokenEndpoint: Uri.parse('https://oauth.test/token'),
        userInfoEndpoint: Uri.parse('https://oauth.test/userinfo'),
        urlLauncher: (authUri) async {
          final redirect = Uri.parse(authUri.queryParameters['redirect_uri']!);
          final state = authUri.queryParameters['state']!;
          unawaited(
            HttpClient().getUrl(redirect.replace(queryParameters: {
              'code': 'win-code',
              'state': state,
            })).then((req) => req.close()),
          );
          return true;
        },
      );

      final service = DriveSyncService.forTesting()
        ..desktopOAuthOverride = true
        ..desktopOAuthClient = oauthClient;

      await service.setDesktopOAuthCredentials(
        clientId: 'win-client-id',
        clientSecret: 'win-client-secret',
      );
      expect(service.hasDesktopOAuthConfig, isTrue);

      final ok = await service.signIn();
      expect(ok, isTrue);
      expect(service.isSignedIn, isTrue);
      expect(service.email, 'win@example.com');

      // New service instance restores persisted session without re-prompting.
      final restored = DriveSyncService.forTesting()
        ..desktopOAuthOverride = true
        ..desktopOAuthClient = oauthClient;
      await restored.restoreSession();
      expect(restored.isSignedIn, isTrue);
      expect(restored.email, 'win@example.com');

      await restored.signOut();
      expect(restored.isSignedIn, isFalse);
      expect(restored.email, isNull);
    });
  });
}
