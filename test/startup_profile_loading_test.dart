import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:inoapp/models/user_profile.dart';
import 'package:inoapp/screens/splash/splash_screen.dart';
import 'package:inoapp/services/startup_profile_loader.dart';
import 'package:inoapp/theme/app_theme.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

UserProfile _sampleProfile({
  String authUserId = 'auth-user-1',
  String fullName = 'Tanish Kumar',
  String email = 'tanish@example.com',
  String? phone = '+919876543210',
}) {
  return UserProfile(
    id: 'profile-row-1',
    authUserId: authUserId,
    fullName: fullName,
    email: email,
    phone: phone,
    preferredLanguage: 'en',
    biometricEnabled: false,
    createdAt: DateTime.utc(2026, 1, 1),
    updatedAt: DateTime.utc(2026, 1, 1),
  );
}

StartupSessionSnapshot _session({
  String userId = 'auth-user-1',
  bool isExpired = false,
  String email = 'tanish@example.com',
  String phone = '+919876543210',
  bool emailConfirmed = true,
  bool phoneConfirmed = true,
  Map<String, dynamic> metadata = const <String, dynamic>{},
}) {
  return StartupSessionSnapshot(
    userId: userId,
    isExpired: isExpired,
    email: email,
    phone: phone,
    emailConfirmed: emailConfirmed,
    phoneConfirmed: phoneConfirmed,
    metadata: metadata,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('StartupProfileLoader unit tests', () {
    test('1. Valid active session + existing profile succeeds without refresh and logs stages', () async {
      final logs = <String>[];
      var refreshCalls = 0;
      var fetchCalls = 0;

      final loader = StartupProfileLoader(
        readSession: () => _session(isExpired: false),
        refreshSession: () async {
          refreshCalls++;
          return _session(isExpired: false);
        },
        getCachedProfile: (_) async => null,
        fetchProfile: (uid) async {
          fetchCalls++;
          expect(uid, 'auth-user-1');
          return _sampleProfile(authUserId: uid);
        },
        logEvent: (event, {code}) => logs.add(code == null ? event : '$event:$code'),
      );

      final result = await loader.load();
      expect(result.status, StartupProfileStatus.loaded);
      expect(result.isLoaded, isTrue);
      expect(result.profile?.authUserId, 'auth-user-1');
      expect(result.fromCache, isFalse);
      expect(refreshCalls, 0);
      expect(fetchCalls, 1);
      expect(logs, contains('app.startup:launch'));
      expect(logs, contains('auth.session.restore:active'));
      expect(logs, contains('auth.user.resolve:ok'));
      expect(logs, contains('profile.fetch.start'));
      expect(logs, contains('profile.fetch.success'));
    });

    test('2. Expired restored session proactively refreshes before querying profile (fixes cold-start 401 race)', () async {
      final logs = <String>[];
      var refreshCalls = 0;
      var fetchCalls = 0;
      var refreshed = false;

      final loader = StartupProfileLoader(
        readSession: () => _session(isExpired: true),
        refreshSession: () async {
          refreshCalls++;
          refreshed = true;
          return _session(isExpired: false);
        },
        getCachedProfile: (_) async => null,
        fetchProfile: (uid) async {
          fetchCalls++;
          expect(refreshed, isTrue,
              reason: 'Profile query must wait for expired access token refresh');
          return _sampleProfile(authUserId: uid);
        },
        logEvent: (event, {code}) => logs.add(code == null ? event : '$event:$code'),
      );

      final result = await loader.load();
      expect(result.status, StartupProfileStatus.loaded);
      expect(refreshCalls, 1);
      expect(fetchCalls, 1);
      expect(logs, contains('auth.session.restore:expired'));
      expect(logs, contains('auth.session.restore:refreshed'));
      expect(logs, contains('profile.fetch.success'));
    });

    test('3. Clock-skewed PGRST301 JWT-expired error refreshes session once and succeeds on retry', () async {
      var refreshCalls = 0;
      var fetchCalls = 0;

      final loader = StartupProfileLoader(
        readSession: () => _session(isExpired: false),
        refreshSession: () async {
          refreshCalls++;
          return _session(isExpired: false);
        },
        getCachedProfile: (_) async => null,
        fetchProfile: (uid) async {
          fetchCalls++;
          if (fetchCalls == 1) {
            throw const PostgrestException(
              message: 'JWT expired',
              code: 'PGRST301',
            );
          }
          return _sampleProfile(authUserId: uid);
        },
        logEvent: (_, {code}) {},
      );

      final result = await loader.load();
      expect(result.status, StartupProfileStatus.loaded);
      expect(refreshCalls, 1);
      expect(fetchCalls, 2);
    });

    test('4. Temporary network error returns recoverable networkError without losing session; retry succeeds', () async {
      final logs = <String>[];
      var online = false;

      final loader = StartupProfileLoader(
        readSession: () => _session(),
        refreshSession: () async => _session(),
        getCachedProfile: (_) async => null,
        fetchProfile: (uid) async {
          if (!online) {
            throw ClientException('SocketException: Failed host lookup');
          }
          return _sampleProfile(authUserId: uid);
        },
        logEvent: (event, {code}) => logs.add(code == null ? event : '$event:$code'),
      );

      final first = await loader.load();
      expect(first.status, StartupProfileStatus.networkError);
      expect(first.isRecoverableError, isTrue);
      expect(logs, contains('profile.fetch.network_error:client_error'));

      // Network recovers -> retry succeeds without app restart.
      online = true;
      final retry = await loader.load(isRetry: true);
      expect(retry.status, StartupProfileStatus.loaded);
      expect(retry.profile?.authUserId, 'auth-user-1');
    });

    test('5. Missing profile row triggers existing missingProfile / pendingSecondFactor recovery', () async {
      final logs = <String>[];

      final missingLoader = StartupProfileLoader(
        readSession: () => _session(emailConfirmed: true, phoneConfirmed: true),
        refreshSession: () async => _session(),
        getCachedProfile: (_) async => null,
        fetchProfile: (_) async => null,
        logEvent: (event, {code}) => logs.add(code == null ? event : '$event:$code'),
      );
      final missing = await missingLoader.load();
      expect(missing.status, StartupProfileStatus.missingProfile);
      expect(logs, contains('profile.fetch.empty'));
      expect(logs, contains('profile.recovery.start'));

      final secondFactorLoader = StartupProfileLoader(
        readSession: () => _session(
          emailConfirmed: true,
          phoneConfirmed: false,
          phone: '+919876543210',
        ),
        refreshSession: () async => _session(),
        getCachedProfile: (_) async => null,
        fetchProfile: (_) async => null,
        logEvent: (_, {code}) {},
      );
      final pending = await secondFactorLoader.load();
      expect(pending.status, StartupProfileStatus.pendingSecondFactor);
    });

    test('6. RLS / permission denied (42501) fails safely without leaking DB error or misusing stale cache', () async {
      final logs = <String>[];
      final loader = StartupProfileLoader(
        readSession: () => _session(),
        refreshSession: () async => _session(),
        getCachedProfile: (_) async => _sampleProfile(),
        fetchProfile: (_) async {
          throw const PostgrestException(
            message: 'permission denied for table users',
            code: '42501',
          );
        },
        logEvent: (event, {code}) => logs.add(code == null ? event : '$event:$code'),
      );

      final result = await loader.load();
      expect(result.status, StartupProfileStatus.permissionDenied);
      expect(result.isRecoverableError, isTrue);
      expect(result.profile, isNull);
      expect(logs, contains('profile.fetch.permission_denied:42501'));
    });

    test('7. Revoked/invalid refresh token returns sessionInvalid, while AuthRetryableFetchException stays recoverable', () async {
      final revokedLoader = StartupProfileLoader(
        readSession: () => _session(isExpired: true),
        refreshSession: () async {
          throw const AuthException(
            'Invalid Refresh Token: Refresh Token Not Found',
            statusCode: '400',
            code: 'refresh_token_not_found',
          );
        },
        getCachedProfile: (_) async => null,
        fetchProfile: (_) async => _sampleProfile(),
        logEvent: (_, {code}) {},
      );
      final revoked = await revokedLoader.load();
      expect(revoked.status, StartupProfileStatus.sessionInvalid);

      final transientAuthLoader = StartupProfileLoader(
        readSession: () => _session(isExpired: true),
        refreshSession: () async {
          throw AuthRetryableFetchException(message: 'Network unreachable');
        },
        getCachedProfile: (_) async => null,
        fetchProfile: (_) async => _sampleProfile(),
        logEvent: (_, {code}) {},
      );
      final transient = await transientAuthLoader.load();
      expect(transient.status, StartupProfileStatus.networkError,
          reason: 'Temporary network error during refresh must preserve saved session');
    });

    test('8. Multiple simultaneous startup calls share ONE profile-fetch operation', () async {
      final completer = Completer<UserProfile?>();
      var fetchCalls = 0;

      final loader = StartupProfileLoader(
        readSession: () => _session(),
        refreshSession: () async => _session(),
        getCachedProfile: (_) async => null,
        fetchProfile: (_) {
          fetchCalls++;
          return completer.future;
        },
        logEvent: (_, {code}) {},
      );

      final f1 = loader.load();
      final f2 = loader.load();
      final f3 = loader.load(isRetry: true);

      completer.complete(_sampleProfile());
      final results = await Future.wait([f1, f2, f3]);

      expect(fetchCalls, 1,
          reason: 'Concurrent startup/retry calls must coalesce into one fetch');
      for (final r in results) {
        expect(r.status, StartupProfileStatus.loaded);
      }
    });

    test('UserProfile.fromMap handles nullable text/timestamps safely and rejects missing ids', () {
      final parsed = UserProfile.fromMap(<String, dynamic>{
        'id': 'row-1',
        'auth_user_id': 'auth-1',
        'full_name': null,
        'email': null,
        'phone': '+919876543210',
        'preferred_language': null,
        'biometric_enabled': null,
        'created_at': null,
        'updated_at': null,
      });
      expect(parsed.id, 'row-1');
      expect(parsed.authUserId, 'auth-1');
      expect(parsed.fullName, '');
      expect(parsed.email, '');
      expect(parsed.preferredLanguage, 'en');

      expect(
        () => UserProfile.fromMap(const {'id': '', 'auth_user_id': 'auth-1'}),
        throwsFormatException,
      );
    });
  });

  group('SplashScreen startup, slow network, retry & navigation widget tests', () {
    testWidgets('1 & 2. Valid session + slow profile (>1.5s splashBudget) waits cleanly and navigates to Home ONCE without showing error', (tester) async {
      tester.view.physicalSize = const Size(1400, 2800);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final fetchCompleter = Completer<UserProfile?>();
      var fetchCalls = 0;
      final navigatedProfiles = <UserProfile>[];

      final loader = StartupProfileLoader(
        readSession: () => _session(),
        refreshSession: () async => _session(),
        getCachedProfile: (_) async => null,
        fetchProfile: (_) {
          fetchCalls++;
          return fetchCompleter.future;
        },
        logEvent: (_, {code}) {},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: SplashScreen(
            profileLoader: loader,
            checkOnline: () async => true,
            hasAcceptedTerms: () => true,
            needsMfaChallenge: () async => false,
            onNavigateToShell: navigatedProfiles.add,
          ),
        ),
      );

      // Advance well past 800ms animation + 1500ms AppPreload.splashBudget (total 3.2s)
      // while the profile query is still in flight.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 2300));

      // Previously, the 1.5s timeout fired here, faded the shield to 0 (blank screen),
      // and showed "We couldn't load your profile."!
      expect(find.textContaining("We couldn't load your profile"), findsNothing,
          reason: 'In-flight profile lookup must NOT time out at 1.5s splashBudget');
      expect(find.text('Try again'), findsNothing);
      expect(fetchCalls, 1);
      expect(navigatedProfiles, isEmpty);

      // Profile finally arrives -> fades out and navigates to Home STRICTLY ONCE.
      fetchCompleter.complete(_sampleProfile());
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(navigatedProfiles, hasLength(1));
      expect(navigatedProfiles.first.authUserId, 'auth-user-1');
    });

    testWidgets('3 & 4. Temporary network error shows retry UI with shield visible; tapping Try again recovers to Home', (tester) async {
      tester.view.physicalSize = const Size(1400, 2800);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      var isOnline = false;
      var fetchCalls = 0;
      final navigatedProfiles = <UserProfile>[];

      final loader = StartupProfileLoader(
        readSession: () => _session(),
        refreshSession: () async => _session(),
        getCachedProfile: (_) async => null,
        fetchProfile: (uid) async {
          fetchCalls++;
          if (!isOnline) {
            throw ClientException('SocketException: No route to host');
          }
          return _sampleProfile(authUserId: uid);
        },
        logEvent: (_, {code}) {},
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: SplashScreen(
            profileLoader: loader,
            checkOnline: () async => isOnline,
            hasAcceptedTerms: () => true,
            needsMfaChallenge: () async => false,
            onNavigateToShell: navigatedProfiles.add,
          ),
        ),
      );

      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 200));

      // Error message + Try again button are shown AND INO branding stays visible (not faded to 0).
      expect(
        find.text(
          "We couldn't load your profile. Your sign-in is saved. Check your connection and try again.",
        ),
        findsOneWidget,
      );
      expect(find.text('Try again'), findsOneWidget);
      expect(fetchCalls, 1);
      expect(navigatedProfiles, isEmpty);

      // Restore connection and tap Try again -> refreshes connectivity & enters Home!
      isOnline = true;
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pump(const Duration(milliseconds: 300));

      expect(fetchCalls, 2);
      expect(navigatedProfiles, hasLength(1));
      expect(navigatedProfiles.first.authUserId, 'auth-user-1');
    });

    testWidgets('5, 6 & 7. Missing profile -> CompleteProfile, RLS 42501 -> safe error, Invalid session -> Login', (tester) async {
      tester.view.physicalSize = const Size(1400, 2800);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      // A) Missing profile -> Complete Profile recovery.
      var completeProfileNavs = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: SplashScreen(
            key: const ValueKey('missing'),
            profileLoader: StartupProfileLoader(
              readSession: () => _session(),
              refreshSession: () async => _session(),
              getCachedProfile: (_) async => null,
              fetchProfile: (_) async => null,
              logEvent: (_, {code}) {},
            ),
            checkOnline: () async => true,
            hasAcceptedTerms: () => true,
            needsMfaChallenge: () async => false,
            onNavigateToCompleteProfile: () => completeProfileNavs++,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 300));
      expect(completeProfileNavs, 1);

      // B) RLS 42501 -> safe error message without leaking raw Postgrest text.
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: SplashScreen(
            key: const ValueKey('rls'),
            profileLoader: StartupProfileLoader(
              readSession: () => _session(),
              refreshSession: () async => _session(),
              getCachedProfile: (_) async => null,
              fetchProfile: (_) async => throw const PostgrestException(
                message: 'permission denied for table users',
                code: '42501',
              ),
              logEvent: (_, {code}) {},
            ),
            checkOnline: () async => true,
            hasAcceptedTerms: () => true,
            needsMfaChallenge: () async => false,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 200));
      expect(find.textContaining("We couldn't access your profile right now"), findsOneWidget);
      expect(find.textContaining('42501'), findsNothing);
      expect(find.textContaining('Postgrest'), findsNothing);

      // C) Genuinely invalid/revoked session -> Login recovery.
      var loginNavs = 0;
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: SplashScreen(
            key: const ValueKey('invalid'),
            profileLoader: StartupProfileLoader(
              readSession: () => _session(isExpired: true),
              refreshSession: () async => throw const AuthException(
                'Invalid Refresh Token: Refresh Token Not Found',
                statusCode: '400',
                code: 'refresh_token_not_found',
              ),
              getCachedProfile: (_) async => null,
              fetchProfile: (_) async => _sampleProfile(),
              logEvent: (_, {code}) {},
            ),
            checkOnline: () async => true,
            hasAcceptedTerms: () => true,
            needsMfaChallenge: () async => false,
            onNavigateToLogin: () => loginNavs++,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 300));
      expect(loginNavs, 1);
    });

    testWidgets('9 & 10. App restart restores session and loads profile cleanly with strictly one Home navigation', (tester) async {
      tester.view.physicalSize = const Size(1400, 2800);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final navLog = <String>[];

      // Launch 1 (expired token after cold restart -> auto-refreshes -> Home)
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: SplashScreen(
            key: const ValueKey('restart-1'),
            profileLoader: StartupProfileLoader(
              readSession: () => _session(isExpired: true),
              refreshSession: () async => _session(isExpired: false),
              getCachedProfile: (_) async => null,
              fetchProfile: (uid) async => _sampleProfile(authUserId: uid),
              logEvent: (_, {code}) {},
            ),
            checkOnline: () async => true,
            hasAcceptedTerms: () => true,
            needsMfaChallenge: () async => false,
            onNavigateToShell: (p) => navLog.add('launch1:${p.authUserId}'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 400));
      expect(navLog, ['launch1:auth-user-1']);

      // Simulated App Restart (unmount + remount fresh SplashScreen with active saved session)
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light,
          home: SplashScreen(
            key: const ValueKey('restart-2'),
            profileLoader: StartupProfileLoader(
              readSession: () => _session(isExpired: false),
              refreshSession: () async => _session(isExpired: false),
              getCachedProfile: (_) async => null,
              fetchProfile: (uid) async => _sampleProfile(authUserId: uid),
              logEvent: (_, {code}) {},
            ),
            checkOnline: () async => true,
            hasAcceptedTerms: () => true,
            needsMfaChallenge: () async => false,
            onNavigateToShell: (p) => navLog.add('launch2:${p.authUserId}'),
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 900));
      await tester.pump(const Duration(milliseconds: 400));
      expect(navLog, ['launch1:auth-user-1', 'launch2:auth-user-1']);
    });
  });
}
