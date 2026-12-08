import 'dart:async';

import 'package:http/http.dart' show ClientException;
import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/user_profile.dart';
import '../repositories/user_repository.dart';
import 'auth_service.dart';
import 'signup_identity_flow.dart';

/// Outcome status of restoring the authenticated user's profile at startup.
enum StartupProfileStatus {
  /// No saved session exists; proceed to guest / onboarding / login flow.
  signedOut,

  /// Authenticated profile loaded (live or safe offline cache fallback).
  loaded,

  /// Confirmed via a successful empty query that no `public.users` row exists
  /// yet for this authenticated user; route to existing Complete Profile flow.
  missingProfile,

  /// Confirmed that a dual-identifier signup still needs its second factor
  /// verified before creating the profile row.
  pendingSecondFactor,

  /// Recoverable network / connectivity failure. Saved session is preserved.
  networkError,

  /// Recoverable request timeout. Saved session is preserved.
  timeout,

  /// Database RLS / permission denial (`42501`). Saved session is preserved and
  /// safe error UI is shown without exposing raw database details.
  permissionDenied,

  /// The persisted session/refresh token is genuinely expired or revoked and
  /// could not be refreshed. Route to existing login recovery.
  sessionInvalid,
}

/// Immutable result produced by [StartupProfileLoader.load].
class StartupProfileResult {
  const StartupProfileResult({
    required this.status,
    this.profile,
    this.fromCache = false,
    this.errorCode,
  });

  final StartupProfileStatus status;
  final UserProfile? profile;
  final bool fromCache;
  final String? errorCode;

  bool get isLoaded => status == StartupProfileStatus.loaded && profile != null;

  bool get isRecoverableError =>
      status == StartupProfileStatus.networkError ||
      status == StartupProfileStatus.timeout ||
      status == StartupProfileStatus.permissionDenied;
}

/// Snapshot of the active Supabase auth session used by [StartupProfileLoader]
/// so startup logic is 100% testable without requiring live Supabase globals.
class StartupSessionSnapshot {
  const StartupSessionSnapshot({
    required this.userId,
    required this.isExpired,
    this.email = '',
    this.phone = '',
    this.emailConfirmed = false,
    this.phoneConfirmed = false,
    this.metadata = const <String, dynamic>{},
  });

  factory StartupSessionSnapshot.fromSession(Session session) {
    final user = session.user;
    return StartupSessionSnapshot(
      userId: user.id,
      isExpired: session.isExpired,
      email: user.email ?? '',
      phone: user.phone ?? '',
      emailConfirmed: user.emailConfirmedAt != null,
      phoneConfirmed: user.phoneConfirmedAt != null,
      metadata: user.userMetadata ?? const <String, dynamic>{},
    );
  }

  final String userId;
  final bool isExpired;
  final String email;
  final String phone;
  final bool emailConfirmed;
  final bool phoneConfirmed;
  final Map<String, dynamic> metadata;
}

/// Single-flight startup profile resolver shared by cold launch and Retry.
///
/// Root causes addressed:
/// 1. `Supabase.initialize()` restores a persisted session via
///    `setInitialSession()` even when `session.isExpired == true`, running
///    `recoverSession()` asynchronously in the background. Querying
///    `public.users` immediately with that expired JWT fails with `401/PGRST301`.
///    We proactively refresh expired sessions before querying, and retry once
///    after refresh if PostgREST rejects a clock-skewed JWT.
/// 2. Multiple simultaneous startup / retry triggers coalesce onto a single
///    in-flight Future so overlapping profile queries can never race.
/// 3. Transient network / timeout / RLS / invalid-session errors are explicitly
///    categorized and logged via privacy-safe [logAuthEvent] stage markers
///    (never logging tokens, OTPs, emails, phones, or raw exception text).
class StartupProfileLoader {
  StartupProfileLoader({
    StartupSessionSnapshot? Function()? readSession,
    Future<StartupSessionSnapshot?> Function()? refreshSession,
    Future<UserProfile?> Function(String authUserId)? getCachedProfile,
    Future<UserProfile?> Function(String authUserId)? fetchProfile,
    void Function(String event, {String? code})? logEvent,
  })  : _readSession = readSession ?? _defaultReadSession,
        _refreshSession = refreshSession ?? _defaultRefreshSession,
        _getCachedProfile =
            getCachedProfile ?? UserRepository.instance.getCachedProfile,
        _fetchProfile =
            fetchProfile ?? UserRepository.instance.getProfileByAuthId,
        _log = logEvent ?? logAuthEvent;

  static final StartupProfileLoader instance = StartupProfileLoader();

  final StartupSessionSnapshot? Function() _readSession;
  final Future<StartupSessionSnapshot?> Function() _refreshSession;
  final Future<UserProfile?> Function(String authUserId) _getCachedProfile;
  final Future<UserProfile?> Function(String authUserId) _fetchProfile;
  final void Function(String event, {String? code}) _log;

  Future<StartupProfileResult>? _inFlight;

  bool get isInFlight => _inFlight != null;

  /// Resolves the active session and profile. Concurrent calls share the same
  /// in-flight request so duplicate network queries are never fired.
  Future<StartupProfileResult> load({bool isRetry = false}) {
    final existing = _inFlight;
    if (existing != null) {
      return existing;
    }
    final future = _run(isRetry: isRetry);
    _inFlight = future;
    return future.whenComplete(() {
      if (identical(_inFlight, future)) {
        _inFlight = null;
      }
    });
  }

  Future<StartupProfileResult> _run({required bool isRetry}) async {
    _log('app.startup', code: isRetry ? 'retry' : 'launch');

    StartupSessionSnapshot? session;
    try {
      session = _readSession();
    } catch (_) {
      session = null;
    }

    if (session == null || session.userId.trim().isEmpty) {
      _log('auth.session.restore', code: 'none');
      return const StartupProfileResult(status: StartupProfileStatus.signedOut);
    }

    _log(
      'auth.session.restore',
      code: session.isExpired ? 'expired' : 'active',
    );

    // Proactively refresh an expired persisted access token before querying
    // `public.users`, avoiding the race with SupabaseAuth.recoverSession().
    if (session.isExpired) {
      final refreshOutcome = await _tryRefreshSession(session);
      if (refreshOutcome.result != null) {
        return refreshOutcome.result!;
      }
      session = refreshOutcome.session!;
    }

    final authUserId = session.userId;
    _log('auth.user.resolve', code: 'ok');

    UserProfile? cached;
    try {
      cached = await _getCachedProfile(authUserId);
    } catch (_) {
      cached = null;
    }

    return _fetchWithAuthRecovery(
      session: session,
      cached: cached,
      allowJwtRefreshRetry: true,
    );
  }

  Future<({StartupSessionSnapshot? session, StartupProfileResult? result})>
      _tryRefreshSession(StartupSessionSnapshot staleSession) async {
    try {
      final refreshed = await _refreshSession();
      if (refreshed == null || refreshed.userId.trim().isEmpty) {
        _log('auth.session.restore', code: 'invalid');
        return (
          session: null,
          result: const StartupProfileResult(
            status: StartupProfileStatus.sessionInvalid,
            errorCode: 'session_missing',
          ),
        );
      }
      _log('auth.session.restore', code: 'refreshed');
      return (session: refreshed, result: null);
    } catch (error) {
      if (isInvalidSessionError(error)) {
        _log('auth.session.restore', code: _safeCode(error) ?? 'invalid');
        return (
          session: null,
          result: StartupProfileResult(
            status: StartupProfileStatus.sessionInvalid,
            errorCode: _safeCode(error),
          ),
        );
      }
      // Transient network/timeout error while refreshing an expired token:
      // preserve the saved session and fall back to this user's cached profile
      // if available (offline launch), otherwise show recoverable retry.
      final cached = await _safeReadCache(staleSession.userId);
      if (cached != null && cached.authUserId == staleSession.userId) {
        _log('profile.recovery.success', code: 'cache_offline');
        return (
          session: null,
          result: StartupProfileResult(
            status: StartupProfileStatus.loaded,
            profile: cached,
            fromCache: true,
          ),
        );
      }
      if (error is TimeoutException) {
        _log('profile.fetch.timeout', code: 'refresh');
        return (
          session: null,
          result: const StartupProfileResult(
            status: StartupProfileStatus.timeout,
            errorCode: 'timeout',
          ),
        );
      }
      _log('profile.fetch.network_error', code: 'refresh');
      return (
        session: null,
        result: StartupProfileResult(
          status: StartupProfileStatus.networkError,
          errorCode: _safeCode(error),
        ),
      );
    }
  }

  Future<StartupProfileResult> _fetchWithAuthRecovery({
    required StartupSessionSnapshot session,
    required UserProfile? cached,
    required bool allowJwtRefreshRetry,
  }) async {
    final authUserId = session.userId;
    _log('profile.fetch.start');
    try {
      final Future<UserProfile?> fetchOp = _fetchProfile(authUserId);
      final UserProfile? fresh;
      if (cached != null && cached.authUserId == authUserId) {
        // Fast-path for returning users: if cached profile is available locally,
        // bound initial startup network latency to 2.5s. If the network is slow or
        // laggy, fall back to cached profile immediately to load the app quickly,
        // while the background fetch updates the cache.
        fresh = await fetchOp.timeout(const Duration(milliseconds: 2500));
      } else {
        fresh = await fetchOp;
      }
      if (fresh == null) {
        _log('profile.fetch.empty');
        _log('profile.recovery.start');
        final meta = session.metadata;
        final email =
            ((meta['email'] as String?) ?? session.email).trim();
        final rawPhone =
            ((meta['phone'] as String?) ?? session.phone).trim();
        final phone = DualSignupCoordinator.phoneTarget(rawPhone);
        final needsSecond = secondFactorStillNeeded(
          emailConfirmed: session.emailConfirmed,
          phoneConfirmed: session.phoneConfirmed,
          email: email,
          phone: phone.isEmpty ? rawPhone : phone,
        );
        if (needsSecond) {
          return const StartupProfileResult(
            status: StartupProfileStatus.pendingSecondFactor,
          );
        }
        return const StartupProfileResult(
          status: StartupProfileStatus.missingProfile,
        );
      }

      if (fresh.authUserId != authUserId) {
        _log('profile.fetch.permission_denied', code: 'uid_mismatch');
        return const StartupProfileResult(
          status: StartupProfileStatus.permissionDenied,
          errorCode: 'uid_mismatch',
        );
      }

      _log('profile.fetch.success');
      return StartupProfileResult(
        status: StartupProfileStatus.loaded,
        profile: fresh,
        fromCache: false,
      );
    } catch (error) {
      // If PostgREST rejected the JWT (e.g. clock skew or just-expired token),
      // refresh once and retry the query before declaring an error.
      if (allowJwtRefreshRetry && isExpiredJwtPostgrestError(error)) {
        _log('auth.session.restore', code: 'jwt_retry');
        final refreshOutcome = await _tryRefreshSession(session);
        if (refreshOutcome.result != null) {
          return refreshOutcome.result!;
        }
        return _fetchWithAuthRecovery(
          session: refreshOutcome.session!,
          cached: cached,
          allowJwtRefreshRetry: false,
        );
      }

      if (isInvalidSessionError(error)) {
        _log('auth.session.restore', code: _safeCode(error) ?? 'invalid');
        return StartupProfileResult(
          status: StartupProfileStatus.sessionInvalid,
          errorCode: _safeCode(error),
        );
      }

      if (isPermissionDeniedError(error)) {
        final code = _safeCode(error) ?? '42501';
        _log('profile.fetch.permission_denied', code: code);
        return StartupProfileResult(
          status: StartupProfileStatus.permissionDenied,
          errorCode: code,
        );
      }

      if (error is TimeoutException) {
        _log('profile.fetch.timeout');
        if (cached != null && cached.authUserId == authUserId) {
          _log('profile.recovery.success', code: 'cache_timeout');
          return StartupProfileResult(
            status: StartupProfileStatus.loaded,
            profile: cached,
            fromCache: true,
          );
        }
        return const StartupProfileResult(
          status: StartupProfileStatus.timeout,
          errorCode: 'timeout',
        );
      }

      final code = _safeCode(error);
      _log('profile.fetch.network_error', code: code);
      if (cached != null && cached.authUserId == authUserId) {
        _log('profile.recovery.success', code: 'cache_fallback');
        return StartupProfileResult(
          status: StartupProfileStatus.loaded,
          profile: cached,
          fromCache: true,
        );
      }
      return StartupProfileResult(
        status: StartupProfileStatus.networkError,
        errorCode: code,
      );
    }
  }

  Future<UserProfile?> _safeReadCache(String authUserId) async {
    try {
      return await _getCachedProfile(authUserId);
    } catch (_) {
      return null;
    }
  }

  /// True when PostgREST rejected the request due to an expired or missing JWT.
  static bool isExpiredJwtPostgrestError(Object error) {
    if (error is PostgrestException) {
      final code = (error.code ?? '').toUpperCase();
      final msg = error.message.toLowerCase();
      if (code == 'PGRST301' || code == 'PGRST302' || code == '401') {
        return true;
      }
      if (msg.contains('jwt expired') || msg.contains('invalid jwt')) {
        return true;
      }
    }
    return false;
  }

  /// True when Postgres / PostgREST explicitly refused access via RLS or GRANT.
  static bool isPermissionDeniedError(Object error) {
    if (error is PostgrestException) {
      final code = (error.code ?? '').toUpperCase();
      final msg = error.message.toLowerCase();
      if (code == '42501') return true;
      if (msg.contains('permission denied') ||
          msg.contains('row-level security')) {
        return true;
      }
    }
    return false;
  }

  /// True ONLY when Auth definitively rejected the persisted refresh token or
  /// session as invalid/revoked — NEVER for transient network/timeout errors.
  static bool isInvalidSessionError(Object error) {
    if (error is AuthRetryableFetchException ||
        error is TimeoutException ||
        error is ClientException) {
      return false;
    }
    if (error is AuthSessionMissingException) {
      return true;
    }
    if (error is AuthException) {
      final code = (error.code ?? '').toLowerCase();
      final msg = error.message.toLowerCase();
      final status = error.statusCode ?? '';
      if (code == 'refresh_token_not_found' ||
          code == 'invalid_grant' ||
          code == 'session_not_found' ||
          code == 'session_expired' ||
          code == 'user_not_found' ||
          code == 'bad_jwt') {
        return true;
      }
      if (msg.contains('invalid refresh token') ||
          msg.contains('refresh token not found') ||
          msg.contains('refresh_token_not_found') ||
          msg.contains('invalid_grant') ||
          msg.contains('session_not_found') ||
          msg.contains('user from sub claim in jwt does not exist')) {
        return true;
      }
      // Network/5xx AuthExceptions must stay recoverable.
      if (status == '400' || status == '401' || status == '403') {
        if (!msg.contains('network') &&
            !msg.contains('socket') &&
            !msg.contains('timeout') &&
            !msg.contains('connection')) {
          return true;
        }
      }
    }
    return false;
  }

  static String? _safeCode(Object error) {
    if (error is PostgrestException && error.code != null) {
      return error.code;
    }
    if (error is AuthException && error.code != null) {
      return error.code;
    }
    if (error is TimeoutException) return 'timeout';
    if (error is ClientException) return 'client_error';
    return null;
  }

  static StartupSessionSnapshot? _defaultReadSession() {
    final session = Supabase.instance.client.auth.currentSession;
    if (session == null) return null;
    return StartupSessionSnapshot.fromSession(session);
  }

  static Future<StartupSessionSnapshot?> _defaultRefreshSession() async {
    final res = await Supabase.instance.client.auth
        .refreshSession()
        .timeout(const Duration(seconds: 15));
    final refreshed = res.session ?? Supabase.instance.client.auth.currentSession;
    if (refreshed == null) return null;
    return StartupSessionSnapshot.fromSession(refreshed);
  }
}
