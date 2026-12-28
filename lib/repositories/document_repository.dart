import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show ValueNotifier, visibleForTesting;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../core/storage/shared_prefs_cache.dart';

import '../core/net/net_guard.dart';
import '../core/net/paged_query.dart';
import '../core/perf/perf_tracer.dart';
import '../core/net/stream_download.dart';
import '../models/document.dart';
import '../services/document_file_service.dart';
import '../services/storage_stats_service.dart';
import 'wallet_tables.dart';

/// Thrown when an upload would cause the user's storage to exceed the 5 GB quota.
class StorageQuotaExceededException implements Exception {
  final String message;
  const StorageQuotaExceededException([
    this.message =
        'Storage limit of 5 GB reached. Please delete some documents to continue uploading.',
  ]);

  @override
  String toString() => message;
}

/// The ONLY place in the app that reads/writes wallet records.
///
/// Screens go through this repository instead of querying Supabase directly -
/// the same pattern as [UserRepository]. RLS guarantees a user only ever
/// touches their own rows, so we never pass a user id: every table fills
/// `auth_user_id` from `auth.uid()` automatically.
///
/// Since the 20260727 migration each wallet has its OWN table (see
/// [WalletTables]). Writes therefore need to know which wallet a record belongs
/// to; reads that span wallets go through the read-only `documents` view.
class DocumentRepository {
  DocumentRepository._();
  static final DocumentRepository instance = DocumentRepository._();

  /// The Supabase client (created in main.dart at startup).
  SupabaseClient get _client => Supabase.instance.client;

  static const String _bucket = 'documents';

  /// Hidden wallet that holds PROCESSED SHARE COPIES (black & white / grayscale /
  /// compressed-PDF images produced for a QR share). They live as real document
  /// rows so the existing `share` Edge Function can serve them by id - exactly
  /// like any other document - but sit in their own table, so they never appear
  /// in the user's wallets, search, dashboards or exports.
  static const String shareCacheWallet = '__ino_share_cache__';

  /// The table backing [wallet].
  String _tableFor(String wallet) => WalletTables.slugFor(wallet);

  /// The signed-in user's id, or null when signed out.
  String? get _uid => _client.auth.currentUser?.id;

  /// Bumped every time the document set changes (create / delete / upload) so
  /// listeners - e.g. the Profile storage meter - can refresh automatically
  /// without polling.
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  static void _bump() {
    instance.clearCache();
    revision.value++;
  }

  // --- In-memory cache & request deduplication ------------------------------
  static const Duration _cacheTtl = Duration(minutes: 2);
  List<Document>? _cachedAll;
  DateTime? _cachedAllTime;
  Future<List<Document>>? _inFlightAll;

  /// Current in-memory cached documents snapshot, if populated.
  List<Document>? get cachedAll => _cachedAll;

  final Map<String, List<Document>> _cachedWallet = {};
  final Map<String, DateTime> _cachedWalletTime = {};
  final Map<String, Future<List<Document>>> _inFlightWallet = {};

  /// Clears the document cache (automatically called when documents are modified).
  void clearCache() {
    _cachedAll = null;
    _cachedAllTime = null;
    _cachedWallet.clear();
    _cachedWalletTime.clear();
  }

  static FlutterSecureStorage _secureStorage = const FlutterSecureStorage();

  @visibleForTesting
  static void setSecureStorageForTest(FlutterSecureStorage storage) {
    _secureStorage = storage;
  }

  /// Clears both memory cache and disk persistent cache on sign-out.
  Future<void> clearDiskCache() async {
    clearCache();
    try {
      final userId = _client.auth.currentUser?.id;
      if (userId != null) {
        final key = '${_diskCachePrefix}_$userId';
        await _secureStorage.delete(key: key).timeout(const Duration(seconds: 2));
      }
      final prefs = await SharedPrefsCache.instance.prefsAsync;
      final keys = prefs.getKeys();
      for (final key in keys) {
        if (key.startsWith(_diskCachePrefix)) {
          await prefs.remove(key);
        }
      }
    } catch (e) {
      developer.log('failed to clear document disk cache: $e', name: 'documents');
    }
  }

  // --- Secure disk persistence layer for offline-first hydration -------------
  static const String _diskCachePrefix = 'ino_doc_cache';

  Future<void> _persistDiskCache(String userId, List<Document> list) async {
    try {
      final key = '${_diskCachePrefix}_$userId';
      final jsonList = list.map((d) => d.toMap()).toList();
      final payload = jsonEncode(jsonList);
      // Persist exclusively to encrypted secure storage to protect PII
      await _secureStorage.write(key: key, value: payload);

      // Clean up legacy unencrypted preferences if present
      try {
        final prefs = await SharedPrefsCache.instance.prefsAsync;
        if (prefs.containsKey(key)) {
          await prefs.remove(key);
        }
      } catch (_) {}

      developer.log('[DOC_CACHE] Secure disk cache saved count=${list.length} key=$key', name: 'documents');
    } catch (e) {
      developer.log('failed to persist document disk cache: $e', name: 'documents');
    }
  }

  Future<List<Document>> _readDiskCache(String userId) async {
    try {
      final key = '${_diskCachePrefix}_$userId';
      // 1. Read from encrypted secure storage
      String? raw = await _secureStorage.read(key: key);

      // 2. Legacy fallback: if not in secure storage, check unencrypted preferences and migrate
      if (raw == null || raw.isEmpty) {
        final prefs = await SharedPrefsCache.instance.prefsAsync;
        raw = prefs.getString(key);
        if (raw != null && raw.isNotEmpty) {
          // Migrate into secure storage and wipe plain preferences
          await _secureStorage.write(key: key, value: raw);
          await prefs.remove(key);
          developer.log('[DOC_CACHE] Migrated legacy unencrypted document cache to secure storage', name: 'documents');
        }
      }

      if (raw == null || raw.isEmpty) return const [];
      final List decoded = jsonDecode(raw) as List;
      final docs = decoded.map((e) => Document.fromMap(e as Map<String, dynamic>)).toList();
      developer.log('[DOC_CACHE] Secure disk cache loaded count=${docs.length} key=$key', name: 'documents');
      return docs;
    } catch (e) {
      developer.log('failed to read document disk cache: $e', name: 'documents');
      return const [];
    }
  }

  /// Uploads a local image/PDF to the `documents` Storage bucket and returns
  /// its object path (which you save in the row's `file_path`).
  ///
  /// The path starts with the user's id folder (`<uid>/<timestamp>.ext`), which
  /// is what the Storage RLS policies require. Only succeeds while signed in.
  Future<String> uploadFile(String localPath) async {
    final session = _client.auth.currentSession;
    if (session != null &&
        (session.isExpired ||
            DateTime.now().isAfter(
              DateTime.fromMillisecondsSinceEpoch(
                (session.expiresAt ?? 0) * 1000 - 60000,
              ),
            ))) {
      try {
        await _client.auth.refreshSession();
      } catch (_) {}
    }

    final userId = _client.auth.currentUser?.id;
    if (userId == null) {
      throw const AuthException('You must be signed in to upload a document.');
    }

    // Fast-path: optimize image files in background isolate prior to upload
    final uploadPath =
        await DocumentFileService.instance.optimizeForUpload(localPath);
    final file = File(uploadPath);

    if (await file.exists()) {
      final uploadSize = await file.length();
      final usage = await StorageStatsService.instance.getCached();
      if (usage.usedBytes > 0 &&
          usage.usedBytes + uploadSize > StorageUsage.defaultQuotaBytes) {
        throw const StorageQuotaExceededException();
      }
    }

    final ext = uploadPath.contains('.') ? uploadPath.split('.').last : 'jpg';
    final objectPath = '$userId/${DateTime.now().millisecondsSinceEpoch}.$ext';
    final uploadBytes = await file.exists() ? await file.length() : 0;
    final uploadSw = Stopwatch()..start();
    final stored = await _client.storage
        .from(_bucket)
        .upload(objectPath, file)
        .timeout(NetGuard.storage);
    uploadSw.stop();
    developer.log(
      '[perf.upload] stage=storage_upload ext=$ext bytes=$uploadBytes ms=${uploadSw.elapsedMilliseconds}',
      name: 'perf.upload',
    );
    // `upload` returns the full "<bucket>/<path>" key on success; the value we
    // persist and read back is the object path (without the bucket prefix).
    developer.log(
      'uploaded to bucket=$_bucket path=$objectPath (key=$stored)',
      name: 'storage',
    );
    _bump();
    return objectPath;
  }

  /// A temporary, signed URL for viewing a stored file (private bucket).
  Future<String> signedUrl(String objectPath, {int expiresInSeconds = 3600}) async {
    developer.log('createSignedUrl bucket=$_bucket path=$objectPath', name: 'storage');
    final url = await _client.storage
        .from(_bucket)
        .createSignedUrl(objectPath, expiresInSeconds)
        .timeout(NetGuard.query);
    return url;
  }

  /// Downloads the raw bytes of a stored file (private bucket). Throws if the
  /// object no longer exists.
  ///
  /// Prefer [downloadToFile] when the destination is disk (backups, exports,
  /// save-to-device): it streams in chunks instead of materialising the whole
  /// file in RAM. This byte form remains for viewers, which need the bytes in
  /// memory to render anyway.
  Future<Uint8List> download(String objectPath) {
    developer.log('download bucket=$_bucket path=$objectPath', name: 'storage');
    return _client.storage
        .from(_bucket)
        .download(objectPath)
        .timeout(NetGuard.storage);
  }

  /// Streams a stored file straight to [dest] without ever holding the full
  /// contents in memory - chunked through a signed URL. Use for any path whose
  /// end state is a file on disk; large PDFs no longer spike RAM this way.
  Future<void> downloadToFile(String objectPath, File dest) async {
    developer.log('downloadToFile bucket=$_bucket path=$objectPath',
        name: 'storage');
    final url = await signedUrl(objectPath, expiresInSeconds: 600);
    await streamUrlToFile(
      url,
      dest,
      onError: (code) =>
          StorageException('Download failed (HTTP $code) for $objectPath'),
    );
  }

  /// Renames a document (updates the `name` column).
  Future<void> rename(String id, String name, {required String wallet}) =>
      update(id, {'name': name.trim()}, wallet: wallet);

  /// Moves a document to a different wallet.
  ///
  /// A wallet is now a table, not a column, so this copies the core columns
  /// across and deletes the original. The id is carried over deliberately:
  /// document protection flags and live share links reference it, and letting a
  /// move mint a new id would silently break both.
  ///
  /// Only the columns every wallet shares travel. Wallet-specific detail (a
  /// property's registration data, a card's last4) does NOT survive a move,
  /// because the destination table has nowhere to put it.
  /// Executes a database mutation with schema-aware resilience and automatic self-healing.
  ///
  /// Critical Safety Requirement #1: Debug logging per table.
  /// Critical Safety Requirement #2: Verified column eviction before retry.
  /// Critical Safety Requirement #3: Validates table existence, auth_user_id presence when required,
  /// and empty payload abortion without inserting blank rows or crashing.
  Future<T> _executeWithSchemaResilience<T>({
    required String table,
    required Map<String, dynamic> initialPayload,
    required Future<T> Function(Map<String, dynamic> payload) operation,
    bool requireAuthUserId = false,
    bool allowEmptyAbort = false,
  }) async {
    // 1. Validate table exists
    final exists = await WalletTables.tableExists(table);
    if (!exists) {
      developer.log(
        '[WalletSchema] WARNING: Wallet table "$table" does not exist in database. Aborting gracefully.',
        name: 'wallet.schema',
      );
      throw PostgrestException(
        message: 'Wallet table "$table" does not exist in database.',
        code: 'PGRST205',
      );
    }

    // 2. Validate auth_user_id exists in payload when required
    if (requireAuthUserId &&
        (!initialPayload.containsKey('auth_user_id') ||
            initialPayload['auth_user_id'] == null ||
            (initialPayload['auth_user_id'] as String).trim().isEmpty)) {
      developer.log(
        '[WalletSchema] WARNING: auth_user_id is missing from required payload for table "$table". Aborting gracefully.',
        name: 'wallet.schema',
      );
      throw const PostgrestException(
        message: 'auth_user_id is required in payload for this operation.',
        code: 'MISSING_AUTH_USER_ID',
      );
    }

    // 3. Pre-filter payload using schema knowledge
    var activePayload = await WalletTables.filterPayloadForTable(table, initialPayload);
    if (activePayload.isEmpty) {
      developer.log(
        '[WalletSchema] WARNING: Payload for "$table" is empty after schema filtering. Aborting mutation gracefully without blank rows.',
        name: 'wallet.schema',
      );
      if (allowEmptyAbort) {
        return null as T;
      }
      throw const PostgrestException(
        message: 'No valid columns provided for wallet mutation.',
        code: 'EMPTY_PAYLOAD',
      );
    }

    // 4. Attempt operation with retry on unexpected column mismatch
    try {
      return await operation(activePayload);
    } on PostgrestException catch (e) {
      // Check for column mismatch errors (PGRST204: schema cache, 42703: undefined column)
      final isColMismatch = e.code == 'PGRST204' ||
          e.code == '42703' ||
          e.message.toLowerCase().contains('could not find the') ||
          e.message.toLowerCase().contains('does not exist');

      if (!isColMismatch) rethrow;

      // Extract column name from error message:
      // "Could not find the 'consent' column of 'w_school'"
      // or "column w_school.consent does not exist"
      final match = RegExp(r"Could not find the '([a-zA-Z0-9_]+)' column", caseSensitive: false).firstMatch(e.message) ??
          RegExp(r'column [^.]+\.([a-zA-Z0-9_]+) does not exist', caseSensitive: false).firstMatch(e.message);

      final problematicCol = match?.group(1);
      if (problematicCol == null) {
        developer.log('[WalletSchema] Failed to parse column name from error: ${e.message}', name: 'wallet.schema');
        rethrow;
      }

      developer.log(
        '[WalletSchema] Detected unexpected column error for "$problematicCol" on "$table". Performing verified eviction and retry...',
        name: 'wallet.schema',
      );

      // Safety Requirement #2: Verify truly does not exist, re-fetch schema, evict
      final evicted = await WalletTables.safelyEvictColumn(table, problematicCol);
      if (!evicted) {
        // If the column actually exists, the error was something else, do not loop
        rethrow;
      }

      activePayload = Map<String, dynamic>.from(activePayload)..remove(problematicCol);
      if (activePayload.isEmpty) {
        developer.log(
          '[WalletSchema] WARNING: Payload became empty after evicting "$problematicCol". Aborting gracefully without blank row.',
          name: 'wallet.schema',
        );
        if (allowEmptyAbort) {
          return null as T;
        }
        throw PostgrestException(
          message: 'Payload became empty after removing invalid column "$problematicCol".',
          code: 'EMPTY_PAYLOAD',
        );
      }

      // Retry mutation with sanitized payload
      return await operation(activePayload);
    }
  }

  /// Moves a document to a different wallet.
  ///
  /// A wallet is now a table, not a column, so this copies the core columns
  /// across and deletes the original. The id is carried over deliberately:
  /// document protection flags and live share links reference it, and letting a
  /// move mint a new id would silently break both.
  ///
  /// Only the columns every wallet shares travel. Wallet-specific detail (a
  /// property's registration data, a card's last4) does NOT survive a move,
  /// because the destination table has nowhere to put it.
  Future<void> move(String id,
      {required String fromWallet, required String toWallet}) async {
    final userId = _uid;
    if (userId == null) {
      throw const AuthException('You must be signed in to move a document.');
    }
    final fromTable = _tableFor(fromWallet);
    final toTable = _tableFor(toWallet);
    if (fromTable == toTable) {
      if (fromTable == 'w_custom_documents' && fromWallet != toWallet) {
        await update(id, {'wallet': toWallet}, wallet: fromWallet);
        _bump();
      }
      return;
    }

    final row = await _client
        .from(fromTable)
        .select()
        .eq('id', id)
        .eq('auth_user_id', userId)
        .single()
        .timeout(NetGuard.query);

    final movePayload = <String, dynamic>{
      'id': row['id'],
      'auth_user_id': userId,
      'name': row['name'],
      'category': row['category'],
      'record_number': row['record_number'],
      'status': row['status'],
      'tags': row['tags'],
      'notes': row['notes'],
      'is_favorite': row['is_favorite'],
      'expires_at': row['expires_at'],
      'file_path': row['file_path'],
      'created_at': row['created_at'],
      // A move is not a new save - carry the original row's consent forward if available.
      'consent': row['consent'] ?? false,
    };
    if (toTable == 'w_custom_documents') {
      movePayload['wallet'] = toWallet;
    }

    await _executeWithSchemaResilience<void>(
      table: toTable,
      initialPayload: movePayload,
      requireAuthUserId: true,
      operation: (payload) =>
          _client.from(toTable).insert(payload).timeout(NetGuard.mutation),
    );

    await _client
        .from(fromTable)
        .delete()
        .eq('id', id)
        .eq('auth_user_id', userId)
        .timeout(NetGuard.mutation);
    _bump();
  }

  /// Inserts a new document row into [wallet]'s table and returns it.
  ///
  /// Only sends the columns we own; the database fills the rest (`id`,
  /// `auth_user_id`, timestamps) from the DEFAULTs in the schema.
  ///
  /// RLS note: only succeeds while the user is signed in, because the INSERT
  /// policy requires `auth.uid() = auth_user_id`.
  Future<Document> create({
    required String wallet,
    required String name,
    String? category,
    String? recordNumber,
    String status = 'active',
    List<String> tags = const [],
    String? notes,
    bool isFavorite = false,
    DateTime? expiresAt,
    String? filePath,
    String? doctorName,
    Map<String, dynamic>? extraColumns,
  }) async {
    final userId = _uid;
    if (userId == null) {
      throw const AuthException('You must be signed in to add a document.');
    }
    final targetTable = _tableFor(wallet);
    final insertData = <String, dynamic>{
      'auth_user_id': userId,
      'name': name,
      'category': category,
      'record_number': recordNumber,
      'status': status,
      'tags': tags,
      'notes': notes,
      'is_favorite': isFavorite,
      'expires_at': expiresAt == null ? null : _dateOnly(expiresAt),
      'file_path': filePath,
      'consent': true,
    };
    if (extraColumns != null && extraColumns.isNotEmpty) {
      for (final entry in extraColumns.entries) {
        if (entry.key == 'auth_user_id' ||
            entry.key == 'id' ||
            entry.key == 'consent') {
          continue;
        }
        if (entry.value != null) {
          insertData[entry.key] = entry.value;
        }
      }
    }
    if (targetTable == 'w_health_wallet') {
      insertData['doctor_name'] = doctorName;
    }
    if (targetTable == 'w_custom_documents') {
      insertData['wallet'] = wallet;
    }

    final dbSw = Stopwatch()..start();
    final row = await _executeWithSchemaResilience<Map<String, dynamic>>(
      table: targetTable,
      initialPayload: insertData,
      requireAuthUserId: true,
      operation: (payload) => _client
          .from(targetTable)
          .insert(payload)
          .select() // ask Supabase to return the inserted row
          .single() // expect exactly one row back
          .timeout(NetGuard.mutation),
    );
    dbSw.stop();
    developer.log(
      '[perf.upload] stage=db_insert ms=${dbSw.elapsedMilliseconds}',
      name: 'perf.upload',
    );

    _bump();
    return Document.fromMap(row, wallet: wallet);
  }

  /// Resilient network timeout for document queries to ensure complete sync on fresh install.
  static const Duration _queryTimeout = NetGuard.query;

  /// All documents in one wallet, newest first. Reads the wallet's own table
  /// rather than the union view, so it never scans the other wallets.
  Future<List<Document>> listForWallet(String wallet, {bool forceRefresh = false}) =>
      PerfTracer.traceQuery('DocumentRepository.listForWallet($wallet)', () async {
    final userId = _uid;
    if (userId == null) return const [];

    final now = DateTime.now();
    if (!forceRefresh &&
        _cachedWallet.containsKey(wallet) &&
        _cachedWalletTime.containsKey(wallet) &&
        now.difference(_cachedWalletTime[wallet]!) < _cacheTtl) {
      return _cachedWallet[wallet]!;
    }

    if (_inFlightWallet.containsKey(wallet)) {
      return _inFlightWallet[wallet]!;
    }

    final future = () async {
      try {
        final targetTable = _tableFor(wallet);
        final rows = await fetchAllPaged(
          (from, to) {
            var query = _client
                .from(targetTable)
                .select()
                .eq('auth_user_id', userId);
            if (targetTable == 'w_custom_documents') {
              query = query.eq('wallet', wallet);
            }
            return query
                .order('created_at', ascending: false)
                .order('id', ascending: false)
                .range(from, to)
                .timeout(_queryTimeout);
          },
          label: 'listForWallet($wallet)',
        );
        final list = [for (final r in rows) Document.fromMap(r, wallet: wallet)];
        _cachedWallet[wallet] = list;
        _cachedWalletTime[wallet] = DateTime.now();
        developer.log('[DOC_CACHE] Network sync success wallet=$wallet count=${list.length}', name: 'documents');
        return list;
      } catch (e) {
        developer.log('[DOC_CACHE] Network sync failed using cache wallet=$wallet error: $e', name: 'documents');
        if (_cachedWallet.containsKey(wallet)) {
          return _cachedWallet[wallet]!;
        }
        final allDocs = _cachedAll ?? await _readDiskCache(userId);
        final walletDocs = allDocs.where((d) => WalletTables.slugFor(d.wallet) == WalletTables.slugFor(wallet)).toList();
        _cachedWallet[wallet] = walletDocs;
        return walletDocs;
      } finally {
        _inFlightWallet.remove(wallet);
      }
    }();

    _inFlightWallet[wallet] = future;
    return future;
  });

  /// Every document belonging to the signed-in user, newest first, across every
  /// wallet - so this reads the `documents` union view. Excludes the hidden
  /// [shareCacheWallet] copies so processed share images never surface in
  /// search / dashboards / exports.
  Future<List<Document>> listAll({bool forceRefresh = false}) =>
      PerfTracer.traceQuery('DocumentRepository.listAll', () async {
    final userId = _uid;
    if (userId == null) return const [];

    final now = DateTime.now();
    if (!forceRefresh &&
        _cachedAll != null &&
        _cachedAllTime != null &&
        now.difference(_cachedAllTime!) < _cacheTtl) {
      return _cachedAll!;
    }

    if (_inFlightAll != null) {
      return _inFlightAll!;
    }

    // Hydrate disk cache into RAM if memory cache is null for instant offline rendering
    var hasLocalDiskData = false;
    if (_cachedAll == null) {
      final diskDocs = await _readDiskCache(userId);
      if (diskDocs.isNotEmpty) {
        _cachedAll = diskDocs;
        _cachedAllTime = DateTime.now();
        hasLocalDiskData = true;
      }
    }

    final fetchFuture = () async {
      try {
        final rows = await fetchAllPaged(
          (from, to) => _client
              .from(WalletTables.documentsView)
              .select()
              .eq('auth_user_id', userId)
              .neq('wallet', shareCacheWallet)
              .order('created_at', ascending: false)
              .order('id', ascending: false)
              .range(from, to)
              .timeout(_queryTimeout),
          label: 'listAll',
        );
        final list = [for (final r in rows) Document.fromMap(r)];
        final wasEmpty = _cachedAll == null || _cachedAll!.isEmpty;
        _cachedAll = list;
        _cachedAllTime = DateTime.now();
        developer.log('[DOC_CACHE] Network sync success count=${list.length}', name: 'documents');
        unawaited(_persistDiskCache(userId, list));
        if (wasEmpty && list.isNotEmpty) {
          revision.value++;
        }
        return list;
      } catch (e) {
        developer.log('[DOC_CACHE] Network sync failed using cache error: $e', name: 'documents');
        final fallback = _cachedAll ?? await _readDiskCache(userId);
        _cachedAll = fallback;
        return fallback;
      } finally {
        _inFlightAll = null;
      }
    }();

    _inFlightAll = fetchFuture;

    // If we have valid local disk data, fire-and-forget network sync in background so UI renders instantly!
    if (hasLocalDiskData && !forceRefresh) {
      unawaited(fetchFuture);
      return _cachedAll!;
    }

    return fetchFuture;
  });

  /// The processed share copies (hidden [shareCacheWallet] rows), newest first.
  Future<List<Document>> listShareCopies() => listForWallet(shareCacheWallet);

  /// Best-effort cleanup of processed share copies older than [olderThan] (past
  /// the maximum share TTL, so their QR links have already expired). Removes both
  /// the row and its Storage object. Never throws - cleanup is opportunistic.
  Future<void> pruneShareCopies(
      {Duration olderThan = const Duration(days: 8)}) async {
    try {
      final copies = await listShareCopies();
      if (copies.isEmpty) return;
      final cutoff = DateTime.now().subtract(olderThan);
      final stalePaths = <String>[];
      for (final d in copies) {
        if (d.createdAt.isBefore(cutoff)) {
          final p = d.filePath;
          if (p != null && p.isNotEmpty) stalePaths.add(p);
          await delete(d.id, wallet: shareCacheWallet);
        }
      }
      if (stalePaths.isNotEmpty) await removeObjects(stalePaths);
    } catch (e) {
      developer.log('pruneShareCopies (non-fatal): $e', name: 'storage');
    }
  }

  /// Fresh row for [id] in [wallet], bypassing the list cache.
  ///
  /// Used by Share via QR to re-hydrate `file_path` when the in-memory wallet
  /// list is stale (e.g. offline cache, older add flow, repaired path).
  /// Falls back to the `documents` union view when the row isn't in [wallet]
  /// (e.g. after a move).
  Future<Document?> getById(String id, {required String wallet}) async {
    final userId = _uid;
    if (userId == null) return null;
    try {
      final row = await _client
          .from(_tableFor(wallet))
          .select()
          .eq('id', id)
          .eq('auth_user_id', userId)
          .maybeSingle()
          .timeout(NetGuard.query);
      if (row != null) return Document.fromMap(row, wallet: wallet);

      final any = await _client
          .from(WalletTables.documentsView)
          .select()
          .eq('id', id)
          .eq('auth_user_id', userId)
          .maybeSingle()
          .timeout(NetGuard.query);
      if (any == null) return null;
      return Document.fromMap(any);
    } catch (e, st) {
      developer.log('getById($id, $wallet) failed: $e',
          name: 'docs', error: e, stackTrace: st);
      return null;
    }
  }

  /// Updates a few columns on an existing row (e.g. favourite / status).
  /// RLS guarantees the user can only touch their own rows; the explicit
  /// auth_user_id filter is defense-in-depth so ownership is verified here too.
  Future<void> update(String id, Map<String, dynamic> fields,
      {required String wallet}) async {
    final userId = _uid;
    if (userId == null) {
      throw const AuthException('You must be signed in to edit a document.');
    }
    final targetTable = _tableFor(wallet);

    await _executeWithSchemaResilience<void>(
      table: targetTable,
      initialPayload: fields,
      requireAuthUserId: false,
      allowEmptyAbort: true,
      operation: (payload) => _client
          .from(targetTable)
          .update(payload)
          .eq('id', id)
          .eq('auth_user_id', userId)
          .timeout(NetGuard.mutation),
    );
  }

  /// Deletes a document row by id (only if it belongs to the signed-in user).
  Future<void> delete(String id, {required String wallet}) async {
    final userId = _uid;
    if (userId == null) {
      throw const AuthException('You must be signed in to delete a document.');
    }
    await _client
        .from(_tableFor(wallet))
        .delete()
        .eq('id', id)
        .eq('auth_user_id', userId)
        .timeout(NetGuard.mutation);
    _bump();
  }

  // ---- Storage introspection / account deletion ---------------------------

  /// Lists the raw Storage objects under the signed-in user's folder - used by
  /// the storage meter (sizes) and account deletion (cleanup). Returns an empty
  /// list when signed out. [subFolder] targets e.g. the `backups` sub-folder.
  Future<List<FileObject>> listUserObjects({String? subFolder}) async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) return const [];
    final path = subFolder == null ? userId : '$userId/$subFolder';
    final objects = await _client.storage
        .from(_bucket)
        .list(path: path)
        .timeout(NetGuard.query);
    // Storage returns folder entries with a null id; keep only real files.
    return objects.where((o) => o.id != null).toList();
  }

  /// Removes Storage objects by their full object paths (`<uid>/<file>`).
  Future<void> removeObjects(List<String> objectPaths) async {
    if (objectPaths.isEmpty) return;
    await _client.storage
        .from(_bucket)
        .remove(objectPaths)
        .timeout(NetGuard.mutation);
    developer.log('removed ${objectPaths.length} object(s)', name: 'storage');
  }

  /// Deletes every document row belonging to the signed-in user, in every
  /// wallet. RLS already scopes this to their own rows; the explicit filter
  /// satisfies Supabase's "delete needs a filter" guard.
  ///
  /// Each table is cleared independently: one wallet failing must not leave the
  /// remaining wallets' rows behind on an account deletion.
  Future<void> deleteAllRowsForUser() async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null) return;
    final slugs = await WalletTables.allSlugs();
    Object? firstError;
    for (final slug in slugs) {
      try {
        await _client
            .from(slug)
            .delete()
            .eq('auth_user_id', userId)
            .timeout(NetGuard.mutation);
      } catch (e) {
        developer.log('deleteAllRowsForUser: $slug failed: $e', name: 'storage');
        firstError ??= e;
      }
    }
    _bump();
    if (firstError != null) throw firstError;
  }

  /// Uploads arbitrary bytes to an object path (used for JSON cloud backups).
  ///
  /// [upsert] overwrites an object that already exists. Needed by callers that
  /// write to a DETERMINISTIC path — the Family Vault re-writes one snapshot
  /// object per shared record so that changing the disclosure mask replaces the
  /// old snapshot instead of leaving the previous, less-redacted copy sitting
  /// in the bucket still readable through its existing share row.
  Future<void> uploadBytes(
    String objectPath,
    Uint8List bytes, {
    String contentType = 'application/octet-stream',
    bool upsert = false,
  }) async {
    final session = _client.auth.currentSession;
    if (session != null &&
        (session.isExpired ||
            DateTime.now().isAfter(
              DateTime.fromMillisecondsSinceEpoch(
                (session.expiresAt ?? 0) * 1000 - 60000,
              ),
            ))) {
      try {
        await _client.auth.refreshSession();
      } catch (_) {}
    }

    final userId = _client.auth.currentUser?.id;
    if (userId == null) {
      throw const AuthException('You must be signed in to upload.');
    }
    await _client.storage
        .from(_bucket)
        .uploadBinary(
          objectPath,
          bytes,
          fileOptions: FileOptions(contentType: contentType, upsert: upsert),
        )
        .timeout(NetGuard.storage);
    developer.log('uploaded ${bytes.length}B to $objectPath', name: 'storage');
  }

  String _dateOnly(DateTime d) =>
      '${d.year.toString().padLeft(4, '0')}-'
      '${d.month.toString().padLeft(2, '0')}-'
      '${d.day.toString().padLeft(2, '0')}';
}
