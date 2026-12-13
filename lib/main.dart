import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' show PlatformDispatcher;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:geolocator/geolocator.dart';
import 'package:sqflite/sqflite.dart';
import 'package:sqflite_common_ffi_web/sqflite_ffi_web.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';
import 'package:xml/xml.dart' as xml;
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import 'map_canvas.dart';
import 'harvester_attendance.dart';
import 'harvester_collection_summary.dart';
import 'mapspace/layer_stack.dart';
import 'plot_coverage_geometry.dart';
import 'row_count_logic.dart';
import 'services/position_fusion_service.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences/shared_preferences.dart';

// =============================================================================
// ENTRY POINT
// =============================================================================

Future<void> main() async {
  runZonedGuarded<void>(
    () async {
      final binding = WidgetsFlutterBinding.ensureInitialized();
      if (kIsWeb) {
        databaseFactory = databaseFactoryFfiWeb;
      }

      final supabaseConfig = SupabaseConfig.fromEnvironment();
      debugPrint(
        '[SUPABASE] Initialization: ${supabaseConfig.isConfigured ? 'SUCCESS' : 'FAILURE'}',
      );
      debugPrint(
        '[SUPABASE] Configuration: URL present: ${supabaseConfig.hasUrl ? 'YES' : 'NO'} | API key present: ${supabaseConfig.hasAnonKey ? 'YES' : 'NO'}',
      );

      if (supabaseConfig.isConfigured) {
        try {
          await Supabase.initialize(
            url: supabaseConfig.url,
            publishableKey: supabaseConfig.anonKey,
          );
          _supabaseInitialized = true;
          debugPrint('[SUPABASE] Client initialized');
        } catch (e, st) {
          _supabaseInitialized = false;
          debugPrint('[SUPABASE] Initialization failed: $e\n$st');
        }
      } else {
        _supabaseInitialized = false;
        debugPrint(
          '[SUPABASE] Not configured. Run with SUPABASE_URL and SUPABASE_ANON_KEY dart defines.',
        );
      }

      FlutterError.onError = (FlutterErrorDetails details) {
        FlutterError.presentError(details);
        debugPrint(
          '[ERROR][FlutterError] ${details.exception}\n${details.stack ?? StackTrace.empty}',
        );
      };

      PlatformDispatcher.instance.onError = (Object error, StackTrace stack) {
        debugPrint('[ERROR][PlatformDispatcher] $error\n$stack');
        return true;
      };

      binding.addPostFrameCallback((_) {
        debugPrint('[APP] First frame drawn');
      });

      runApp(const FruitCollectionApp());
    },
    (Object error, StackTrace stack) {
      debugPrint('[ERROR][ZonedGuarded] $error\n$stack');
    },
  );
}

// =============================================================================
// COLOR PALETTE  (matches reference image)
// =============================================================================

class AppColors {
  AppColors._();

  /// Teal outer background — #4A9FA0
  static const Color teal = Color(0xFF4A9FA0);

  /// Pale cream / light-green upper card — #E7EBCF
  static const Color cream = Color(0xFFE7EBCF);

  /// Soft mid-green diagonal fill — #A8C77D
  static const Color softGreen = Color(0xFFA8C77D);

  /// Dark green buttons / text — #315F32
  static const Color darkGreen = Color(0xFF315F32);

  /// Near-black text — #111111
  static const Color nearBlack = Color(0xFF111111);

  /// Decorative circles (slightly brighter than softGreen)
  static const Color circleGreen = Color(0xFF5CB85C);
}

// =============================================================================
// SESSION / AUTH STATE
// A lightweight in-memory session that can later be backed by a real auth
// system (local PIN, biometrics, server JWT, etc.) without changing callers.
// =============================================================================

/// The two roles a user can hold in this application.
enum UserRole { logger, collector }

/// Convenience extension so any code can call `role.label` without going
/// through AppUser.
extension UserRoleLabel on UserRole {
  String get roleLabel => this == UserRole.logger ? 'Logger' : 'Collector';
}

/// Represents the currently signed-in user.
class AppUser {
  final String username;
  final UserRole role;

  const AppUser({required this.username, required this.role});

  /// Display-friendly role label — delegates to the UserRole extension.
  String get roleLabel => role.roleLabel;
}

/// Singleton session service.
///
/// Usage:
///   AppSession.instance.signIn(username, role)  — called on successful login
///   AppSession.instance.signOut()               — called on logout
///   AppSession.instance.isLoggedIn              — true while a user is active
///   AppSession.instance.currentUser             — nullable AppUser
///   AppSession.instance.currentRole             — nullable UserRole
class AppSession {
  AppSession._internal();
  static final AppSession instance = AppSession._internal();

  AppUser? _currentUser;

  /// Returns true when a user has signed in.
  bool get isLoggedIn => _currentUser != null;

  /// The currently signed-in user, or null if no session is active.
  AppUser? get currentUser => _currentUser;

  /// Shorthand for the active role; null when not logged in.
  UserRole? get currentRole => _currentUser?.role;

  /// Sign in with [username] and [role].
  /// Extend this method later to validate credentials, check a PIN store, etc.
  void signIn({required String username, required UserRole role}) {
    _currentUser = AppUser(username: username, role: role);
    debugPrint('[Session] Signed in: $username as ${role.name}');
  }

  /// Clear the current session.
  void signOut() {
    debugPrint('[Session] Signed out: ${_currentUser?.username}');
    _currentUser = null;
  }
}

// =============================================================================
// APP ROOT
// =============================================================================

class FruitCollectionApp extends StatefulWidget {
  const FruitCollectionApp({super.key});

  @override
  State<FruitCollectionApp> createState() => _FruitCollectionAppState();
}

class _FruitCollectionAppState extends State<FruitCollectionApp> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        await DatabaseService.instance.database.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            debugPrint(
              '[DB] ⏱️ Pre-warm timed out (5s); continuing without it.',
            );
            throw TimeoutException('DB pre-warm timed out');
          },
        );
        debugPrint('[DB] Database pre-warmed after first frame.');
      } catch (e, st) {
        debugPrint('[DB] WARN pre-warm failed (non-fatal): $e\n$st');
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      title: 'FFB Collection Tracker',
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: AppColors.darkGreen,
          primary: AppColors.darkGreen,
          surface: AppColors.cream,
        ),
        // Slider thumb / active track in dark green
        sliderTheme: SliderThemeData(
          activeTrackColor: AppColors.darkGreen,
          thumbColor: AppColors.darkGreen,
          overlayColor: AppColors.darkGreen.withValues(alpha: 0.12),
          inactiveTrackColor: AppColors.softGreen.withValues(alpha: 0.4),
        ),
      ),
      home: const WelcomeScreen(),
    );
  }
}

// =============================================================================
// DATA MODEL
// =============================================================================

class FruitCollection {
  final String id;
  final double latitude;
  final double longitude;
  final String fruitType; // 'FFB' | 'Loose Fruit'
  final int quantity;
  final DateTime timestamp;
  final DateTime updatedAt;
  final String? notes;

  /// Weight in kg — only relevant for Loose Fruit; null for FFB.
  final double? weightKg;

  /// True once the record has been manually synced by the user.
  final bool isSynced;

  /// Canonical local sync state. The legacy [isSynced] field is retained for
  /// the existing UI and is kept in step with this value in SQLite.
  final String syncStatus;

  // ── Plot association ─────────────────────────────────────────────────────
  // Set at logging time via automatic nearest-plot detection.
  // Null for records created before plot recognition was added.

  /// The name/ID of the plot this fruit is associated with (e.g. "IN24").
  /// Detected automatically from the GeoJSON plot layer when the fruit is logged.
  /// Null when no nearby plot was found or for legacy records.
  final String? plotName;

  /// Number of rows represented by this collection when the location moves
  /// beyond the 25 m horizontal range of the same harvester's prior entries.
  final int? rowCount;

  // ── Collector fields ────────────────────────────────────────────────────
  // These are additive — existing logger records default to isCollected=false.
  // The record is NEVER deleted when collected; only its status changes.

  /// True when a collector has marked this fruit as collected.
  /// Collected fruit is hidden from the active-loose-fruit map display.
  final bool isCollected;

  /// ISO-8601 timestamp of when the collector tapped "Collected".
  /// Null until collected; persists after sync so auditing is possible.
  final DateTime? collectedAt;

  /// Username of the collector who marked this fruit as collected.
  /// Null until collected.
  final String? collectedBy;

  /// Number of fruit bunches actually counted by the collector at pickup time.
  /// Null until collected or if the collector did not enter a count.
  final int? collectedQty;

  // ── Logger-entered fields ────────────────────────────────────────────────

  /// The harvester code entered by the logger at collection time.
  final String? harvesterCode;

  // ── Fruit status counts (entered by logger) ──────────────────────────────
  // Each field counts bunches/units in that ripeness category.
  // All default to null (not entered) so legacy records are not affected.

  /// Number of ripe fruit bunches.
  final int? ripe;

  /// Number of over-ripe fruit bunches.
  final int? overRipe;

  /// Number of rotten fruit bunches.
  final int? rotten;

  /// Number of under-ripe fruit bunches.
  final int? underRipe;

  // ── Days-on-ground tracking ──────────────────────────────────────────────

  /// The moment the logger tapped/long-pressed to pick this FFB location.
  /// Used to calculate how many days the fruit has been left at that spot.
  /// Null for records created before this field was added.
  final DateTime? locationPickedAt;

  /// Returns the number of full days elapsed since [locationPickedAt].
  /// Returns null when [locationPickedAt] is not set.
  int? get daysOnGround {
    if (locationPickedAt == null) return null;
    return DateTime.now().difference(locationPickedAt!).inDays;
  }

  const FruitCollection({
    required this.id,
    required this.latitude,
    required this.longitude,
    required this.fruitType,
    required this.quantity,
    required this.timestamp,
    DateTime? updatedAt,
    this.notes,
    this.weightKg,
    this.isSynced = false,
    String? syncStatus,
    this.plotName,
    this.rowCount,
    this.isCollected = false,
    this.collectedAt,
    this.collectedBy,
    this.collectedQty,
    this.harvesterCode,
    this.ripe,
    this.overRipe,
    this.rotten,
    this.underRipe,
    this.locationPickedAt,
  }) : updatedAt = updatedAt ?? timestamp,
       syncStatus = syncStatus ?? (isSynced ? 'synced' : 'pending');

  FruitCollection copyWith({
    DateTime? updatedAt,
    String? syncStatus,
    bool? isSynced,
    String? plotName,
    int? rowCount,
    bool? isCollected,
    DateTime? collectedAt,
    String? collectedBy,
    int? collectedQty,
    String? harvesterCode,
    int? ripe,
    int? overRipe,
    int? rotten,
    int? underRipe,
    DateTime? locationPickedAt,
  }) => FruitCollection(
    id: id,
    latitude: latitude,
    longitude: longitude,
    fruitType: fruitType,
    quantity: quantity,
    timestamp: timestamp,
    updatedAt: updatedAt ?? this.updatedAt,
    syncStatus: syncStatus ?? (isSynced == true ? 'synced' : this.syncStatus),
    notes: notes,
    weightKg: weightKg,
    isSynced: isSynced ?? this.isSynced,
    plotName: plotName ?? this.plotName,
    rowCount: rowCount ?? this.rowCount,
    isCollected: isCollected ?? this.isCollected,
    collectedAt: collectedAt ?? this.collectedAt,
    collectedBy: collectedBy ?? this.collectedBy,
    collectedQty: collectedQty ?? this.collectedQty,
    harvesterCode: harvesterCode ?? this.harvesterCode,
    ripe: ripe ?? this.ripe,
    overRipe: overRipe ?? this.overRipe,
    rotten: rotten ?? this.rotten,
    underRipe: underRipe ?? this.underRipe,
    locationPickedAt: locationPickedAt ?? this.locationPickedAt,
  );

  Map<String, dynamic> toMap() => {
    'id': id,
    'latitude': latitude,
    'longitude': longitude,
    'fruitType': fruitType,
    'quantity': quantity,
    'collectionDate': timestamp.toIso8601String(),
    'updatedAt': updatedAt.toIso8601String(),
    'notes': notes ?? '',
    'weightKg': weightKg,
    'isSynced': isSynced ? 1 : 0,
    'sync_status': syncStatus,
    'plotName': plotName,
    'rowCount': rowCount,
    'isCollected': isCollected ? 1 : 0,
    'collectedAt': collectedAt?.toIso8601String(),
    'collectedBy': collectedBy,
    'collectedQty': collectedQty,
    'harvesterCode': harvesterCode,
    'ripe': ripe,
    'overRipe': overRipe,
    'rotten': rotten,
    'underRipe': underRipe,
    'locationPickedAt': locationPickedAt?.toIso8601String(),
  };

  factory FruitCollection.fromMap(Map<String, dynamic> map) => FruitCollection(
    id: map['id'] as String,
    latitude: map['latitude'] as double,
    longitude: map['longitude'] as double,
    fruitType: map['fruitType'] as String,
    quantity: map['quantity'] as int,
    timestamp: DateTime.parse(map['collectionDate'] as String),
    updatedAt: map['updatedAt'] != null
        ? DateTime.tryParse(map['updatedAt'] as String)
        : null,
    notes: map['notes'] as String?,
    weightKg: map['weightKg'] as double?,
    isSynced: map['sync_status'] != null
        ? map['sync_status'] == 'synced'
        : (map['isSynced'] as int? ?? 0) == 1,
    syncStatus: map['sync_status'] as String?,
    plotName: map['plotName'] as String?,
    rowCount: map['rowCount'] as int?,
    isCollected: (map['isCollected'] as int? ?? 0) == 1,
    collectedAt: map['collectedAt'] != null
        ? DateTime.tryParse(map['collectedAt'] as String)
        : null,
    collectedBy: map['collectedBy'] as String?,
    collectedQty: map['collectedQty'] as int?,
    harvesterCode: map['harvesterCode'] as String?,
    ripe: map['ripe'] as int?,
    overRipe: map['overRipe'] as int?,
    rotten: map['rotten'] as int?,
    underRipe: map['underRipe'] as int?,
    locationPickedAt: map['locationPickedAt'] != null
        ? DateTime.tryParse(map['locationPickedAt'] as String)
        : null,
  );
}

// =============================================================================
// LOCAL DATABASE SERVICE  (SQLite / sqflite)
// =============================================================================

class DatabaseService {
  DatabaseService._internal();
  static final DatabaseService instance = DatabaseService._internal();

  static const String _dbName = 'ffb_collections.db';
  static const int _dbVersion = 16;
  static const String _table = 'collections';

  Database? _db;

  Future<Database> get database async {
    if (_db != null) return _db!;
    _db = await _initDatabase();
    return _db!;
  }

  Future<void> _createIndexes(Database db) async {
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_collections_date ON $_table(collectionDate DESC)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_collections_lat ON $_table(latitude)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_collections_lng ON $_table(longitude)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_collections_synced ON $_table(isSynced)',
    );
    debugPrint('[DB] Created indexes for date/lat/lng/synced');
  }

  Future<Database> _initDatabase() async {
    final dbPath = await getDatabasesPath();
    final path = p.join(dbPath, _dbName);
    debugPrint('[DB] Opening database at: $path');

    return openDatabase(
      path,
      version: _dbVersion,
      onCreate: (db, version) async {
        debugPrint('[DB] Creating table $_table (first run)');
        await db.execute('''
          CREATE TABLE $_table (
            id               TEXT    PRIMARY KEY,
            latitude         REAL    NOT NULL,
            longitude        REAL    NOT NULL,
            fruitType        TEXT    NOT NULL,
            quantity         INTEGER NOT NULL,
            collectionDate   TEXT    NOT NULL,
            updatedAt        TEXT    NOT NULL,
            notes            TEXT    NOT NULL DEFAULT '',
            weightKg         REAL,
            isSynced         INTEGER NOT NULL DEFAULT 0,
            sync_status      TEXT    NOT NULL DEFAULT 'pending',
            last_synced_at   TEXT,
            sync_error       TEXT,
            isCollected      INTEGER NOT NULL DEFAULT 0,
            collectedAt      TEXT,
            collectedBy      TEXT,
            collectedQty     INTEGER,
            plotName         TEXT,
            rowCount         INTEGER,
            harvesterCode    TEXT,
            ripe             INTEGER,
            overRipe         INTEGER,
            rotten           INTEGER,
            underRipe        INTEGER,
            locationPickedAt TEXT
          )
        ''');
        await _createIndexes(db);
        // Plot ripe-status table — created alongside the collections table.
        await db.execute('''
          CREATE TABLE IF NOT EXISTS plot_ripe (
            plotName TEXT PRIMARY KEY,
            isRipe   INTEGER NOT NULL DEFAULT 0,
            updatedAt TEXT NOT NULL
          )
        ''');
        // Road condition table — created alongside.
        await db.execute('''
          CREATE TABLE IF NOT EXISTS road_condition (
            roadId    TEXT PRIMARY KEY,
            condition TEXT NOT NULL DEFAULT 'good',
            updatedAt TEXT NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE IF NOT EXISTS plot_coverage_progress (
            activityId          TEXT    NOT NULL,
            plotId              TEXT    NOT NULL,
            completed           INTEGER NOT NULL DEFAULT 0,
            cumulativeTreeCount INTEGER NOT NULL DEFAULT 0,
            baseCumulativeTreeCount INTEGER NOT NULL DEFAULT 0,
            dailyTreeCount INTEGER NOT NULL DEFAULT 0,
            coveredHectares     REAL    NOT NULL DEFAULT 0,
            mandays             REAL    NOT NULL DEFAULT 0,
            workDate            TEXT    NOT NULL,
            coverageDirection   TEXT    NOT NULL,
            updatedAt           TEXT    NOT NULL,
            PRIMARY KEY (activityId, plotId)
          )
        ''');
      },
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          debugPrint('[DB] Migrating v1 → v2: adding weightKg column');
          await db.execute('ALTER TABLE $_table ADD COLUMN weightKg REAL');
        }
        if (oldVersion < 3) {
          debugPrint('[DB] Migrating v2 → v3: adding isSynced column');
          await db.execute(
            'ALTER TABLE $_table ADD COLUMN isSynced INTEGER NOT NULL DEFAULT 0',
          );
        }
        if (oldVersion < 4) {
          debugPrint(
            '[DB] Migrating v3 → v4: creating date/lat/lng/synced indexes',
          );
          await _createIndexes(db);
        }
        if (oldVersion < 5) {
          debugPrint(
            '[DB] Migrating v4 → v5: adding isCollected/collectedAt/collectedBy columns',
          );
          await db.execute(
            'ALTER TABLE $_table ADD COLUMN isCollected INTEGER NOT NULL DEFAULT 0',
          );
          await db.execute('ALTER TABLE $_table ADD COLUMN collectedAt TEXT');
          await db.execute('ALTER TABLE $_table ADD COLUMN collectedBy TEXT');
        }
        if (oldVersion < 6) {
          debugPrint('[DB] Migrating v5 → v6: adding plotName column');
          await db.execute('ALTER TABLE $_table ADD COLUMN plotName TEXT');
        }
        if (oldVersion < 7) {
          debugPrint(
            '[DB] Migrating v6 → v7: adding harvesterCode, fruit status counts, locationPickedAt',
          );
          await db.execute('ALTER TABLE $_table ADD COLUMN harvesterCode TEXT');
          await db.execute('ALTER TABLE $_table ADD COLUMN ripe INTEGER');
          await db.execute('ALTER TABLE $_table ADD COLUMN overRipe INTEGER');
          await db.execute('ALTER TABLE $_table ADD COLUMN rotten INTEGER');
          await db.execute('ALTER TABLE $_table ADD COLUMN underRipe INTEGER');
          await db.execute(
            'ALTER TABLE $_table ADD COLUMN locationPickedAt TEXT',
          );
        }
        if (oldVersion < 8) {
          debugPrint('[DB] Migrating v7 → v8: creating plot_ripe table');
          await db.execute('''
            CREATE TABLE IF NOT EXISTS plot_ripe (
              plotName TEXT PRIMARY KEY,
              isRipe   INTEGER NOT NULL DEFAULT 0,
              updatedAt TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
            )
          ''');
        }
        if (oldVersion < 9) {
          debugPrint('[DB] Migrating v8 → v9: adding collectedQty column');
          await db.execute(
            'ALTER TABLE $_table ADD COLUMN collectedQty INTEGER',
          );
        }
        if (oldVersion < 10) {
          debugPrint('[DB] Migrating v9 → v10: adding updatedAt column');
          await db.execute('ALTER TABLE $_table ADD COLUMN updatedAt TEXT');
          await db.execute(
            'UPDATE $_table SET updatedAt = collectionDate WHERE updatedAt IS NULL',
          );
          await db.execute('ALTER TABLE plot_ripe ADD COLUMN updatedAt TEXT');
          await db.execute(
            'UPDATE plot_ripe SET updatedAt = CURRENT_TIMESTAMP WHERE updatedAt IS NULL',
          );
        }
        if (oldVersion < 11) {
          debugPrint('[DB] Migrating v10 → v11: adding sync_status column');
          await db.execute(
            "ALTER TABLE $_table ADD COLUMN sync_status TEXT NOT NULL DEFAULT 'pending'",
          );
          await db.execute('''
            UPDATE $_table
            SET sync_status = CASE WHEN isSynced = 1 THEN 'synced' ELSE 'pending' END
          ''');
        }
        if (oldVersion < 12) {
          debugPrint('[DB] Migrating v11 → v12: adding sync metadata');
          await db.execute(
            'ALTER TABLE $_table ADD COLUMN last_synced_at TEXT',
          );
          await db.execute('ALTER TABLE $_table ADD COLUMN sync_error TEXT');
        }
        if (oldVersion < 13) {
          debugPrint('[DB] Migrating v12 → v13: creating road_condition table');
          await db.execute('''
            CREATE TABLE IF NOT EXISTS road_condition (
              roadId    TEXT PRIMARY KEY,
              condition TEXT NOT NULL DEFAULT 'good',
              updatedAt TEXT NOT NULL
            )
          ''');
        }
        if (oldVersion < 14) {
          debugPrint(
            '[DB] Migrating v13 → v14: creating plot_coverage_progress table',
          );
          await db.execute('''
            CREATE TABLE IF NOT EXISTS plot_coverage_progress (
              activityId          TEXT    NOT NULL,
              plotId              TEXT    NOT NULL,
              completed           INTEGER NOT NULL DEFAULT 0,
              cumulativeTreeCount INTEGER NOT NULL DEFAULT 0,
              coveredHectares     REAL    NOT NULL DEFAULT 0,
              mandays             REAL    NOT NULL DEFAULT 0,
              workDate            TEXT    NOT NULL,
              coverageDirection   TEXT    NOT NULL,
              updatedAt           TEXT    NOT NULL,
              PRIMARY KEY (activityId, plotId)
            )
          ''');
        }
        if (oldVersion < 15) {
          debugPrint(
            '[DB] Migrating v14 → v15: adding rowCount to collections',
          );
          await db.execute('ALTER TABLE $_table ADD COLUMN rowCount INTEGER');
        }
        if (oldVersion < 16) {
          debugPrint(
            '[DB] Migrating v15 → v16: adding daily harvesting entry columns',
          );
          await db.execute(
            'ALTER TABLE plot_coverage_progress ADD COLUMN baseCumulativeTreeCount INTEGER NOT NULL DEFAULT 0',
          );
          await db.execute(
            'ALTER TABLE plot_coverage_progress ADD COLUMN dailyTreeCount INTEGER NOT NULL DEFAULT 0',
          );
          await db.execute(
            'UPDATE plot_coverage_progress SET dailyTreeCount = cumulativeTreeCount',
          );
        }
      },
    );
  }

  Future<bool> insertCollection(FruitCollection collection) async {
    try {
      final db = await database;
      await db.insert(
        _table,
        collection.toMap(),
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      debugPrint('[DB] Inserted collection ${collection.id}');
      return true;
    } catch (e, st) {
      debugPrint('[DB] ERROR inserting collection: $e\n$st');
      return false;
    }
  }

  /// Load most-recent collections up to [limit]. Use for default UI loads.
  /// Avoids loading the entire table into memory when datasets grow large.
  Future<List<FruitCollection>> getRecentCollections({int limit = 500}) async {
    try {
      final db = await database;
      final rows = await db.query(
        _table,
        orderBy: 'collectionDate DESC',
        limit: limit,
      );
      debugPrint(
        '[DB] getRecentCollections loaded ${rows.length} rows (limit=$limit)',
      );
      return rows.map(FruitCollection.fromMap).toList();
    } catch (e, st) {
      debugPrint('[DB] ERROR loading recent collections: $e\n$st');
      return [];
    }
  }

  /// Load ALL collections. Reserved for Sync-All / export flows, NOT default UI.
  /// This intentionally exists separately but callers should prefer getRecentCollections.
  Future<List<FruitCollection>> getAllCollections() async {
    try {
      final db = await database;
      final rows = await db.query(_table, orderBy: 'collectionDate DESC');
      debugPrint(
        '[DB] getAllCollections loaded ${rows.length} rows (FULL TABLE — use for sync/export only)',
      );
      return rows.map(FruitCollection.fromMap).toList();
    } catch (e, st) {
      debugPrint('[DB] ERROR loading collections: $e\n$st');
      return [];
    }
  }

  Future<List<FruitCollection>> getUnsyncedCollections() async {
    try {
      final db = await database;
      final rows = await db.query(
        _table,
        where: "sync_status = 'pending' OR isSynced = 0",
        orderBy: 'updatedAt ASC',
      );
      return rows.map(FruitCollection.fromMap).toList();
    } catch (e, st) {
      debugPrint('[DB] ERROR loading unsynced collections: $e\n$st');
      return [];
    }
  }

  Future<FruitCollection?> getCollection(String id) async {
    try {
      final db = await database;
      final rows = await db.query(_table, where: 'id = ?', whereArgs: [id]);
      return rows.isEmpty ? null : FruitCollection.fromMap(rows.first);
    } catch (e, st) {
      debugPrint('[DB] ERROR loading collection $id: $e\n$st');
      return null;
    }
  }

  Future<bool> upsertRemoteCollection(FruitCollection remote) async {
    try {
      final local = await getCollection(remote.id);
      if (local != null && !remote.updatedAt.isAfter(local.updatedAt)) {
        return true;
      }
      final db = await database;
      await db.insert(_table, {
        ...remote.toMap(),
        'isSynced': 1,
        'sync_status': 'synced',
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      return true;
    } catch (e, st) {
      debugPrint('[DB] ERROR merging remote collection: $e\n$st');
      return false;
    }
  }

  /// Bulk-upsert a list of remote collections in a single SQLite transaction.
  ///
  /// Replaces the previous N+1 pattern (one SELECT + one INSERT per record)
  /// with:
  ///   1. One SELECT to fetch all existing updatedAt timestamps by id.
  ///   2. In-memory comparison — skip records that are not newer than local.
  ///   3. One transaction wrapping all winning INSERTs.
  ///
  /// This reduces O(N) round-trips to O(1) reads + O(1) transaction.
  Future<void> upsertRemoteCollections(List<FruitCollection> remotes) async {
    if (remotes.isEmpty) return;
    try {
      final db = await database;

      // Load existing updatedAt timestamps in one query — only the two
      // columns needed for the staleness check, no SELECT *.
      final existing = await db.query(_table, columns: ['id', 'updatedAt']);
      final localUpdatedAt = <String, DateTime>{};
      for (final row in existing) {
        final id = row['id'] as String;
        final ts = row['updatedAt'] as String?;
        if (ts != null) {
          final dt = DateTime.tryParse(ts);
          if (dt != null) localUpdatedAt[id] = dt;
        }
      }

      // Filter to only records that are genuinely newer than local.
      final toWrite = remotes.where((r) {
        final local = localUpdatedAt[r.id];
        return local == null || r.updatedAt.isAfter(local);
      }).toList();

      if (toWrite.isEmpty) {
        debugPrint(
          '[DB] upsertRemoteCollections: all ${remotes.length} records up-to-date, nothing to write',
        );
        return;
      }

      // Batch-insert all winning records in one transaction.
      await db.transaction((txn) async {
        for (final r in toWrite) {
          await txn.insert(_table, {
            ...r.toMap(),
            'isSynced': 1,
            'sync_status': 'synced',
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
      });
      debugPrint(
        '[DB] upsertRemoteCollections: wrote ${toWrite.length}/${remotes.length} records in one transaction',
      );
    } catch (e, st) {
      debugPrint('[DB] ERROR in upsertRemoteCollections: $e\n$st');
    }
  }

  /// Count total records without loading every row.
  Future<int> getCollectionCount() async {
    try {
      final db = await database;
      final result = await db.rawQuery('SELECT COUNT(*) AS c FROM $_table');
      final count = Sqflite.firstIntValue(result) ?? 0;
      debugPrint('[DB] Collection count: $count');
      return count;
    } catch (e, st) {
      debugPrint('[DB] ERROR counting collections: $e\n$st');
      return 0;
    }
  }

  Future<bool> deleteCollection(String id) async {
    try {
      final db = await database;
      await db.delete(_table, where: 'id = ?', whereArgs: [id]);
      debugPrint('[DB] Deleted collection $id');
      return true;
    } catch (e, st) {
      debugPrint('[DB] ERROR deleting collection: $e\n$st');
      return false;
    }
  }

  /// Mark a collection as synced.
  Future<bool> markSynced(String id) async {
    return markSyncSucceeded(id);
  }

  Future<bool> markSyncSucceeded(String id) async {
    try {
      final db = await database;
      await db.update(
        _table,
        {
          'isSynced': 1,
          'sync_status': 'synced',
          'last_synced_at': DateTime.now().toUtc().toIso8601String(),
          'sync_error': null,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      debugPrint('[DB] Marked synced: $id');
      return true;
    } catch (e, st) {
      debugPrint('[DB] ERROR marking synced: $e\n$st');
      return false;
    }
  }

  Future<bool> markSyncFailed(String id, Object error) async {
    try {
      final db = await database;
      await db.update(
        _table,
        {
          'isSynced': 0,
          'sync_status': 'failed',
          'sync_error': error.toString(),
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      return true;
    } catch (e, st) {
      debugPrint('[DB] ERROR recording sync failure: $e\n$st');
      return false;
    }
  }

  /// Mark a fruit record as collected by [collectorUsername] at [collectedAt].
  ///
  /// This operation is idempotent: if the record is already marked collected
  /// (isCollected == 1) this call is a no-op and returns true.  This prevents
  /// a repeated sync from toggling the status back or creating duplicates.
  ///
  /// The underlying record is NEVER deleted — only its status fields change.
  Future<bool> markCollected(
    String id, {
    required String collectorUsername,
    required DateTime collectedAt,
    int? collectedQty,
  }) async {
    try {
      final db = await database;
      // Idempotency check: if already collected, skip the UPDATE.
      final existing = await db.query(
        _table,
        columns: ['isCollected'],
        where: 'id = ?',
        whereArgs: [id],
      );
      if (existing.isNotEmpty &&
          (existing.first['isCollected'] as int? ?? 0) == 1) {
        debugPrint('[DB] markCollected: $id already collected — no-op');
        return true;
      }
      await db.update(
        _table,
        {
          'isSynced': 0,
          'sync_status': 'pending',
          'sync_error': null,
          'isCollected': 1,
          'collectedAt': collectedAt.toIso8601String(),
          'collectedBy': collectorUsername,
          'updatedAt': collectedAt.toIso8601String(),
          if (collectedQty != null) 'collectedQty': collectedQty,
        },
        where: 'id = ?',
        whereArgs: [id],
      );
      debugPrint('[DB] Marked collected: $id by $collectorUsername');
      return true;
    } catch (e, st) {
      debugPrint('[DB] ERROR marking collected: $e\n$st');
      return false;
    }
  }
}

// =============================================================================
// PLOT RIPE SERVICE
// =============================================================================
//
// Persists a per-plot "ripe" flag keyed by plot name.
// Uses the same SQLite database file as DatabaseService so no extra dependency
// is required.  The flag is stored in a separate 'plot_ripe' table so existing
// plot geometry and collection data are never touched.

class PlotRipeService {
  PlotRipeService._();
  static final PlotRipeService instance = PlotRipeService._();

  static const String _ripeTable = 'plot_ripe';

  // Shares the same database instance as DatabaseService.
  Future<Database> get _db => DatabaseService.instance.database;

  // ── Public API ─────────────────────────────────────────────────────────

  /// Returns the set of plot names that are currently marked ripe.
  Future<Set<String>> getRipeNames() async {
    try {
      final db = await _db;
      final rows = await db.query(
        _ripeTable,
        columns: ['plotName'],
        where: 'isRipe = 1',
      );
      return rows.map((r) => r['plotName'] as String).toSet();
    } catch (e) {
      debugPrint('[PlotRipe] ERROR loading ripe names: $e');
      return {};
    }
  }

  /// Mark [plotName] as ripe (or un-ripe if [ripe] is false).
  Future<void> setRipe(String plotName, {bool ripe = true}) async {
    try {
      final db = await _db;
      await db.insert(_ripeTable, {
        'plotName': plotName,
        'isRipe': ripe ? 1 : 0,
        'updatedAt': DateTime.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      debugPrint('[PlotRipe] setRipe($plotName, $ripe)');
    } catch (e) {
      debugPrint('[PlotRipe] ERROR setting ripe: $e');
    }
  }
}

// =============================================================================
// PLOT COVERAGE SERVICE
// =============================================================================

class PlotCoverageProgress {
  final String activityId;
  final String plotId;
  final bool completed;
  final int cumulativeTreeCount;
  final int baseCumulativeTreeCount;
  final int dailyTreeCount;
  final double coveredHectares;
  final double mandays;
  final DateTime workDate;
  final CoverageDirection coverageDirection;
  final DateTime updatedAt;

  const PlotCoverageProgress({
    required this.activityId,
    required this.plotId,
    required this.completed,
    required this.cumulativeTreeCount,
    required this.baseCumulativeTreeCount,
    required this.dailyTreeCount,
    required this.coveredHectares,
    required this.mandays,
    required this.workDate,
    required this.coverageDirection,
    required this.updatedAt,
  });

  Map<String, Object> toMap() => {
    'activityId': activityId,
    'plotId': plotId,
    'completed': completed ? 1 : 0,
    'cumulativeTreeCount': cumulativeTreeCount,
    'baseCumulativeTreeCount': baseCumulativeTreeCount,
    'dailyTreeCount': dailyTreeCount,
    'coveredHectares': coveredHectares,
    'mandays': mandays,
    'workDate': workDate.toIso8601String(),
    'coverageDirection': coverageDirection.name,
    'updatedAt': updatedAt.toIso8601String(),
  };

  factory PlotCoverageProgress.fromMap(Map<String, Object?> map) {
    final workDate = DateTime.tryParse(map['workDate'] as String? ?? '');
    final updatedAt = DateTime.tryParse(map['updatedAt'] as String? ?? '');
    if (workDate == null || updatedAt == null) {
      throw const FormatException('Invalid plot coverage timestamp');
    }
    return PlotCoverageProgress(
      activityId: map['activityId'] as String,
      plotId: map['plotId'] as String,
      completed: (map['completed'] as int) == 1,
      cumulativeTreeCount: map['cumulativeTreeCount'] as int,
      baseCumulativeTreeCount: (map['baseCumulativeTreeCount'] as int?) ?? 0,
      dailyTreeCount: (map['dailyTreeCount'] as int?) ?? 0,
      coveredHectares: (map['coveredHectares'] as num).toDouble(),
      mandays: (map['mandays'] as num).toDouble(),
      workDate: workDate,
      coverageDirection: CoverageDirection.fromName(
        map['coverageDirection'] as String?,
      ),
      updatedAt: updatedAt,
    );
  }
}

class PlotCoverageService {
  PlotCoverageService._();
  static final PlotCoverageService instance = PlotCoverageService._();

  static const String _table = 'plot_coverage_progress';

  Future<Database> get _db => DatabaseService.instance.database;

  Future<Map<String, PlotCoverageProgress>> getForActivity(
    String activityId,
  ) async {
    final db = await _db;
    final rows = await db.query(
      _table,
      where: 'activityId = ?',
      whereArgs: [activityId],
    );
    return {
      for (final row in rows)
        (row['plotId'] as String): PlotCoverageProgress.fromMap(row),
    };
  }

  Future<void> save(PlotCoverageProgress progress) async {
    final db = await _db;
    await db.insert(
      _table,
      progress.toMap(),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }
}

// =============================================================================
// ROAD CONDITION SERVICE
// =============================================================================
//
// Persists a per-road condition ('good', 'poor', 'critical') keyed by road id
// (the Placemark name from the KML, e.g. 'JN19').
// Stored in the 'road_condition' table created in DB migration v13.
// Pattern mirrors PlotRipeService exactly.

/// The three possible road conditions.
enum RoadCondition {
  good,
  poor,
  critical;

  String get label => switch (this) {
    RoadCondition.good => 'Good',
    RoadCondition.poor => 'Poor',
    RoadCondition.critical => 'Critical',
  };

  /// The map stroke color for this condition.
  Color get strokeColor => switch (this) {
    RoadCondition.good => const Color(0xCCB07A3A), // earthy brown (default)
    RoadCondition.poor => const Color(0xCCFFFF00), // bright yellow
    RoadCondition.critical => const Color(0xCCFF0000), // bright red
  };

  /// Semi-transparent halo drawn beneath the stroke for visual emphasis.
  /// Null for good roads (no buffer rendered).
  Color? get bufferColor => switch (this) {
    RoadCondition.good => null,
    RoadCondition.poor => const Color(
      0xFFFFFF00,
    ).withValues(alpha: 0.30), // yellow glow
    RoadCondition.critical => const Color(
      0xFFFF0000,
    ).withValues(alpha: 0.30), // red glow
  };

  static RoadCondition fromString(String? s) => switch (s) {
    'poor' => RoadCondition.poor,
    'critical' => RoadCondition.critical,
    _ => RoadCondition.good,
  };
}

class RoadConditionService {
  RoadConditionService._();
  static final RoadConditionService instance = RoadConditionService._();

  static const String _table = 'road_condition';

  Future<Database> get _db => DatabaseService.instance.database;

  // ── Public API ─────────────────────────────────────────────────────────

  /// Returns all stored road conditions as a map of roadId → condition string.
  /// Roads not present in the map are implicitly 'good'.
  Future<Map<String, String>> getAllConditions() async {
    try {
      final db = await _db;
      final rows = await db.query(_table, columns: ['roadId', 'condition']);
      return {
        for (final r in rows) r['roadId'] as String: r['condition'] as String,
      };
    } catch (e) {
      debugPrint('[RoadCondition] ERROR loading conditions: $e');
      return {};
    }
  }

  /// Persist [condition] for [roadId].  Inserts or replaces the existing row.
  Future<void> setCondition(String roadId, RoadCondition condition) async {
    try {
      final db = await _db;
      await db.insert(_table, {
        'roadId': roadId,
        'condition': condition.name, // 'good' | 'poor' | 'critical'
        'updatedAt': DateTime.now().toIso8601String(),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
      debugPrint('[RoadCondition] setCondition($roadId, ${condition.name})');
    } catch (e) {
      debugPrint('[RoadCondition] ERROR setting condition: $e');
    }
  }
}

// =============================================================================
// SUPABASE SYNCHRONIZATION
// =============================================================================

bool _supabaseInitialized = false;

class SupabaseConfig {
  const SupabaseConfig({required this.url, required this.anonKey});

  final String url;
  final String anonKey;

  static SupabaseConfig fromEnvironment() {
    const url = String.fromEnvironment(
      'SUPABASE_URL',
      defaultValue: 'https://vxvwtnghvcnkqvndhrsa.supabase.co',
    );
    const anonKey = String.fromEnvironment(
      'SUPABASE_ANON_KEY',
      defaultValue:
          'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJpc3MiOiJzdXBhYmFzZSIsInJlZiI6InZ4dnd0bmdodmNua3F2bmRocnNhIiwicm9sZSI6ImFub24iLCJpYXQiOjE3OTAwNjc1NTAsImV4cCI6MjEwNTY0MzU1MH0.OPKki21oGQI4b9RO1vBsAMeBuHEQDxd7CUHIooZTYV8',
    );
    return SupabaseConfig(url: url.trim(), anonKey: anonKey.trim());
  }

  bool get hasUrl => url.isNotEmpty;
  bool get hasAnonKey => anonKey.isNotEmpty;
  bool get isConfigured => hasUrl && hasAnonKey;
}

class SyncFailureStatus {
  const SyncFailureStatus({
    required this.category,
    required this.retryAllowed,
    required this.statusCode,
  });

  final String category;
  final bool retryAllowed;
  final int? statusCode;
}

class SyncFailureClassifier {
  const SyncFailureClassifier._();

  static SyncFailureStatus classify(Object error) {
    final statusCode = _statusCodeFor(error);
    final message = _messageFor(error).toLowerCase();

    if (statusCode == 401 ||
        message.contains('invalid api key') ||
        message.contains('unauthorized') ||
        message.contains('api key')) {
      return const SyncFailureStatus(
        category: 'authentication',
        retryAllowed: false,
        statusCode: 401,
      );
    }

    if (message.contains('timeout') ||
        message.contains('socket') ||
        message.contains('network') ||
        message.contains('connection')) {
      return SyncFailureStatus(
        category: 'network',
        retryAllowed: true,
        statusCode: statusCode,
      );
    }

    return SyncFailureStatus(
      category: 'unknown',
      retryAllowed: false,
      statusCode: statusCode,
    );
  }

  static bool isAuthFailure(Object error) =>
      classify(error).category == 'authentication';

  static String _messageFor(Object error) {
    if (error is PostgrestException) {
      return error.message;
    }
    return error.toString();
  }

  static int? _statusCodeFor(Object error) {
    if (error is PostgrestException) {
      final rawCode = error.code;
      if (rawCode == null || rawCode.isEmpty) return null;
      return int.tryParse(rawCode);
    }
    return null;
  }
}

class SyncSummary {
  final int succeeded;
  final int failed;
  final String? error;

  const SyncSummary({
    required this.succeeded,
    required this.failed,
    this.error,
  });

  bool get isSuccessful => failed == 0 && error == null;
}

class SupabaseSyncService {
  SupabaseSyncService._();
  static final SupabaseSyncService instance = SupabaseSyncService._();

  bool _syncInProgress = false;
  static bool _authFailureSuppressed = false;

  bool get isAvailable => _supabaseInitialized && !_authFailureSuppressed;

  bool get hasAuthFailure => _authFailureSuppressed;

  static void suppressAuthFailure() {
    _authFailureSuppressed = true;
  }

  SupabaseClient? get _client =>
      _supabaseInitialized ? Supabase.instance.client : null;

  Future<SyncSummary> uploadPendingCollections() async {
    if (_authFailureSuppressed) {
      return const SyncSummary(
        succeeded: 0,
        failed: 1,
        error:
            'Supabase authentication/configuration failed; retry disabled for this session.',
      );
    }
    if (_syncInProgress) {
      return const SyncSummary(
        succeeded: 0,
        failed: 0,
        error: 'Sync already in progress',
      );
    }
    final client = _client;
    if (client == null) {
      return const SyncSummary(
        succeeded: 0,
        failed: 0,
        error: 'Supabase is not configured',
      );
    }

    final connectivity = await Connectivity().checkConnectivity();
    if (connectivity.every((result) => result == ConnectivityResult.none)) {
      return const SyncSummary(
        succeeded: 0,
        failed: 0,
        error: 'No internet connection',
      );
    }

    _syncInProgress = true;
    try {
      final upload = await uploadUnsyncedCollections(client);
      return SyncSummary(
        succeeded: upload.succeeded,
        failed: upload.failed,
        error: upload.failed == 0
            ? null
            : 'Some fruit collections failed to upload',
      );
    } catch (e, st) {
      final failure = SyncFailureClassifier.classify(e);
      if (failure.category == 'authentication') {
        suppressAuthFailure();
        debugPrint(
          '[SUPABASE] Authentication failure classified: status=${failure.statusCode ?? 'n/a'} retryAllowed=${failure.retryAllowed ? 'YES' : 'NO'}',
        );
      }
      debugPrint('[SUPABASE] Sync failed: $e\n$st');
      return SyncSummary(succeeded: 0, failed: 1, error: e.toString());
    } finally {
      _syncInProgress = false;
    }
  }

  Future<SyncSummary> refreshMapData() async {
    if (_authFailureSuppressed) {
      return const SyncSummary(
        succeeded: 0,
        failed: 1,
        error:
            'Supabase authentication/configuration failed; retry disabled for this session.',
      );
    }
    if (_syncInProgress) {
      return const SyncSummary(
        succeeded: 0,
        failed: 0,
        error: 'Sync already in progress',
      );
    }
    final client = _client;
    if (client == null) {
      return const SyncSummary(
        succeeded: 0,
        failed: 0,
        error: 'Supabase is not configured',
      );
    }

    final connectivity = await Connectivity().checkConnectivity();
    if (connectivity.every((result) => result == ConnectivityResult.none)) {
      return const SyncSummary(
        succeeded: 0,
        failed: 0,
        error: 'No internet connection',
      );
    }

    _syncInProgress = true;
    try {
      final collectionsOk = await downloadCollections(client);
      final plotsOk = await syncPlotRipeStatuses(client, uploadLocal: false);
      final roadsOk = await syncRoadConditions(client, uploadLocal: false);
      final failed =
          (collectionsOk ? 0 : 1) + (plotsOk ? 0 : 1) + (roadsOk ? 0 : 1);
      return SyncSummary(
        succeeded: 0,
        failed: failed,
        error: failed == 0 ? null : 'Some map data could not be refreshed',
      );
    } catch (e, st) {
      final failure = SyncFailureClassifier.classify(e);
      if (failure.category == 'authentication') {
        suppressAuthFailure();
        debugPrint(
          '[SUPABASE] Authentication failure classified: status=${failure.statusCode ?? 'n/a'} retryAllowed=${failure.retryAllowed ? 'YES' : 'NO'}',
        );
      }
      debugPrint('[SUPABASE] Map data refresh failed: $e\n$st');
      return SyncSummary(succeeded: 0, failed: 1, error: e.toString());
    } finally {
      _syncInProgress = false;
    }
  }

  Future<bool> uploadCollection(FruitCollection collection) async {
    final client = _client;
    if (client == null) return false;
    try {
      await _uploadCollection(client, collection);
      return await DatabaseService.instance.markSyncSucceeded(collection.id);
    } catch (e, st) {
      debugPrint('[SUPABASE] Upload ${collection.id} failed: $e\n$st');
      await DatabaseService.instance.markSyncFailed(collection.id, e);
      return false;
    }
  }

  Future<SyncSummary> uploadUnsyncedCollections(SupabaseClient client) async {
    final pending = await DatabaseService.instance.getUnsyncedCollections();
    var succeeded = 0;
    var failed = 0;

    for (var start = 0; start < pending.length; start += 50) {
      final end = math.min(start + 50, pending.length);
      final batch = pending.sublist(start, end);
      for (final collection in batch) {
        try {
          await _uploadCollection(client, collection);
          await DatabaseService.instance.markSyncSucceeded(collection.id);
          succeeded++;
        } catch (e, st) {
          final failure = SyncFailureClassifier.classify(e);
          failed++;
          await DatabaseService.instance.markSyncFailed(collection.id, e);
          if (failure.category == 'authentication') {
            suppressAuthFailure();
            debugPrint(
              '[SUPABASE] collections upload auth failure: status=${failure.statusCode ?? 'n/a'} retryAllowed=${failure.retryAllowed ? 'YES' : 'NO'}',
            );
            break;
          }
          debugPrint('[SUPABASE] Upload ${collection.id} failed: $e\n$st');
        }
      }
    }
    return SyncSummary(succeeded: succeeded, failed: failed);
  }

  Future<void> _uploadCollection(
    SupabaseClient client,
    FruitCollection collection,
  ) async {
    final fruitTypeCode = collection.fruitType == 'Loose Fruit'
        ? 'LOOSE_FRUIT'
        : collection.fruitType;
    final fruitType = await _upsertReference(client, 'fruit_types', 'code', {
      'code': fruitTypeCode,
      'display_name': collection.fruitType,
    });

    int? plotId;
    if (collection.plotName?.trim().isNotEmpty == true) {
      final plot = await _upsertReference(client, 'plots', 'plot_code', {
        'plot_code': collection.plotName!.trim(),
        'field_name': collection.plotName!.trim(),
      });
      plotId = _asInt(plot['plot_id']);
    }

    int? harvesterId;
    if (collection.harvesterCode?.trim().isNotEmpty == true) {
      final harvester =
          await _upsertReference(client, 'harvesters', 'harvester_code', {
            'harvester_code': collection.harvesterCode!.trim(),
            'display_name': collection.harvesterCode!.trim(),
          });
      harvesterId = _asInt(harvester['harvester_id']);
    }

    await client.from('collection_records').upsert({
      'collection_id': collection.id,
      'fruit_type_id': _asInt(fruitType['fruit_type_id']),
      'plot_id': plotId,
      'harvester_id': harvesterId,
      'latitude': collection.latitude,
      'longitude': collection.longitude,
      'quantity': collection.quantity,
      'weight_kg': collection.weightKg,
      'recorded_at': collection.timestamp.toUtc().toIso8601String(),
      'location_picked_at': collection.locationPickedAt
          ?.toUtc()
          .toIso8601String(),
      'notes': collection.notes,
      'ripe_qty': collection.ripe,
      'over_ripe_qty': collection.overRipe,
      'rotten_qty': collection.rotten,
      'under_ripe_qty': collection.underRipe,
      'updated_at': collection.updatedAt.toUtc().toIso8601String(),
    }, onConflict: 'collection_id');

    if (collection.isCollected &&
        collection.collectedBy?.trim().isNotEmpty == true) {
      final collector =
          await _upsertReference(client, 'collectors', 'collector_code', {
            'collector_code': collection.collectedBy!.trim(),
            'display_name': collection.collectedBy!.trim(),
          });
      await client.from('collection_pickups').upsert({
        'pickup_id': 'pickup_${collection.id}',
        'collection_id': collection.id,
        'collector_id': _asInt(collector['collector_id']),
        'collected_at': (collection.collectedAt ?? collection.updatedAt)
            .toUtc()
            .toIso8601String(),
        'collected_qty': collection.collectedQty,
        'updated_at': collection.updatedAt.toUtc().toIso8601String(),
      }, onConflict: 'collection_id');
    }
  }

  Future<Map<String, dynamic>> _upsertReference(
    SupabaseClient client,
    String table,
    String conflictColumn,
    Map<String, dynamic> values,
  ) async {
    final rows = await client
        .from(table)
        .upsert(values, onConflict: conflictColumn)
        .select();
    if (rows.isEmpty) throw StateError('Supabase returned no $table row');
    return Map<String, dynamic>.from(rows.first as Map);
  }

  Future<bool> downloadCollections(SupabaseClient client) async {
    try {
      // Fetch all 6 reference tables in parallel — reduces round-trip latency
      // from 6× sequential network calls to 1× parallel wait.
      final results = await Future.wait([
        client.from('collection_records').select(),
        client.from('fruit_types').select(),
        client.from('plots').select(),
        client.from('harvesters').select(),
        client.from('collectors').select(),
        client.from('collection_pickups').select(),
      ]);

      final records = results[0];
      final fruitTypes = results[1];
      final plots = results[2];
      final harvesters = results[3];
      final collectors = results[4];
      final pickups = results[5];

      final typesById = _indexById(fruitTypes, 'fruit_type_id');
      final plotsById = _indexById(plots, 'plot_id');
      final harvestersById = _indexById(harvesters, 'harvester_id');
      final collectorsById = _indexById(collectors, 'collector_id');
      final pickupsByCollection = <String, Map<String, dynamic>>{};
      for (final row in pickups) {
        final map = Map<String, dynamic>.from(row as Map);
        pickupsByCollection[map['collection_id'].toString()] = map;
      }

      // Build the full list of FruitCollection objects in memory first,
      // then hand the entire list to upsertRemoteCollections which writes
      // them all in a single SQLite transaction.
      final collections = <FruitCollection>[];
      for (final row in records) {
        final record = Map<String, dynamic>.from(row as Map);
        final type = _lookupById(typesById, record['fruit_type_id']);
        final plot = _lookupById(plotsById, record['plot_id']);
        final harvester = _lookupById(harvestersById, record['harvester_id']);
        final pickup = pickupsByCollection[record['collection_id'].toString()];
        final collector = pickup == null
            ? null
            : _lookupById(collectorsById, pickup['collector_id']);

        collections.add(
          FruitCollection(
            id: record['collection_id'].toString(),
            latitude: _asDouble(record['latitude']),
            longitude: _asDouble(record['longitude']),
            fruitType: type?['code'] == 'LOOSE_FRUIT'
                ? 'Loose Fruit'
                : (type?['code']?.toString() ?? 'FFB'),
            quantity: _asInt(record['quantity']),
            timestamp: DateTime.parse(
              record['recorded_at'].toString(),
            ).toLocal(),
            updatedAt: DateTime.parse(
              record['updated_at'].toString(),
            ).toLocal(),
            notes: record['notes'] as String?,
            weightKg: _asNullableDouble(record['weight_kg']),
            isSynced: true,
            plotName: plot?['plot_code']?.toString(),
            isCollected: pickup != null,
            collectedAt: pickup == null
                ? null
                : DateTime.parse(pickup['collected_at'].toString()).toLocal(),
            collectedBy: collector?['collector_code']?.toString(),
            collectedQty: pickup == null
                ? null
                : _asNullableInt(pickup['collected_qty']),
            harvesterCode: harvester?['harvester_code']?.toString(),
            ripe: _asNullableInt(record['ripe_qty']),
            overRipe: _asNullableInt(record['over_ripe_qty']),
            rotten: _asNullableInt(record['rotten_qty']),
            underRipe: _asNullableInt(record['under_ripe_qty']),
            locationPickedAt: record['location_picked_at'] == null
                ? null
                : DateTime.parse(
                    record['location_picked_at'].toString(),
                  ).toLocal(),
          ),
        );
      }

      // Single bulk transaction — O(1) SQLite round-trips instead of O(N).
      await DatabaseService.instance.upsertRemoteCollections(collections);
      return true;
    } catch (e, st) {
      final failure = SyncFailureClassifier.classify(e);
      if (failure.category == 'authentication') {
        suppressAuthFailure();
        debugPrint(
          '[SUPABASE] collections download auth failure: status=${failure.statusCode ?? 'n/a'} retryAllowed=${failure.retryAllowed ? 'YES' : 'NO'}',
        );
      } else {
        debugPrint('[SUPABASE] Download failed: $e\n$st');
      }
      return false;
    }
  }

  Future<bool> syncPlotRipeStatuses(
    SupabaseClient client, {
    bool uploadLocal = true,
  }) async {
    try {
      final db = await DatabaseService.instance.database;
      // Load all local rows once into a map — no per-row queries later.
      final localRows = await db.query('plot_ripe');
      final localByPlotName = <String, Map<String, Object?>>{
        for (final r in localRows) (r['plotName'] as String): r,
      };

      if (uploadLocal) {
        for (final row in localRows) {
          final plotName = row['plotName'] as String;
          final plot = await _upsertReference(client, 'plots', 'plot_code', {
            'plot_code': plotName,
            'field_name': plotName,
          });
          await client.from('plot_ripe_status').upsert({
            'plot_id': _asInt(plot['plot_id']),
            'is_ripe': (row['isRipe'] as int? ?? 0) == 1,
            'updated_at': row['updatedAt'],
          }, onConflict: 'plot_id');
        }
      }

      // Fetch remote rows; resolve plot names via the plots lookup table.
      final results = await Future.wait([
        client.from('plot_ripe_status').select(),
        client.from('plots').select(),
      ]);
      final remote = results[0];
      final plots = results[1];
      final plotsById = _indexById(plots, 'plot_id');

      // Build list of rows that are genuinely newer than local — in-memory,
      // no per-row DB query.
      final toWrite = <Map<String, dynamic>>[];
      for (final raw in remote) {
        final row = Map<String, dynamic>.from(raw as Map);
        final plotName = plotsById[_asInt(row['plot_id'])]?['plot_code']
            ?.toString();
        if (plotName == null) continue;
        final remoteAt = DateTime.parse(row['updated_at'].toString());
        final localRow = localByPlotName[plotName];
        final localAt = localRow == null || localRow['updatedAt'] == null
            ? null
            : DateTime.tryParse(localRow['updatedAt'].toString());
        if (localAt != null && !remoteAt.isAfter(localAt)) continue;
        toWrite.add({
          'plotName': plotName,
          'isRipe': row['is_ripe'] == true ? 1 : 0,
          'updatedAt': remoteAt.toLocal().toIso8601String(),
        });
      }

      // Batch-insert all winning rows in one transaction.
      if (toWrite.isNotEmpty) {
        await db.transaction((txn) async {
          for (final row in toWrite) {
            await txn.insert(
              'plot_ripe',
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        });
        debugPrint(
          '[SUPABASE] syncPlotRipeStatuses: wrote ${toWrite.length} rows in one transaction',
        );
      }
      return true;
    } catch (e, st) {
      final failure = SyncFailureClassifier.classify(e);
      if (failure.category == 'authentication') {
        suppressAuthFailure();
        debugPrint(
          '[SUPABASE] plot status auth failure: status=${failure.statusCode ?? 'n/a'} retryAllowed=${failure.retryAllowed ? 'YES' : 'NO'}',
        );
      } else {
        debugPrint('[SUPABASE] Plot status sync failed: $e\n$st');
      }
      return false;
    }
  }

  Future<bool> syncRoadConditions(
    SupabaseClient client, {
    bool uploadLocal = true,
  }) async {
    try {
      final db = await DatabaseService.instance.database;
      final localRows = await db.query('road_condition');
      final remoteRows = await client.from('road_conditions').select();

      // Build O(1) lookup maps upfront — eliminates the O(N²) linear scan
      // that previously re-iterated localRows for every remote row.
      final remoteByRoadId = <String, Map<String, dynamic>>{
        for (final raw in remoteRows)
          (raw as Map)['road_id'].toString(): Map<String, dynamic>.from(raw),
      };
      final localByRoadId = <String, Map<String, Object?>>{
        for (final r in localRows) (r['roadId'] as String): r,
      };

      if (uploadLocal) {
        for (final local in localRows) {
          final roadId = local['roadId'] as String;
          final localUpdatedAt = DateTime.parse(local['updatedAt'].toString());
          final remote = remoteByRoadId[roadId];
          final remoteUpdatedAt = remote == null
              ? null
              : DateTime.tryParse(remote['updated_at'].toString());

          if (remoteUpdatedAt == null ||
              !remoteUpdatedAt.isAfter(localUpdatedAt)) {
            await client.from('road_conditions').upsert({
              'road_id': roadId,
              'condition': local['condition'],
              'updated_at': localUpdatedAt.toUtc().toIso8601String(),
            }, onConflict: 'road_id');
          }
        }
      }

      // Download remote → local when remote is newer; batch in one transaction.
      final toWrite = <Map<String, dynamic>>[];
      for (final raw in remoteRows) {
        final remote = Map<String, dynamic>.from(raw as Map);
        final roadId = remote['road_id'].toString();
        final remoteUpdatedAt = DateTime.parse(remote['updated_at'].toString());
        // O(1) map lookup instead of O(N) list scan.
        final localRow = localByRoadId[roadId];
        final localUpdatedAt = localRow == null
            ? null
            : DateTime.tryParse(localRow['updatedAt'].toString());

        if (localUpdatedAt == null || remoteUpdatedAt.isAfter(localUpdatedAt)) {
          toWrite.add({
            'roadId': roadId,
            'condition': remote['condition'].toString(),
            'updatedAt': remoteUpdatedAt.toLocal().toIso8601String(),
          });
        }
      }

      if (toWrite.isNotEmpty) {
        await db.transaction((txn) async {
          for (final row in toWrite) {
            await txn.insert(
              'road_condition',
              row,
              conflictAlgorithm: ConflictAlgorithm.replace,
            );
          }
        });
        debugPrint(
          '[SUPABASE] syncRoadConditions: wrote ${toWrite.length} rows in one transaction',
        );
      }
      return true;
    } catch (e, st) {
      final failure = SyncFailureClassifier.classify(e);
      if (failure.category == 'authentication') {
        suppressAuthFailure();
        debugPrint(
          '[SUPABASE] road conditions auth failure: status=${failure.statusCode ?? 'n/a'} retryAllowed=${failure.retryAllowed ? 'YES' : 'NO'}',
        );
      } else {
        debugPrint('[SUPABASE] Road condition sync failed: $e\n$st');
      }
      return false;
    }
  }

  static Map<int, Map<String, dynamic>> _indexById(
    List<dynamic> rows,
    String key,
  ) {
    return {
      for (final raw in rows)
        _asInt((raw as Map)[key]): Map<String, dynamic>.from(raw),
    };
  }

  static Map<String, dynamic>? _lookupById(
    Map<int, Map<String, dynamic>> rows,
    dynamic value,
  ) {
    if (value == null) return null;
    final id = _asNullableInt(value);
    return id == null ? null : rows[id];
  }

  static int _asInt(dynamic value) =>
      value is num ? value.toInt() : int.parse(value.toString());

  static int? _asNullableInt(dynamic value) {
    if (value == null) return null;
    if (value is num) return value.toInt();
    final text = value.toString().trim();
    return text.isEmpty ? null : int.tryParse(text);
  }

  static double _asDouble(dynamic value) =>
      value is num ? value.toDouble() : double.parse(value.toString());

  static double? _asNullableDouble(dynamic value) =>
      value == null ? null : _asDouble(value);
}

// =============================================================================
// COLLECTOR CODE MEMORY
// =============================================================================
//
// Remembers the collector code entered for one calendar day.
// Persists across app restarts within the same day via shared_preferences.
// Automatically returns null (empty) once the date changes.

class CollectorCodeMemory {
  CollectorCodeMemory._();
  static final CollectorCodeMemory instance = CollectorCodeMemory._();

  static const _kCodeKey = 'collector_code_value';
  static const _kDateKey = 'collector_code_date'; // stored as 'yyyy-MM-dd'

  static String _todayStr() {
    final n = DateTime.now();
    return '${n.year}-${n.month.toString().padLeft(2, '0')}-'
        '${n.day.toString().padLeft(2, '0')}';
  }

  /// Returns the remembered code if it was saved today; null otherwise.
  Future<String?> load() async {
    final prefs = await SharedPreferences.getInstance();
    final date = prefs.getString(_kDateKey);
    if (date != _todayStr()) {
      // Stale — clear it.
      await prefs.remove(_kCodeKey);
      await prefs.remove(_kDateKey);
      return null;
    }
    return prefs.getString(_kCodeKey);
  }

  /// Saves [code] tagged with today's date.
  Future<void> save(String code) async {
    if (code.trim().isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kCodeKey, code.trim());
    await prefs.setString(_kDateKey, _todayStr());
  }

  /// Clears the remembered code (used when user explicitly changes it).
  Future<void> clear() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_kCodeKey);
    await prefs.remove(_kDateKey);
  }
}

// =============================================================================
// SHARED VISUAL COMPONENTS
// =============================================================================

// ── Color constants are in AppColors above ───────────────────────────────────

/// Decorative circle data: [cx_fraction, cy_fraction, radius_px]
const _kCircles = [
  [0.04, 0.04, 34.0], // top-left large
  [0.93, 0.08, 22.0], // top-right medium
  [0.88, 0.22, 11.0], // right small
  [0.03, 0.30, 16.0], // left mid
  [0.96, 0.48, 28.0], // right large
  [0.07, 0.60, 18.0], // left mid-low
  [0.80, 0.72, 13.0], // lower-right small
  [0.18, 0.84, 36.0], // bottom-left large
  [0.88, 0.88, 24.0], // bottom-right medium
  [0.48, 0.97, 12.0], // bottom-centre small
];

/// Paints the teal base and scattered decorative circles.
/// Does NOT draw the diagonal panel — that is handled by [_DiagonalClipper]
/// so it scales perfectly on all screen sizes.
class _TealBackgroundPainter extends CustomPainter {
  const _TealBackgroundPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;

    // Teal base
    canvas.drawRect(Rect.fromLTWH(0, 0, w, h), Paint()..color = AppColors.teal);

    // Decorative circles — semi-transparent bright green
    final paint = Paint()
      ..color = AppColors.circleGreen.withValues(alpha: 0.60);
    for (final c in _kCircles) {
      canvas.drawCircle(Offset(w * c[0], h * c[1]), c[2], paint);
    }
  }

  @override
  bool shouldRepaint(_TealBackgroundPainter _) => false;
}

/// Clips a rectangle to a parallelogram shape:
/// top-left (0,0) → top-right (w,0) → bottom-right (w, [bottomRight])
/// → bottom-left (0, [bottomLeft]).
class _DiagonalClipper extends CustomClipper<Path> {
  /// Fraction of screen height for the bottom-left corner of the clip.
  final double bottomLeftFrac;

  /// Fraction of screen height for the bottom-right corner of the clip.
  final double bottomRightFrac;

  const _DiagonalClipper({
    required this.bottomLeftFrac,
    required this.bottomRightFrac,
  });

  @override
  Path getClip(Size size) => Path()
    ..moveTo(0, 0)
    ..lineTo(size.width, 0)
    ..lineTo(size.width, size.height * bottomRightFrac)
    ..lineTo(0, size.height * bottomLeftFrac)
    ..close();

  @override
  bool shouldReclip(_DiagonalClipper old) =>
      old.bottomLeftFrac != bottomLeftFrac ||
      old.bottomRightFrac != bottomRightFrac;
}

/// Reusable dark-green button matching the reference style.
class _AppButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;

  const _AppButton({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: double.infinity,
      height: 52,
      child: ElevatedButton(
        onPressed: onTap,
        style: ElevatedButton.styleFrom(
          backgroundColor: AppColors.darkGreen,
          foregroundColor: Colors.white,
          elevation: 2,
          shadowColor: Colors.black.withValues(alpha: 0.30),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(4)),
        ),
        child: Text(
          label,
          style: const TextStyle(
            fontSize: 15,
            fontWeight: FontWeight.w600,
            letterSpacing: 0.3,
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// WELCOME SCREEN
// =============================================================================

class WelcomeScreen extends StatelessWidget {
  const WelcomeScreen({super.key});

  void _goToLogin(BuildContext context, UserRole role) {
    Navigator.of(
      context,
    ).push(MaterialPageRoute(builder: (_) => LoginScreen(role: role)));
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.of(context).size;
    final h = size.height;

    return Scaffold(
      body: Stack(
        children: [
          // ── Layer 1: teal base + decorative circles ───────────────────
          const Positioned.fill(
            child: CustomPaint(painter: _TealBackgroundPainter()),
          ),

          // ── Layer 2: cream upper panel (diagonal bottom edge) ─────────
          // Covers top 0 % → ~48 % (left) / ~62 % (right)
          const Positioned.fill(
            child: ClipPath(
              clipper: _DiagonalClipper(
                bottomLeftFrac: 0.46,
                bottomRightFrac: 0.62,
              ),
              child: ColoredBox(color: AppColors.cream),
            ),
          ),

          // ── Layer 3: soft-green band immediately below the cream ───────
          // Runs from the cream edge down to ~70 % (left) / ~82 % (right).
          const Positioned.fill(
            child: ClipPath(
              clipper: _DiagonalClipper(
                bottomLeftFrac: 0.68,
                bottomRightFrac: 0.82,
              ),
              child: ColoredBox(color: AppColors.softGreen),
            ),
          ),

          // ── Layer 4: content ──────────────────────────────────────────
          SafeArea(
            child: SizedBox(
              height: h,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Heading — anchored in the cream zone at top
                  const Padding(
                    padding: EdgeInsets.fromLTRB(28, 32, 28, 0),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Welcome',
                          style: TextStyle(
                            fontSize: 34,
                            fontWeight: FontWeight.w800,
                            color: AppColors.nearBlack,
                            height: 1.15,
                          ),
                        ),
                        SizedBox(height: 6),
                        Text(
                          'Choose how you want to use the app.',
                          style: TextStyle(
                            fontSize: 13,
                            color: AppColors.nearBlack,
                            fontWeight: FontWeight.w400,
                          ),
                        ),
                      ],
                    ),
                  ),

                  // Equal spacers + buttons = buttons centred on screen
                  const Spacer(),

                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 28),
                    child: Column(
                      children: [
                        _AppButton(
                          label: 'Logger',
                          onTap: () => _goToLogin(context, UserRole.logger),
                        ),
                        const SizedBox(height: 14),
                        _AppButton(
                          label: 'Collector',
                          onTap: () => _goToLogin(context, UserRole.collector),
                        ),
                      ],
                    ),
                  ),

                  const Spacer(),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// LOGIN SCREEN
// =============================================================================

class LoginScreen extends StatefulWidget {
  final UserRole role;
  const LoginScreen({super.key, required this.role});

  @override
  State<LoginScreen> createState() => _LoginScreenState();
}

class _LoginScreenState extends State<LoginScreen> {
  final _usernameController = TextEditingController();
  final _passwordController = TextEditingController();
  bool _obscurePassword = true;
  String? _errorMessage;

  @override
  void dispose() {
    _usernameController.dispose();
    _passwordController.dispose();
    super.dispose();
  }

  void _signIn() {
    final username = _usernameController.text.trim();
    final password = _passwordController.text;

    if (username.isEmpty || password.isEmpty) {
      setState(
        () => _errorMessage = 'Please enter your username and password.',
      );
      return;
    }

    AppSession.instance.signIn(username: username, role: widget.role);

    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => MapScreen(role: widget.role)),
      (_) => false,
    );
  }

  Widget _buildField({
    required String label,
    required TextEditingController controller,
    bool obscure = false,
    Widget? suffix,
  }) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            fontSize: 13,
            fontWeight: FontWeight.w500,
            color: AppColors.nearBlack,
          ),
        ),
        const SizedBox(height: 6),
        TextField(
          controller: controller,
          obscureText: obscure,
          style: const TextStyle(fontSize: 14, color: AppColors.nearBlack),
          decoration: InputDecoration(
            filled: true,
            fillColor: AppColors.cream,
            suffixIcon: suffix,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 16,
              vertical: 14,
            ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(4),
              borderSide: BorderSide.none,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(4),
              borderSide: BorderSide.none,
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(4),
              borderSide: const BorderSide(
                color: AppColors.darkGreen,
                width: 1.5,
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: Stack(
        children: [
          // ── Layer 1: teal base + circles ──────────────────────────────
          const Positioned.fill(
            child: CustomPaint(painter: _TealBackgroundPainter()),
          ),

          // ── Layer 2: cream upper panel (same proportions as Welcome) ──
          const Positioned.fill(
            child: ClipPath(
              clipper: _DiagonalClipper(
                bottomLeftFrac: 0.46,
                bottomRightFrac: 0.62,
              ),
              child: ColoredBox(color: AppColors.cream),
            ),
          ),

          // ── Layer 3: soft-green transition band ───────────────────────
          const Positioned.fill(
            child: ClipPath(
              clipper: _DiagonalClipper(
                bottomLeftFrac: 0.68,
                bottomRightFrac: 0.82,
              ),
              child: ColoredBox(color: AppColors.softGreen),
            ),
          ),

          // ── Layer 4: white form card pinned to the bottom ─────────────
          Positioned(
            left: 0,
            right: 0,
            bottom: 0,
            top: MediaQuery.of(context).size.height * 0.46,
            child: Container(
              decoration: const BoxDecoration(
                color: Colors.white,
                borderRadius: BorderRadius.vertical(top: Radius.circular(0)),
              ),
            ),
          ),

          // ── Layer 5: all content ──────────────────────────────────────
          SafeArea(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header lives on the cream background
                Padding(
                  padding: const EdgeInsets.fromLTRB(22, 16, 22, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // Back arrow
                      GestureDetector(
                        onTap: () => Navigator.of(context).pop(),
                        child: const Padding(
                          padding: EdgeInsets.only(bottom: 14),
                          child: Icon(
                            Icons.arrow_back,
                            color: AppColors.nearBlack,
                            size: 22,
                          ),
                        ),
                      ),
                      const Text(
                        'Login',
                        style: TextStyle(
                          fontSize: 30,
                          fontWeight: FontWeight.w800,
                          color: AppColors.nearBlack,
                          height: 1.1,
                        ),
                      ),
                      const SizedBox(height: 4),
                      const Text(
                        'Log into your account',
                        style: TextStyle(
                          fontSize: 13,
                          color: AppColors.nearBlack,
                          fontWeight: FontWeight.w400,
                        ),
                      ),
                    ],
                  ),
                ),

                // Push form down into the white card area
                const Spacer(),

                // Form — sits on white card
                Padding(
                  padding: const EdgeInsets.fromLTRB(24, 0, 24, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildField(
                        label: 'Username',
                        controller: _usernameController,
                      ),
                      const SizedBox(height: 16),
                      _buildField(
                        label: 'Password',
                        controller: _passwordController,
                        obscure: _obscurePassword,
                        suffix: IconButton(
                          icon: Icon(
                            _obscurePassword
                                ? Icons.visibility_off_outlined
                                : Icons.visibility_outlined,
                            color: AppColors.darkGreen,
                            size: 20,
                          ),
                          onPressed: () => setState(
                            () => _obscurePassword = !_obscurePassword,
                          ),
                        ),
                      ),
                      if (_errorMessage != null) ...[
                        const SizedBox(height: 10),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 9,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.red.shade50,
                            borderRadius: BorderRadius.circular(4),
                            border: Border.all(color: Colors.red.shade200),
                          ),
                          child: Text(
                            _errorMessage!,
                            style: TextStyle(
                              color: Colors.red.shade800,
                              fontSize: 13,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(height: 26),
                      _AppButton(label: 'Sign In', onTap: _signIn),
                      const SizedBox(height: 12),
                      Center(
                        child: TextButton(
                          onPressed: () {},
                          child: const Text(
                            'Forgot Password',
                            style: TextStyle(
                              color: AppColors.darkGreen,
                              fontSize: 13,
                              fontWeight: FontWeight.w500,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                const Spacer(),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// PLOT DATA MODEL
// =============================================================================

/// Holds everything needed to render one plot on the map.
class PlotData {
  final String name; // "Field name" from GeoJSON, e.g. "IN24"
  final List<List<LatLng>> rings; // outer ring + any holes per sub-polygon
  final List<PolygonPart> parts; // polygon components with explicit holes
  final LatLng centroid; // bounding-box centroid (kept for flyToPlot)
  /// True interior label anchor — guaranteed to be inside the polygon.
  /// Computed once via pole-of-inaccessibility at parse time.
  final LatLng labelAnchor;

  const PlotData({
    required this.name,
    required this.rings,
    required this.parts,
    required this.centroid,
    required this.labelAnchor,
  });
}

// =============================================================================
// PLOT SERVICE — parses GeoJSON asset once at startup
// =============================================================================

class PlotService {
  PlotService._();
  static final PlotService instance = PlotService._();

  List<PlotData> _plots = [];
  bool _loaded = false;

  List<PlotData> get plots => _plots;

  /// Load and parse the bundled GeoJSON.  Safe to call multiple times.
  Future<void> load() async {
    if (_loaded) return;
    try {
      final raw = await rootBundle.loadString('assets/kwae_plots.geojson');
      final Map<String, dynamic> fc = jsonDecode(raw) as Map<String, dynamic>;
      final features = fc['features'] as List<dynamic>;
      final result = <PlotData>[];

      for (final f in features) {
        final props = f['properties'] as Map<String, dynamic>;
        final name = (props['Field name'] ?? '').toString();
        final geom = f['geometry'] as Map<String, dynamic>;
        final type = geom['type'] as String;

        // Collect every polygon ring across Polygon / MultiPolygon.
        // For label placement we track outer rings per polygon separately
        // so we can pick the dominant (largest-area) component for
        // MultiPolygons.
        final allRings = <List<LatLng>>[]; // all rings flat (for bbox/polygons)
        final outerRings =
            <List<LatLng>>[]; // only outer rings, one per polygon part
        final parts = <PolygonPart>[];

        if (type == 'Polygon') {
          final coords = geom['coordinates'] as List<dynamic>;
          final polygonRings = <List<LatLng>>[];
          for (var i = 0; i < coords.length; i++) {
            final ring = _ringToLatLng(coords[i] as List<dynamic>);
            allRings.add(ring);
            polygonRings.add(ring);
            if (i == 0) outerRings.add(ring); // first ring = outer boundary
          }
          if (polygonRings.isNotEmpty) {
            parts.add(
              PolygonPart(
                outerRing: polygonRings.first,
                holes: List.unmodifiable(polygonRings.skip(1)),
              ),
            );
          }
        } else if (type == 'MultiPolygon') {
          final polys = geom['coordinates'] as List<dynamic>;
          for (final poly in polys) {
            final rings = poly as List<dynamic>;
            final polygonRings = <List<LatLng>>[];
            for (var i = 0; i < rings.length; i++) {
              final ring = _ringToLatLng(rings[i] as List<dynamic>);
              allRings.add(ring);
              polygonRings.add(ring);
              if (i == 0) {
                outerRings.add(ring); // first ring of each part = outer
              }
            }
            if (polygonRings.isNotEmpty) {
              parts.add(
                PolygonPart(
                  outerRing: polygonRings.first,
                  holes: List.unmodifiable(polygonRings.skip(1)),
                ),
              );
            }
          }
        }

        if (allRings.isEmpty) continue;

        // Bounding-box centroid (used by flyToPlot bounds calculation).
        final centroid = _centroidOf(allRings[0]);

        // Interior label anchor: pole of inaccessibility on the dominant
        // outer ring (largest area for MultiPolygon, only ring for Polygon).
        final dominantRing = _largestRingByArea(outerRings);
        final labelAnchor = _poleOfInaccessibility(dominantRing);

        result.add(
          PlotData(
            name: name,
            rings: allRings,
            parts: List.unmodifiable(parts),
            centroid: centroid,
            labelAnchor: labelAnchor,
          ),
        );
      }

      _plots = result;
      _loaded = true;
      debugPrint('[Plots] Loaded ${_plots.length} plots.');
    } catch (e, st) {
      debugPrint('[Plots] ERROR loading GeoJSON: $e\n$st');
    }
  }

  static List<LatLng> _ringToLatLng(List<dynamic> ring) {
    return ring.map((pt) {
      final pair = pt as List<dynamic>;
      return LatLng((pair[1] as num).toDouble(), (pair[0] as num).toDouble());
    }).toList();
  }

  static LatLng _centroidOf(List<LatLng> ring) {
    double sumLat = 0, sumLng = 0;
    for (final pt in ring) {
      sumLat += pt.latitude;
      sumLng += pt.longitude;
    }
    return LatLng(sumLat / ring.length, sumLng / ring.length);
  }

  // ---------------------------------------------------------------------------
  // Interior-point geometry helpers
  // ---------------------------------------------------------------------------

  /// Returns the ring with the largest absolute area (shoelace formula).
  /// For a simple Polygon there is only one outer ring so it is returned
  /// directly without computation.
  static List<LatLng> _largestRingByArea(List<List<LatLng>> rings) {
    if (rings.length == 1) return rings[0];
    double bestArea = -1;
    List<LatLng> best = rings[0];
    for (final ring in rings) {
      final a = _ringArea(ring).abs();
      if (a > bestArea) {
        bestArea = a;
        best = ring;
      }
    }
    return best;
  }

  /// Signed area via the shoelace formula (in lat/lng² units — only the
  /// relative magnitude matters here so we don't need true geodetic area).
  static double _ringArea(List<LatLng> ring) {
    double area = 0;
    final n = ring.length;
    for (var i = 0; i < n; i++) {
      final j = (i + 1) % n;
      area += ring[i].longitude * ring[j].latitude;
      area -= ring[j].longitude * ring[i].latitude;
    }
    return area / 2;
  }

  /// Ray-casting point-in-polygon test.
  /// Returns true if [pt] is inside [ring] (works for any simple polygon).
  static bool _pointInRing(LatLng pt, List<LatLng> ring) {
    bool inside = false;
    final n = ring.length;
    for (var i = 0, j = n - 1; i < n; j = i++) {
      final xi = ring[i].longitude, yi = ring[i].latitude;
      final xj = ring[j].longitude, yj = ring[j].latitude;
      if (((yi > pt.latitude) != (yj > pt.latitude)) &&
          (pt.longitude < (xj - xi) * (pt.latitude - yi) / (yj - yi) + xi)) {
        inside = !inside;
      }
    }
    return inside;
  }

  /// Minimum distance from [pt] to the boundary of [ring] (in degree units).
  /// Used to score candidate interior points — higher = deeper inside.
  static double _distToBoundary(LatLng pt, List<LatLng> ring) {
    double minDist2 = double.infinity;
    final n = ring.length;
    for (var i = 0, j = n - 1; i < n; j = i++) {
      final ax = ring[j].longitude, ay = ring[j].latitude;
      final bx = ring[i].longitude, by = ring[i].latitude;
      final px = pt.longitude, py = pt.latitude;

      final dx = bx - ax, dy = by - ay;
      final lenSq = dx * dx + dy * dy;
      double t = lenSq > 0 ? ((px - ax) * dx + (py - ay) * dy) / lenSq : 0;
      t = t.clamp(0.0, 1.0);
      final cx = ax + t * dx, cy = ay + t * dy;
      final ex = px - cx, ey = py - cy;
      final d2 = ex * ex + ey * ey;
      if (d2 < minDist2) minDist2 = d2;
    }
    return math.sqrt(minDist2);
  }

  /// Pole of inaccessibility — the interior point furthest from the boundary.
  ///
  /// Algorithm:
  ///   1. Sample a regular grid (≥ 16×16) across the bounding box.
  ///   2. Keep only points inside the ring (ray-cast test).
  ///   3. Score each by its distance to the ring boundary.
  ///   4. Refine: subdivide the best cell's neighbourhood at 4× finer pitch
  ///      and repeat once for sub-metre precision on agricultural plot sizes.
  ///   5. Fall back to the vertex-mean centroid if no interior point is found
  ///      (should never happen for valid GeoJSON).
  ///
  /// Runs once per polygon at parse time — O(n·g²) where g ≈ 16.
  static LatLng _poleOfInaccessibility(List<LatLng> ring) {
    if (ring.isEmpty) return const LatLng(0, 0);

    // Bounding box
    double minLat = ring[0].latitude, maxLat = ring[0].latitude;
    double minLng = ring[0].longitude, maxLng = ring[0].longitude;
    for (final pt in ring) {
      if (pt.latitude < minLat) minLat = pt.latitude;
      if (pt.latitude > maxLat) maxLat = pt.latitude;
      if (pt.longitude < minLng) minLng = pt.longitude;
      if (pt.longitude > maxLng) maxLng = pt.longitude;
    }

    final spanLat = maxLat - minLat;
    final spanLng = maxLng - minLng;

    // Degenerate (point/line) guard
    if (spanLat < 1e-10 || spanLng < 1e-10) {
      return LatLng((minLat + maxLat) / 2, (minLng + maxLng) / 2);
    }

    // ── Pass 1: coarse grid ──────────────────────────────────────────────────
    const int grid = 20; // 20×20 = 400 candidates
    double bestDist = -1;
    LatLng best = LatLng((minLat + maxLat) / 2, (minLng + maxLng) / 2);

    final stepLat1 = spanLat / grid;
    final stepLng1 = spanLng / grid;

    for (var r = 0; r <= grid; r++) {
      for (var c = 0; c <= grid; c++) {
        final candidate = LatLng(minLat + r * stepLat1, minLng + c * stepLng1);
        if (!_pointInRing(candidate, ring)) continue;
        final d = _distToBoundary(candidate, ring);
        if (d > bestDist) {
          bestDist = d;
          best = candidate;
        }
      }
    }

    // ── Pass 2: refinement grid centred on best ──────────────────────────────
    // Search a 10×10 grid in a neighbourhood of ±2 coarse steps around [best].
    const int refineGrid = 10;
    final refSpanLat = stepLat1 * 4;
    final refSpanLng = stepLng1 * 4;
    final refMinLat = (best.latitude - refSpanLat / 2).clamp(minLat, maxLat);
    final refMinLng = (best.longitude - refSpanLng / 2).clamp(minLng, maxLng);
    final stepLat2 = refSpanLat / refineGrid;
    final stepLng2 = refSpanLng / refineGrid;

    for (var r = 0; r <= refineGrid; r++) {
      for (var c = 0; c <= refineGrid; c++) {
        final candidate = LatLng(
          (refMinLat + r * stepLat2).clamp(minLat, maxLat),
          (refMinLng + c * stepLng2).clamp(minLng, maxLng),
        );
        if (!_pointInRing(candidate, ring)) continue;
        final d = _distToBoundary(candidate, ring);
        if (d > bestDist) {
          bestDist = d;
          best = candidate;
        }
      }
    }

    // If no interior point was found (malformed geometry), fall back to
    // the vertex-mean centroid — it may be off-centre but won't crash.
    if (bestDist < 0) {
      return _centroidOf(ring);
    }

    return best;
  }
}

// =============================================================================
// PLOT FINDER — nearest-plot detection for fruit logging
// =============================================================================
//
// Conceptually equivalent to a QGIS proximity / nearest-feature calculation.
//
// Algorithm:
//   1. Check if the fruit point falls INSIDE any plot polygon (point-in-ring
//      test on every outer ring using the same ray-casting function already
//      present in PlotService).  If so, that plot wins immediately (distance 0).
//   2. For plots that do not contain the point, compute the minimum distance
//      from the point to the nearest edge of every outer ring.
//   3. Select the plot with the smallest boundary distance.
//   4. Apply a hard maximum threshold (kMaxDistanceDeg ≈ 0.005°, ~500 m at
//      the equator).  If the nearest plot is farther than this, return null.
//
// All geometry is in EPSG:4326 (degrees).  The distance computation uses a
// simple planar approximation corrected for latitude via the cosine factor.
// For the spatial scale of a single agricultural estate (≤ a few km) this
// is accurate to better than 0.1 %.
//
// Reuses PlotService.instance.plots — no second plot dataset is created.
// Does NOT modify the MapSpace rendering architecture.

class PlotFinder {
  PlotFinder._();

  /// Maximum search radius in degrees (≈ 0.005° ≈ 500 m at 6°N).
  /// Plots further than this are ignored and null is returned.
  static const double kMaxDistanceDeg = 0.005;

  // ── Public API ─────────────────────────────────────────────────────────────

  /// Find the nearest plot to [point] using the loaded PlotService data.
  ///
  /// Returns the [PlotData.name] of the nearest plot, or null when:
  ///   – PlotService has no plots loaded
  ///   – All plots are farther than [kMaxDistanceDeg]
  static String? findNearestPlot(LatLng point) {
    final plots = PlotService.instance.plots;
    if (plots.isEmpty) return null;

    String? best;
    double bestDist = double.infinity;

    for (final plot in plots) {
      // Only the first ring of each PlotData entry is the outer boundary;
      // subsequent rings are holes.  We test and measure against outer rings.
      // PlotData.rings is a flat list: index 0 = first outer ring.
      // For MultiPolygon plots multiple outer rings are concatenated; we test
      // each one individually and take the minimum.
      final outerRings = _outerRingsOf(plot);

      for (final ring in outerRings) {
        if (ring.length < 3) continue;

        // Priority: if the point is inside this polygon, distance = 0.
        if (_pointInRing(point, ring)) {
          return plot.name; // inside — definitive match, no need to continue
        }

        final d = _distToRing(point, ring);
        if (d < bestDist) {
          bestDist = d;
          best = plot.name;
        }
      }
    }

    if (bestDist > kMaxDistanceDeg) return null;
    return best;
  }

  // ── Private geometry helpers ───────────────────────────────────────────────

  /// Extract the outer rings from a [PlotData].
  ///
  /// PlotData.rings is a flat list where index 0 is the first outer ring and
  /// subsequent entries may be holes.  For MultiPolygon features the outer
  /// rings of each part are stored non-contiguously; however PlotService
  /// appends them in order (outerRing, holes, outerRing, holes…).
  ///
  /// For plot proximity we only need the outer rings (the boundary lines),
  /// so we use PlotService's own outerRings tracking which is the same list
  /// used to compute labelAnchor.  Since PlotData only exposes the flat rings
  /// list we reconstruct by examining the GeoJSON structure — but the
  /// simplest correct approach for outer-ring-only distance is to use
  /// every OTHER top-level ring, which is what PlotService stored at index 0.
  ///
  /// For simplicity — and to stay 100 % correct — we iterate the flat rings
  /// list and treat index 0 as the first outer ring.  For non-MultiPolygon
  /// plots this is always correct.  For MultiPolygon we conservatively test
  /// all rings (including holes), which may produce a very slight over-snap
  /// to a hole edge, but this is harmless for the nearest-plot use case.
  static List<List<LatLng>> _outerRingsOf(PlotData plot) {
    // rings[0] is always the outer boundary of the first polygon part.
    // Return all rings — the point-in-polygon test already handles holes
    // correctly via the even-odd rule implied by the ray-cast algorithm.
    return plot.rings;
  }

  /// Ray-casting point-in-polygon test (identical to PlotService._pointInRing).
  static bool _pointInRing(LatLng pt, List<LatLng> ring) {
    bool inside = false;
    final n = ring.length;
    for (var i = 0, j = n - 1; i < n; j = i++) {
      final xi = ring[i].longitude, yi = ring[i].latitude;
      final xj = ring[j].longitude, yj = ring[j].latitude;
      if (((yi > pt.latitude) != (yj > pt.latitude)) &&
          (pt.longitude < (xj - xi) * (pt.latitude - yi) / (yj - yi) + xi)) {
        inside = !inside;
      }
    }
    return inside;
  }

  /// Minimum distance (degrees, latitude-adjusted) from [pt] to [ring].
  ///
  /// Uses a cosine correction for longitude so that east–west distances
  /// are not over-reported at non-zero latitudes.
  static double _distToRing(LatLng pt, List<LatLng> ring) {
    final cosLat = math.cos(pt.latitude * math.pi / 180.0);
    double minD = double.infinity;
    final n = ring.length;
    for (var i = 0; i < n; i++) {
      final a = ring[i];
      final b = ring[(i + 1) % n];

      // Project point onto segment [a,b] in latitude-corrected space.
      final dx = (b.longitude - a.longitude) * cosLat;
      final dy = b.latitude - a.latitude;
      final len2 = dx * dx + dy * dy;

      double t = 0.0;
      if (len2 > 0) {
        t =
            (((pt.longitude - a.longitude) * cosLat * dx) +
                ((pt.latitude - a.latitude) * dy)) /
            len2;
        t = t.clamp(0.0, 1.0);
      }

      final cx = a.longitude + t * (b.longitude - a.longitude);
      final cy = a.latitude + t * (b.latitude - a.latitude);
      final ex = (pt.longitude - cx) * cosLat;
      final ey = pt.latitude - cy;
      final d = math.sqrt(ex * ex + ey * ey);
      if (d < minD) minD = d;
    }
    return minD;
  }
}

// =============================================================================
// MAP SCREEN
// =============================================================================

class MapScreen extends StatefulWidget {
  final UserRole role;
  const MapScreen({super.key, required this.role});

  @override
  State<MapScreen> createState() => _MapScreenState();
}

class _MapScreenState extends State<MapScreen> with WidgetsBindingObserver {
  static const String _coverageActivityId = 'harvesting';

  CustomMapController? _mapController;

  // ValueNotifier for GPS location — updated directly from the fusion stream
  // without calling setState on _MapScreenState.  CustomMapWidget subscribes
  // to this internally so only the location dot repaints.
  final ValueNotifier<LatLng?> _locationNotifier = ValueNotifier<LatLng?>(null);

  // Keep a plain reference for _maybeFollowUser which needs it synchronously.
  LatLng? get _currentLocation => _locationNotifier.value;

  bool _locationLoading = true;
  StreamSubscription<Position>? _locationSubscription;
  StreamSubscription<FusedPosition>? _fusionSubscription;
  StreamSubscription<List<ConnectivityResult>>? _connectivitySubscription;
  Timer? _refreshTimer;
  final PositionFusionService _positionFusion = PositionFusionService();
  bool _locationPaused = false;
  bool _refreshing = false;

  // Debounce timer for connectivity-triggered syncs.
  // Prevents repeated sync calls when the device bounces between networks.
  Timer? _syncDebounceTimer;

  // ValueNotifier for camera position — updated directly in _onCameraMoved
  // without calling setState on _MapScreenState.  Only _MapScaleBar reads this.
  final ValueNotifier<({double zoom, double lat})> _cameraStateNotifier =
      ValueNotifier<({double zoom, double lat})>((
        zoom: 15.0,
        lat: _fallbackLocation.latitude,
      ));

  List<FruitCollection> _collections = [];
  bool _dbLoading = true;

  /// When non-null, only the collection IDs in this set are shown on the map.
  /// Set by the data table's "Apply to Map" button; cleared when the user
  /// taps "Clear Map Filter" or closes the table with no active filter.
  Set<String>? _mapFilterIds;

  // Cached marker set — rebuilt only when _collections or _mapFilterIds
  // actually change, not on every setState / camera move / GPS update.
  Set<Marker> _cachedMarkers = const {};
  List<FruitCollection>? _markerSourceCollections;
  Set<String>? _markerSourceFilter;

  // ── plot overlay state ─────────────────────────────────────────────────────
  Set<Polygon> _plotPolygons = {};
  LatLngBounds? _plotBounds; // pre-computed estate bounds, set once
  Map<String, PlotCoverageProgress> _plotCoverageProgress = {};
  String? _coverageCacheKey;

  /// Names of plots marked as ripe — drives the light-red overlay.
  Set<String> _ripeNamesOnMap = {};
  String? _plotOverlayCacheKey;

  /// Name of the currently-selected plot (matches PlotData.name / polygonId
  /// prefix).  Null = no selection.  Used only to drive polygon colours;
  /// no extra state is persisted.
  String? _selectedPlotName;

  /// Guards against double-registering the plots layer with the MapSpace
  /// engine.  The layer is registered exactly once whenever BOTH:
  ///   (a) the GeoJSON has finished loading, AND
  ///   (b) the map controller + engine are attached.
  bool _plotsLayerRegistered = false;

  /// Metadata for every KML layer the user has imported during this session.
  /// Each entry tracks the layer id (used in the engine), display name, and
  /// current visibility state so the Features panel can reflect it.
  final List<_ImportedLayerMeta> _importedLayers = [];

  /// Cached raw GeoJSON string so that the plots layer can be registered
  /// from onMapCreated if _loadPlots finished first.
  String? _rawPlotsGeoJson;

  /// Guards against double-registering the roads layer.
  bool _roadsLayerRegistered = false;

  /// Parsed roads GeoJSON FeatureCollection, cached so the layer can be
  /// registered from onMapCreated if _loadRoads finished first.
  Map<String, dynamic>? _rawRoadsGeoJson;

  /// In-memory road condition map: roadId → condition string ('good'/'poor'/'critical').
  /// Loaded once at startup from [RoadConditionService].  Used to color-code
  /// road polylines and pre-populate the condition editor sheet.
  Map<String, String> _roadConditions = {};

  // Used only as the initial camera target before plots/GPS are ready.
  // The camera will be moved immediately once either is available.
  // Value derived from the GeoJSON extent centroid (lat 6.27–6.46 N,
  // lon 1.02–0.79 W) — Kwae Estate, Ghana.
  static const LatLng _fallbackLocation = LatLng(6.365, -0.905);

  // ---------------------------------------------------------------------------
  // LIFECYCLE
  // ---------------------------------------------------------------------------

  bool _deferredStartupStarted = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    debugPrint('═══════════════════════════════════════════════════════');
    debugPrint('[MAP INIT] Starting critical startup work...');
    debugPrint('═══════════════════════════════════════════════════════');

    // Critical startup work must complete early so the first usable screen is
    // responsive without waiting behind map layers, sync, and road/plot setup.
    unawaited(_initializeCriticalStartup());

    // Defer secondary initialization until after the first frame has rendered,
    // so heavy DB, GeoJSON, and sync work does not compete with the initial UI
    // being shown and interacted with.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      unawaited(_scheduleDeferredStartup());
    });
  }

  Future<void> _initializeCriticalStartup() async {
    await Future.wait<void>([
      _loadCollections(),
      _initLocation(),
    ], eagerError: false);
  }

  Future<void> _scheduleDeferredStartup() async {
    if (_deferredStartupStarted) return;
    _deferredStartupStarted = true;

    debugPrint('[MAP INIT] Scheduling deferred startup work after first frame');
    await Future.wait<void>([
      _loadPlots(),
      _loadRoads(),
      _loadRoadConditions(),
    ], eagerError: false);
    await _loadPlotCoverage();

    // Sync is intentionally delayed until the app is already responsive. This
    // avoids startup bursts where DB work, GeoJSON parsing, and network sync all
    // compete for the same UI-thread work immediately after launch.
    await _startSupabaseSync();

    if (!mounted) return;
    _refreshTimer ??= Timer.periodic(
      const Duration(minutes: 15),
      (_) => _refreshFromSupabase(),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    super.didChangeAppLifecycleState(state);
    switch (state) {
      case AppLifecycleState.paused:
      case AppLifecycleState.inactive:
      case AppLifecycleState.hidden:
        if (_locationSubscription != null && !_locationPaused) {
          _locationSubscription!.pause();
          _positionFusion.pause();
          _locationPaused = true;
          debugPrint('[LOCATION] ⏸️ paused (app backgrounded)');
        }
        break;
      case AppLifecycleState.resumed:
        if (_locationSubscription != null && _locationPaused) {
          _locationSubscription!.resume();
          _positionFusion.resume();
          _locationPaused = false;
          debugPrint('[LOCATION] ▶️ resumed (app foregrounded)');
        }
        break;
      case AppLifecycleState.detached:
        break;
    }
  }

  @override
  void dispose() {
    if (_locationSubscription != null) {
      _locationSubscription!.cancel();
      debugPrint('[LOCATION] ❌ cancelled (MapScreen disposed)');
    }
    _fusionSubscription?.cancel();
    _connectivitySubscription?.cancel();
    _refreshTimer?.cancel();
    _syncDebounceTimer?.cancel();
    _positionFusion.dispose();
    _locationNotifier.dispose();
    _cameraStateNotifier.dispose();
    WidgetsBinding.instance.removeObserver(this);
    _mapController?.dispose();
    super.dispose();
  }

  // ---------------------------------------------------------------------------
  // DATABASE
  // ---------------------------------------------------------------------------

  Future<void> _loadCollections() async {
    try {
      final collections = await DatabaseService.instance.getRecentCollections(
        limit: 500,
      );
      if (!mounted) return;
      setState(() {
        _collections = collections;
        _dbLoading = false;
        _rebuildMarkers();
      });
    } catch (e, st) {
      debugPrint('[DB] ERROR loading collections: $e\n$st');
      if (!mounted) return;
      setState(() => _dbLoading = false);
      _showError('Failed to load collections. Please reopen the map.');
    }
  }

  Future<void> _startSupabaseSync() async {
    if (!SupabaseSyncService.instance.isAvailable) return;
    _connectivitySubscription = Connectivity().onConnectivityChanged.listen((
      results,
    ) {
      if (results.any((result) => result != ConnectivityResult.none) &&
          !SupabaseSyncService.instance.hasAuthFailure) {
        // Debounce: wait 3 s after the last connectivity event before
        // syncing. Prevents a burst of syncs when the device bounces
        // between networks.
        _syncDebounceTimer?.cancel();
        _syncDebounceTimer = Timer(
          const Duration(seconds: 3),
          () => _refreshMapDataFromSupabase(),
        );
      }
    });
    await _refreshMapDataFromSupabase();
  }

  Future<SyncSummary> _refreshMapDataFromSupabase() async {
    if (SupabaseSyncService.instance.hasAuthFailure) {
      return const SyncSummary(
        succeeded: 0,
        failed: 1,
        error:
            'Supabase auth/configuration failure suppressed; retry disabled.',
      );
    }

    final summary = await SupabaseSyncService.instance.refreshMapData();
    if (!mounted) return summary;

    if (summary.error != null &&
        (summary.error!.contains('Supabase is not configured') ||
            summary.error!.contains('No internet connection') ||
            summary.error!.contains('authentication') ||
            summary.error!.contains('disabled'))) {
      return summary;
    }

    // Reflect downloaded records and status overlays in the visible map.
    final collections = await DatabaseService.instance.getRecentCollections(
      limit: 500,
    );
    final ripeNames = await PlotRipeService.instance.getRipeNames();
    final roadConditions = await RoadConditionService.instance
        .getAllConditions();
    if (!mounted) return summary;

    setState(() {
      _collections = collections;
      _dbLoading = false;
      _ripeNamesOnMap = ripeNames;
      _roadConditions = roadConditions;
      _rebuildMarkers();
    });
    _rebuildPlotPolygons();
    _invalidateRoadsLayer();

    return summary;
  }

  Future<SyncSummary> _uploadPendingFruitCollections() async {
    final summary = await SupabaseSyncService.instance
        .uploadPendingCollections();
    if (!mounted) return summary;

    final collections = await DatabaseService.instance.getRecentCollections(
      limit: 500,
    );
    if (!mounted) return summary;
    setState(() {
      _collections = collections;
      _dbLoading = false;
      _rebuildMarkers();
    });
    return summary;
  }

  Future<void> _refreshFromSupabase() async {
    if (_refreshing || !SupabaseSyncService.instance.isAvailable) return;
    setState(() => _refreshing = true);
    try {
      final summary = await _refreshMapDataFromSupabase();
      if (mounted &&
          summary.error != null &&
          summary.error!.contains('No internet connection')) {
        return;
      }
      if (mounted &&
          summary.error != null &&
          summary.error!.contains('disabled')) {
        return;
      }
      if (mounted && summary.error != 'No internet connection') {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              summary.isSuccessful
                  ? 'Data refreshed.'
                  : 'Refresh completed with ${summary.failed} issue${summary.failed == 1 ? '' : 's'}. Data was kept locally.',
            ),
            backgroundColor: summary.isSuccessful
                ? AppColors.darkGreen
                : Colors.orange.shade800,
          ),
        );
      }
    } finally {
      _refreshing = false;
      if (mounted) setState(() {});
    }
  }

  Future<bool> _saveCollection(FruitCollection collection) async {
    // Business-logic role guard — collectors may never create fruit records.
    // This check is independent of the UI-level guard so the restriction holds
    // even if the Add Fruit button is somehow reached through another code path.
    if (widget.role == UserRole.collector) {
      debugPrint(
        '[SECURITY] Collector attempted to save a fruit record — rejected',
      );
      _showError('Collectors cannot create fruit records.');
      return false;
    }
    final success = await DatabaseService.instance.insertCollection(collection);
    if (!mounted) return false;
    if (success) {
      setState(() {
        _collections.insert(0, collection);
        _rebuildMarkers();
      });
    } else {
      _showError('Failed to save collection. Please try again.');
    }
    return success;
  }

  // ---------------------------------------------------------------------------
  // LOCATION
  // ---------------------------------------------------------------------------

  Future<void> _initLocation() async {
    debugPrint('[LOCATION] 🌍 Initializing location services...');
    try {
      LocationPermission permission = await Geolocator.checkPermission();
      debugPrint('[LOCATION] Current permission: $permission');

      if (permission == LocationPermission.denied) {
        debugPrint('[LOCATION] ⚠️ Permission denied, requesting...');
        permission = await Geolocator.requestPermission();
        debugPrint('[LOCATION] After request: $permission');
      }

      if (permission == LocationPermission.denied ||
          permission == LocationPermission.deniedForever) {
        debugPrint('[LOCATION] ❌ Permission denied — using fallback location.');
        if (mounted) {
          setState(() => _locationLoading = false);
          _showInfoBanner(
            'Location permission denied. Use long-press on the map to record collections.',
          );
        }
        return;
      }

      debugPrint(
        '[LOCATION] ✅ Permission granted, getting position (10s timeout)...',
      );
      Position? position;
      try {
        position = await Geolocator.getCurrentPosition(
          desiredAccuracy: LocationAccuracy.high,
          timeLimit: const Duration(seconds: 10),
        );
      } on TimeoutException {
        debugPrint(
          '[LOCATION] ⏱️ High-accuracy fix timed out; trying medium accuracy...',
        );
        try {
          position = await Geolocator.getCurrentPosition(
            desiredAccuracy: LocationAccuracy.medium,
            timeLimit: const Duration(seconds: 5),
          );
        } on TimeoutException {
          debugPrint(
            '[LOCATION] ⏱️ Medium-accuracy fix also timed out; using fallback.',
          );
        }
      }

      if (position != null) {
        final pos = position;
        debugPrint(
          '[LOCATION] 📍 Got position: ${pos.latitude}, ${pos.longitude}',
        );
        if (!mounted) return;
        // Feed into fusion engine so it has an initial anchor.
        _positionFusion.onGpsPosition(pos);
        // Write location to notifier — no full-screen setState needed.
        _locationNotifier.value = LatLng(pos.latitude, pos.longitude);
        setState(() {
          _locationLoading = false;
        });
        debugPrint(
          '[LOCATION] ✅ Location state updated, blue dot should appear',
        );
        _maybeFollowUser();
      } else {
        if (!mounted) return;
        setState(() => _locationLoading = false);
        _showInfoBanner(
          'Unable to determine your location. Use long-press or the My Location button.',
        );
      }

      // Keep updating the location marker as the device moves.
      // Feed raw GPS into the fusion engine; use the fused position for the UI.
      _positionFusion.start();

      // Listen to fused position stream — this is what moves the blue dot.
      // Write to the ValueNotifier directly; CustomMapWidget subscribes to it
      // internally so only the location dot layer repaints — no setState here.
      _fusionSubscription = _positionFusion.stream.listen((fused) {
        if (!mounted) return;
        _locationNotifier.value = fused.location;
        _updateUserMarker();
      });

      _locationSubscription =
          Geolocator.getPositionStream(
            locationSettings: const LocationSettings(
              accuracy: LocationAccuracy.high,
              distanceFilter: 5, // feed more raw fixes to the fusion engine
            ),
          ).listen((pos) {
            if (!mounted) return;
            // Feed raw GPS into the fusion engine; it handles smoothing + DR.
            _positionFusion.onGpsPosition(pos);
            // Also pass GPS bearing when the fix includes one.
            if (pos.heading >= 0) {
              _positionFusion.onGpsHeading(pos.heading);
            }
          });
      _locationPaused = false;
      debugPrint('[LOCATION] 🔄 Position stream + fusion started');
    } catch (e, st) {
      debugPrint('[LOCATION] ❌ Error: $e\n$st');
      if (mounted) {
        setState(() => _locationLoading = false);
        _showError(
          'Location init failed. You can still use long-press to add collections.',
        );
      }
    }
  }

  /// Fly to the user's location only if GPS has already resolved;
  /// called once after the first fix so the map stays on the estate
  /// when the user is not on-site.
  void _maybeFollowUser() {
    if (_currentLocation == null) return;
    // If the user is within ~50 km of the estate centre, follow them.
    final estateCenter = _plotBounds != null
        ? LatLng(
            (_plotBounds!.southwest.latitude +
                    _plotBounds!.northeast.latitude) /
                2,
            (_plotBounds!.southwest.longitude +
                    _plotBounds!.northeast.longitude) /
                2,
          )
        : _fallbackLocation;
    final distDeg =
        (_currentLocation!.latitude - estateCenter.latitude).abs() +
        (_currentLocation!.longitude - estateCenter.longitude).abs();
    // ~0.45 deg ≈ 50 km
    if (distDeg < 0.45 && _mapController != null) {
      _mapController!.animateCamera(
        CameraUpdate.newLatLngZoom(_currentLocation!, 17),
      );
    }
  }

  /// Updates the user-location marker whenever the stream fires.
  void _updateUserMarker() {
    // Google Maps renders the blue dot natively via myLocationEnabled.
    // _currentLocation state is already updated by the stream listener.
  }

  // ---------------------------------------------------------------------------
  // PLOTS (GeoJSON overlay)
  // ---------------------------------------------------------------------------

  Future<void> _loadPlots() async {
    debugPrint('[PLOTS] 🗺️ Loading plots from GeoJSON...');
    String? rawGeoJson;
    try {
      rawGeoJson = await rootBundle.loadString('assets/kwae_plots.geojson');
      await PlotService.instance.load();
    } catch (e, st) {
      debugPrint('[PLOTS] ❌ Load FAILED: $e\n$st');
      if (mounted) {
        _showError(
          'Map plots failed to load. The map background and collection features still work.',
        );
      }
      return;
    }
    if (!mounted) return;

    final plots = PlotService.instance.plots;
    if (plots.isEmpty) {
      debugPrint(
        '[PLOTS] ❌ No plots loaded — check asset path and GeoJSON format!',
      );
      return;
    }
    debugPrint('[PLOTS] ✅ Loaded ${plots.length} plots from GeoJSON');

    // ── Build polygon set and estate bounds ────────────────────────────────
    double minLat = double.infinity,
        maxLat = -double.infinity,
        minLng = double.infinity,
        maxLng = -double.infinity;

    for (final plot in plots) {
      for (final ring in plot.rings) {
        for (final pt in ring) {
          if (pt.latitude < minLat) minLat = pt.latitude;
          if (pt.latitude > maxLat) maxLat = pt.latitude;
          if (pt.longitude < minLng) minLng = pt.longitude;
          if (pt.longitude > maxLng) maxLng = pt.longitude;
        }
      }
    }

    final bounds = LatLngBounds(
      southwest: LatLng(minLat, minLng),
      northeast: LatLng(maxLat, maxLng),
    );

    if (!mounted) return;
    setState(() {
      _plotBounds = bounds;
    });

    // Cache the raw GeoJSON string for the registration guard.
    _rawPlotsGeoJson = rawGeoJson;

    // Apply selection highlight (no-op when _selectedPlotName is null).
    _rebuildPlotPolygons();

    // Load persisted ripe names and paint their overlays.
    PlotRipeService.instance.getRipeNames().then((names) {
      if (!mounted) return;
      setState(() => _ripeNamesOnMap = names);
      _rebuildPlotPolygons();
    });

    // Attempt registration now; may no-op if the engine isn't attached yet
    // (in which case onMapCreated will call the guard a second later).
    unawaited(_ensurePlotsLayerRegistered());

    debugPrint(
      '[PLOTS] 📐 Bounds: ${minLat.toStringAsFixed(4)},${minLng.toStringAsFixed(4)} → ${maxLat.toStringAsFixed(4)},${maxLng.toStringAsFixed(4)}',
    );
    debugPrint(
      '[PLOTS] 🎯 Estate center: ~${((minLat + maxLat) / 2).toStringAsFixed(4)}, ${((minLng + maxLng) / 2).toStringAsFixed(4)}',
    );

    // Defer the camera move to the next frame so flutter_map has a valid
    // viewport size when fitCamera is called.
    WidgetsBinding.instance.addPostFrameCallback((_) => _flyToPlotsExtent());
  }

  Future<void> _loadPlotCoverage() async {
    try {
      final progress = await PlotCoverageService.instance.getForActivity(
        _coverageActivityId,
      );
      if (!mounted) return;
      setState(() => _plotCoverageProgress = progress);
      await _rebuildCoverageLayer();
    } catch (e, st) {
      debugPrint('[PLOT COVERAGE] ERROR loading progress: $e\n$st');
      if (mounted) {
        _showError('Plot coverage could not be loaded.');
      }
    }
  }

  Future<void> _rebuildCoverageLayer({
    Map<String, List<PolygonPart>> overrideGeometry = const {},
  }) async {
    final engine = _mapController?.engine;
    if (engine == null) return;

    final cacheKey = _coverageCacheKeyFor(overrideGeometry);
    if (_coverageCacheKey == cacheKey) return;

    final plotsByName = <String, PlotData>{
      for (final plot in PlotService.instance.plots) plot.name: plot,
    };
    final features = await Future.wait(
      _plotCoverageProgress.values.map((progress) async {
        final plot = plotsByName[progress.plotId];
        if (plot == null) {
          throw StateError(
            'Saved coverage references missing plot "${progress.plotId}"',
          );
        }

        final clipped =
            overrideGeometry[progress.plotId] ??
            await PlotCoverageGeometry.clipToCoverageInBackground(
              parts: plot.parts,
              requestedHectares: progress.coveredHectares,
              direction: progress.coverageDirection,
            );
        if (clipped.isEmpty) return null;

        return (
          completed: progress.completed,
          feature: VectorFeature(
            id: progress.plotId,
            name: progress.plotId,
            geometry: FeatureGeometry(
              type: FeatureGeometryType.polygon,
              parts: List.unmodifiable(clipped),
            ),
            properties: {
              'completed': progress.completed,
              'coveredHectares': progress.coveredHectares,
            },
          ),
        );
      }),
    );

    final partialFeatures = features
        .where((entry) => entry != null && !entry.completed)
        .map((entry) => entry!.feature)
        .toList();
    final completedFeatures = features
        .where((entry) => entry != null && entry.completed)
        .map((entry) => entry!.feature)
        .toList();

    if (partialFeatures.isEmpty) {
      engine.removeLayer('plot-coverage-partial');
    } else {
      engine.addLayer(
        VectorMapLayer(
          id: 'plot-coverage-partial',
          name: 'Partial plot coverage',
          sourceCrs: CrsDefinition.fromCode('EPSG:4326'),
          geometryType: FeatureGeometryType.polygon,
          features: List.unmodifiable(partialFeatures),
          zIndex: 11,
          style: LayerStyle(
            fillColor: const Color(0xFFFFC107).withValues(alpha: 0.58),
            strokeColor: const Color(0xFFFFC107),
            strokeWidth: 1,
          ),
          labelConfig: const LayerLabelConfig(
            field: null,
            minimumZoom: double.infinity,
          ),
        ),
      );
    }

    if (completedFeatures.isEmpty) {
      engine.removeLayer('plot-coverage-completed');
    } else {
      engine.addLayer(
        VectorMapLayer(
          id: 'plot-coverage-completed',
          name: 'Completed plot coverage',
          sourceCrs: CrsDefinition.fromCode('EPSG:4326'),
          geometryType: FeatureGeometryType.polygon,
          features: List.unmodifiable(completedFeatures),
          zIndex: 12,
          style: LayerStyle(
            fillColor: const Color(0xFF4CAF50).withValues(alpha: 0.46),
            strokeColor: const Color(0xFF4CAF50),
            strokeWidth: 1,
          ),
          labelConfig: const LayerLabelConfig(
            field: null,
            minimumZoom: double.infinity,
          ),
        ),
      );
    }
    _coverageCacheKey = cacheKey;
    _mapController?.triggerRender();
  }

  String _coverageCacheKeyFor(Map<String, List<PolygonPart>> overrideGeometry) {
    final entries = _plotCoverageProgress.values.toList()
      ..sort((a, b) => a.plotId.compareTo(b.plotId));
    final buffer = StringBuffer();
    for (final progress in entries) {
      buffer.write(
        '${progress.plotId}|${progress.completed}|'
        '${progress.coveredHectares}|${progress.coverageDirection.name}|'
        '${progress.updatedAt.microsecondsSinceEpoch};',
      );
    }
    final overrides = overrideGeometry.entries.toList()
      ..sort((a, b) => a.key.compareTo(b.key));
    for (final override in overrides) {
      buffer.write('${override.key}:');
      for (final part in override.value) {
        buffer.write('${part.outerRing.length}|');
        for (final point in part.outerRing) {
          buffer.write('${point.latitude},${point.longitude};');
        }
        for (final hole in part.holes) {
          buffer.write('h${hole.length}|');
          for (final point in hole) {
            buffer.write('${point.latitude},${point.longitude};');
          }
        }
      }
    }
    return buffer.toString();
  }

  // ---------------------------------------------------------------------------
  // ROADS (GeoJSON line layer)
  // ---------------------------------------------------------------------------

  /// Loads [kwae_roads.geojson] once at startup and registers it with the
  /// MapSpace engine as a line-geometry vector layer.
  ///
  /// Design mirrors [_loadPlots] / [_ensurePlotsLayerRegistered]:
  ///   • The GeoJSON FeatureCollection is decoded once and handed to
  ///     [buildVectorLayerFromGeoJson].  Because every feature is a
  ///     LineString / MultiLineString the layer receives
  ///     [FeatureGeometryType.line] automatically.
  ///   • The layer is rendered by [MapRenderer.buildPolylines] as a cached
  ///     [fmap.PolylineLayer] with dashed symbology.
  ///
  /// z-index 5 places roads between the basemap tiles (z 0) and the plot
  /// polygon fills (z 10+) so road lines show through plot interiors while
  /// remaining under fruit-collection markers (z-order enforced by layer
  /// insertion order in flutter_map).
  Future<void> _loadRoads() async {
    debugPrint('[ROADS] 🛣️ Loading roads from GeoJSON...');
    try {
      final rawGeoJson = await rootBundle.loadString('kwae_roads.geojson');
      final fc = jsonDecode(rawGeoJson) as Map<String, dynamic>;
      final features = fc['features'];
      if (fc['type'] != 'FeatureCollection' ||
          features is! List ||
          features.isEmpty) {
        debugPrint('[ROADS] ❌ No road features found in kwae_roads.geojson');
        return;
      }

      final featureCount = features.length;
      debugPrint('[ROADS] ✅ Parsed $featureCount road segments');

      // Wait until the engine is attached before registering.
      // If the engine is not yet ready the registration will be retried from
      // onMapCreated via _ensureRoadsLayerRegistered().
      _rawRoadsGeoJson = fc;
      _ensureRoadsLayerRegistered();
    } catch (e, st) {
      debugPrint('[ROADS] ❌ Load failed: $e\n$st');
    }
  }

  /// Loads all persisted road conditions from [RoadConditionService] into
  /// [_roadConditions].  Called once at startup; called again after the user
  /// saves a condition so the map re-colors immediately.
  Future<void> _loadRoadConditions() async {
    final conditions = await RoadConditionService.instance.getAllConditions();
    if (!mounted) return;
    setState(() => _roadConditions = conditions);
    // If the roads layer is already registered, invalidate its polyline cache
    // so the new colors are applied on the next render pass.
    _invalidateRoadsLayer();
  }

  /// Invalidates the roads polyline cache in the MapRenderer so that
  /// condition-driven color changes are picked up on the next build.
  void _invalidateRoadsLayer() {
    _mapController?.triggerRender();
  }

  /// Idempotent guard — registers the roads layer exactly once, when BOTH
  /// the parsed GeoJSON map and the engine are available.
  void _ensureRoadsLayerRegistered() {
    if (_roadsLayerRegistered) return;
    final engine = _mapController?.engine;
    final fc = _rawRoadsGeoJson;
    if (engine == null || fc == null) return;

    // Prevent double-registration on hot-restart or repeated calls.
    if (engine.layerManager.layers.any((l) => l.id == 'roads')) {
      _roadsLayerRegistered = true;
      return;
    }

    try {
      engine.addLayer(
        buildVectorLayerFromGeoJson(
          id: 'roads',
          name: 'Roads',
          featureCollection: fc,
          // z-index 5: above basemap tiles, below plot polygons (z 10+).
          zIndex: 5,
          style: const LayerStyle(
            // Muted earthy brown — classic road cartographic colour on
            // satellite/terrain basemaps; clearly distinct from green plots.
            strokeColor: Color.fromARGB(142, 176, 123, 58),
            strokeWidth: 0.8,
            // Short dash–gap pattern: 6 px dash, 4 px gap.
            // Matches the conventional GIS dashed-casing road symbol used in
            // ArcGIS / QGIS for unsealed estate roads at working zoom levels.
            strokeDashArray: [6.0, 4.0],
          ),
          // No labels on individual road segments — road IDs (JN19, IN23 …)
          // are too numerous to label at estate overview scale without clutter.
          labelConfig: const LayerLabelConfig(
            field: 'roadid',
            minimumZoom: 100.0,
          ),
        ),
      );

      _roadsLayerRegistered = true;
      debugPrint('[ROADS] 🚀 Roads layer registered with MapSpace engine');
    } catch (e, st) {
      debugPrint('[ROADS] ⚠️ Engine addLayer failed: $e\n$st');
    }
  }

  /// Guards against concurrent calls to [_ensurePlotsLayerRegistered].
  /// Because the method is now async, without this a second call while the
  /// first is awaiting compute() would re-enter and double-register layers.
  bool _ensurePlotsLayerRegistering = false;

  /// Idempotent one-shot guard: registers the plots layer with the MapSpace
  /// engine exactly once when both prerequisites are satisfied:
  ///   (1) Raw GeoJSON string stored in [_rawPlotsGeoJson], AND
  ///   (2) [_mapController] (with attached engine) is available.
  ///
  /// Called from both [_loadPlots] and [onMapCreated] to cover both race
  /// outcomes (plots-load-first vs controller-attached-first).
  ///
  /// Registers the complete plot FeatureCollection as one map layer.
  Future<void> _ensurePlotsLayerRegistered() async {
    if (_plotsLayerRegistered || _ensurePlotsLayerRegistering) return;
    final engine = _mapController?.engine;
    final raw = _rawPlotsGeoJson;
    if (engine == null || raw == null) return;

    // Guard against re-entry while awaiting the background isolate.
    _ensurePlotsLayerRegistering = true;
    try {
      // Guard: if the plot layer already exists, mark done and return.
      if (engine.layerManager.layers.any((l) => l.id == 'plots')) {
        _plotsLayerRegistered = true;
        return;
      }

      // Decode the complete collection so all plots share one layer.
      final Map<String, dynamic> featureCollection;
      try {
        final decoded = jsonDecode(raw);
        if (decoded is! Map<String, dynamic> ||
            decoded['features'] is! List ||
            (decoded['features'] as List).isEmpty) {
          debugPrint('[PLOTS] ❌ No plot features found in GeoJSON');
          return;
        }
        featureCollection = decoded;
      } catch (e) {
        debugPrint('[PLOTS] ❌ GeoJSON parse failed: $e');
        return;
      }

      if (!mounted) return;

      engine.addLayer(
        buildVectorLayerFromGeoJson(
          id: 'plots',
          name: 'Plots',
          featureCollection: featureCollection,
          zIndex: 10,
          style: LayerStyle(
            fillColor: AppColors.softGreen.withValues(alpha: 0.45),
            strokeColor: const Color.fromARGB(143, 97, 97, 97),
            strokeWidth: 0.4,
          ),
          labelConfig: const LayerLabelConfig(
            field: 'Field name',
            minimumZoom: 15.9,
            priority: 1,
            textColor: Color(0xCC444444),
            fontSize: 9.0,
            fontWeight: FontWeight.w600,
            fontFamily: 'Times New Roman',
          ),
        ),
      );

      _plotsLayerRegistered = true;
      debugPrint('[PLOTS] 🚀 Registered one combined plots layer');
    } catch (e, st) {
      debugPrint('[PLOTS] ⚠️ Engine addLayer failed: $e\n$st');
    } finally {
      _ensurePlotsLayerRegistering = false;
    }
  }

  /// Returns a fill colour for a given year of planting.
  ///
  /// Palette mirrors the Field Maps graduated-green aesthetic:
  /// Fly the camera to the full estate extent.
  /// Safe to call at any time — no-ops if controller or bounds aren't ready.
  void _flyToPlotsExtent() {
    if (_mapController == null || _plotBounds == null) {
      debugPrint(
        '[PLOTS] ⏳ Cannot fly to plots yet (controller=${_mapController != null}, bounds=${_plotBounds != null})',
      );
      return;
    }
    debugPrint('[PLOTS] 🎥 Flying camera to estate bounds...');
    _mapController!.animateCamera(
      CameraUpdate.newLatLngBounds(_plotBounds!, 40),
    );
  }

  /// Rebuilds [_plotPolygons] containing ONLY the selected plot rendered
  /// with a highlight style.  This widget-polygon set sits as an overlay
  /// on TOP of the MapSpace engine's base plot polygons, so we never need
  /// to rebuild all N polygons just to change one plot's appearance.
  ///
  /// When no plot is selected, emits an empty set (no overlay drawn).
  ///
  /// Rebuilds `_plotPolygons` from two independent sources:
  ///   1. Ripe overlays — light-red fill for every plot in [_ripeNamesOnMap].
  ///   2. Selection overlay — green fill/stroke for [_selectedPlotName].
  ///
  /// Called after [_loadPlots], whenever [_selectedPlotName] changes, and
  /// whenever [_ripeNamesOnMap] changes.
  void _rebuildPlotPolygons() {
    final plots = PlotService.instance.plots;
    if (plots.isEmpty) {
      if (mounted && _plotPolygons.isNotEmpty) {
        setState(() => _plotPolygons = const {});
      }
      return;
    }

    final sortedRipeNames = _ripeNamesOnMap.toList()..sort();
    final cacheKey = '${_selectedPlotName ?? ''}|${sortedRipeNames.join(',')}';
    if (_plotOverlayCacheKey == cacheKey) return;
    _plotOverlayCacheKey = cacheKey;

    // Build a name → PlotData lookup map once so every subsequent lookup
    // is O(1) instead of O(N) via firstWhere.
    final plotByName = <String, PlotData>{for (final p in plots) p.name: p};

    final polygons = <Polygon>{};

    // ── 1. Ripe overlays (light red) ───────────────────────────────────────
    for (final ripeName in sortedRipeNames) {
      final plot = plotByName[ripeName];
      if (plot == null) continue;
      for (var r = 0; r < plot.rings.length; r++) {
        polygons.add(
          Polygon(
            polygonId: 'ripe_${plot.name}_$r',
            points: plot.rings[r],
            strokeColor: Colors.red.shade300,
            strokeWidth: 1.2,
            fillColor: Colors.red.withValues(alpha: 0.18),
            visible: true,
          ),
        );
      }
    }

    // ── 2. Selection overlay (green — drawn on top of ripe if same plot) ───
    final selected = _selectedPlotName;
    if (selected != null) {
      final plot = plotByName[selected];
      if (plot != null) {
        for (var r = 0; r < plot.rings.length; r++) {
          polygons.add(
            Polygon(
              polygonId: 'sel_${plot.name}_$r',
              points: plot.rings[r],
              strokeColor: Colors.blue.shade700,
              strokeWidth: 2.5,
              fillColor: Colors.blue.withValues(alpha: 0.25),
              visible: true,
            ),
          );
        }
      }
    }

    if (mounted) setState(() => _plotPolygons = polygons);
  }

  /// Called by [onCameraMove]. Updates the scale-bar notifier directly —
  /// no setState on _MapScreenState, so the full widget tree is not rebuilt
  /// on every pan/zoom frame.
  void _onCameraMoved(CameraPosition position) {
    final current = _cameraStateNotifier.value;
    final zoomChanged = (position.zoom - current.zoom).abs() >= 0.01;
    final latChanged = (position.target.latitude - current.lat).abs() >= 0.001;
    if (!zoomChanged && !latChanged) return;
    // Update notifier directly — ValueListenableBuilder in _MapScaleBar
    // will rebuild only the scale bar widget, not the entire MapScreen.
    _cameraStateNotifier.value = (
      zoom: position.zoom,
      lat: position.target.latitude,
    );
  }

  // ---------------------------------------------------------------------------
  // MARKERS
  // ---------------------------------------------------------------------------

  /// Rebuild [_cachedMarkers] from the current [_collections] and
  /// [_mapFilterIds].  Call whenever either changes.  DO NOT call this inside
  /// build() — it is intentionally a one-shot compute, not a per-frame getter.
  ///
  /// [pinColor] and [pinCountText] are pre-extracted here so [_rebuildUserPins]
  /// inside the canvas never has to parse label strings or run RegExps on
  /// zoom-bucket changes.
  void _rebuildMarkers() {
    final filter = _mapFilterIds;
    if (identical(_markerSourceCollections, _collections) &&
        _setEquals(_markerSourceFilter, filter)) {
      return;
    }
    _markerSourceCollections = _collections;
    _markerSourceFilter = filter == null ? null : Set.unmodifiable(filter);

    final built = _collections
        .where((c) {
          if (c.isCollected) return false;
          if (filter != null && !filter.contains(c.id)) {
            return false;
          }
          return true;
        })
        .map((c) {
          final isFFB = c.fruitType == 'FFB';
          return Marker(
            markerId: c.id,
            position: LatLng(c.latitude, c.longitude),
            label: '${c.fruitType} (${c.quantity})',
            onTap: () => _showCollectionDetail(c),
            // Pre-extracted so the canvas never re-parses these on zoom.
            pinColor: isFFB ? Colors.green : Colors.orange,
            pinCountText: c.quantity > 0 ? '${c.quantity}' : '',
          );
        })
        .toSet();
    _cachedMarkers = built;
  }

  static bool _setEquals(Set<String>? a, Set<String>? b) {
    if (identical(a, b)) return true;
    if (a == null || b == null) return a == b;
    if (a.length != b.length) return false;
    return a.every(b.contains);
  }

  // ---------------------------------------------------------------------------
  // COLLECTION DETAIL POPUP
  // ---------------------------------------------------------------------------

  void _showCollectionDetail(FruitCollection c) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _CollectionDetailSheet(
        collection: c,
        role: widget.role,
        onMarkCollected: widget.role == UserRole.collector
            ? (qty, code) =>
                  _markCollected(c, collectedQty: qty, collectorCode: code)
            : null,
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // ROAD CONDITION POPUP
  // ---------------------------------------------------------------------------

  void _showRoadCondition(String roadId, {String? roadName}) {
    final currentCondition = RoadCondition.fromString(_roadConditions[roadId]);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _RoadConditionSheet(
        roadId: roadId,
        roadName: roadName,
        initialCondition: currentCondition,
        onSave: (condition) async {
          // Persist to DB.
          await RoadConditionService.instance.setCondition(roadId, condition);
          // Update in-memory state and repaint roads.
          if (!mounted) return;
          await _loadRoadConditions();
        },
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // MARK COLLECTED  (collector only)
  // ---------------------------------------------------------------------------

  /// Called when a collector taps "Collected" on the detail sheet.
  ///
  /// Permission requirements:
  ///   1. Current role must be UserRole.collector.
  ///   2. The record must exist in _collections.
  ///   3. The record must not already be collected (idempotent guard in DB too).
  ///
  /// On success:
  ///   • Persists the collected status to the local SQLite DB via markCollected().
  ///   • Updates the in-memory _collections list with the new status.
  ///   • Calls setState() so _markers (which filters by !isCollected) rebuilds
  ///     immediately — the fruit pin disappears from the map without needing
  ///     a full reload.
  ///   • Closes the bottom sheet.
  Future<void> _markCollected(
    FruitCollection c, {
    int? collectedQty,
    String? collectorCode,
  }) async {
    // Business-logic role guard (defence in depth — caller already checks role).
    if (widget.role != UserRole.collector) {
      debugPrint(
        '[SECURITY] Non-collector attempted to mark collected — rejected',
      );
      return;
    }
    // Record must exist and not already be collected.
    if (c.isCollected) {
      debugPrint('[COLLECT] ${c.id} already collected — no-op');
      return;
    }

    final collectorUsername = collectorCode?.trim().isNotEmpty == true
        ? collectorCode!.trim()
        : AppSession.instance.currentUser?.username ?? 'unknown';
    final now = DateTime.now();

    final ok = await DatabaseService.instance.markCollected(
      c.id,
      collectorUsername: collectorUsername,
      collectedAt: now,
      collectedQty: collectedQty,
    );
    if (!mounted) return;

    if (ok) {
      // Update in-memory state so the map re-renders immediately.
      setState(() {
        final idx = _collections.indexWhere((x) => x.id == c.id);
        if (idx != -1) {
          _collections[idx] = _collections[idx].copyWith(
            isCollected: true,
            isSynced: false,
            collectedAt: now,
            collectedBy: collectorUsername,
            collectedQty: collectedQty,
            updatedAt: now,
          );
        }
        _rebuildMarkers();
      });
      // Close the bottom sheet.
      if (mounted) Navigator.of(context).pop();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${c.fruitType} marked as collected.'),
          backgroundColor: AppColors.darkGreen,
        ),
      );
      debugPrint('[COLLECT] Marked ${c.id} as collected by $collectorUsername');
    } else {
      _showError('Failed to save collection status. Please try again.');
    }
  }

  // ---------------------------------------------------------------------------
  // ADD COLLECTION
  // ---------------------------------------------------------------------------

  Future<void> _addCollection(LatLng position) async {
    // UI-level role guard — collectors cannot open the Add Fruit dialog.
    // _saveCollection carries an independent business-logic guard as defence in depth.
    if (widget.role == UserRole.collector) {
      debugPrint('[SECURITY] Collector attempted to open Add Fruit — rejected');
      return;
    }

    // Detect the nearest plot synchronously from the already-loaded PlotService.
    // This runs entirely in-memory — no async DB or network call required.
    final detectedPlot = PlotFinder.findNearestPlot(position);
    debugPrint(
      '[PLOT] Nearest plot for ${position.latitude.toStringAsFixed(5)},'
      '${position.longitude.toStringAsFixed(5)}: ${detectedPlot ?? 'none'}',
    );

    await showDialog<void>(
      context: context,
      builder: (dialogContext) => AddCollectionDialog(
        position: position,
        detectedPlotName: detectedPlot,
        priorLocations: _collections.map(
          (collection) => (
            position: LatLng(collection.latitude, collection.longitude),
            harvesterCode: collection.harvesterCode,
          ),
        ),
        onSave:
            ({
              required fruitType,
              required quantity,
              weightKg,
              plotName,
              harvesterCode,
              rowCount,
              ripe,
              overRipe,
              rotten,
              underRipe,
              required locationPickedAt,
            }) async {
              final collection = FruitCollection(
                id: const Uuid().v4(),
                latitude: position.latitude,
                longitude: position.longitude,
                fruitType: fruitType,
                quantity: quantity,
                timestamp: DateTime.now(),
                weightKg: weightKg,
                plotName: plotName,
                harvesterCode: harvesterCode,
                rowCount: rowCount,
                ripe: ripe,
                overRipe: overRipe,
                rotten: rotten,
                underRipe: underRipe,
                locationPickedAt: locationPickedAt,
              );
              Navigator.of(dialogContext).pop();
              final saved = await _saveCollection(collection);

              // ── Ripe-status auto-reset ───────────────────────────────────────
              // If the collection was saved successfully AND the assigned plot
              // (detectedPlot — the result of the existing nearest-plot
              // calculation) is currently marked ripe, reset it to normal.
              // This uses the same PlotRipeService that the ripe button uses, so
              // persistence and UI state are handled identically.
              if (saved && detectedPlot != null && mounted) {
                if (_ripeNamesOnMap.contains(detectedPlot)) {
                  await PlotRipeService.instance.setRipe(
                    detectedPlot,
                    ripe: false,
                  );
                  if (mounted) {
                    setState(() => _ripeNamesOnMap.remove(detectedPlot));
                    _rebuildPlotPolygons();
                    debugPrint(
                      '[RIPE] Auto-reset plot $detectedPlot after collection.',
                    );
                  }
                }
              }

              if (mounted) {
                final weightStr = weightKg != null
                    ? ' · ${weightKg.toStringAsFixed(1)} kg'
                    : '';
                final plotStr = plotName != null ? ' · $plotName' : '';
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      '$fruitType saved — qty $quantity$weightStr$plotStr',
                    ),
                    backgroundColor: AppColors.darkGreen,
                  ),
                );
              }
            },
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // MAP CONTROLS
  // ---------------------------------------------------------------------------

  void _zoomIn() => _mapController?.animateCamera(CameraUpdate.zoomIn());
  void _zoomOut() => _mapController?.animateCamera(CameraUpdate.zoomOut());

  void _goToMyLocation() {
    final target = _currentLocation ?? _fallbackLocation;
    _mapController?.animateCamera(CameraUpdate.newLatLngZoom(target, 17));
  }

  // ---------------------------------------------------------------------------
  // HELPERS
  // ---------------------------------------------------------------------------

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), backgroundColor: Colors.red.shade700),
    );
  }

  void _showInfoBanner(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: Colors.blueGrey.shade700,
        duration: const Duration(seconds: 6),
      ),
    );
  }

  void _showMapInfo() {
    final now = DateTime.now();
    final loggedToday = _collections
        .where((collection) {
          final timestamp = collection.timestamp.toLocal();
          return timestamp.year == now.year &&
              timestamp.month == now.month &&
              timestamp.day == now.day &&
              collection.plotName?.trim().isNotEmpty == true;
        })
        .map((collection) => collection.plotName!.trim())
        .toSet();
    final plots =
        PlotService.instance.plots
            .where((plot) => loggedToday.contains(plot.name))
            .toList()
          ..sort((a, b) => a.name.compareTo(b.name));
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Map Information'),
        content: SizedBox(
          width: 420,
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Row(
                  children: [
                    Icon(Icons.location_on, color: Colors.green),
                    SizedBox(width: 8),
                    Text('Green = FFB'),
                  ],
                ),
                const SizedBox(height: 12),
                const Row(
                  children: [
                    Icon(Icons.location_on, color: Colors.orange),
                    SizedBox(width: 8),
                    Text('Orange = Loose Fruit'),
                  ],
                ),
                const SizedBox(height: 12),
                const Row(
                  children: [
                    Icon(
                      Icons.square_rounded,
                      color: Color(0x2EF44336),
                      size: 20,
                    ),
                    SizedBox(width: 8),
                    Text('Red plot = Marked as ripe'),
                  ],
                ),
                const SizedBox(height: 16),
                const Text(
                  'Long-press anywhere on the map to record a new collection.',
                ),
                const Divider(height: 28),
                const Text(
                  'Plot completion',
                  style: TextStyle(fontWeight: FontWeight.w700),
                ),
                const SizedBox(height: 4),
                if (plots.isEmpty)
                  const Text('No fruit has been logged for a plot today.'),
                for (final plot in plots)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(plot.name),
                    subtitle: Text(_coverageStatusText(plot)),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () {
                      Navigator.pop(context);
                      _showPlotCoverageDialog(plot);
                    },
                  ),
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Close'),
          ),
        ],
      ),
    );
  }

  String _coverageStatusText(PlotData plot) {
    final progress = _plotCoverageProgress[plot.name];
    if (progress == null) return 'Not started';
    if (progress.completed) {
      return 'Completed · ${progress.cumulativeTreeCount} trees';
    }
    return 'Partial · ${progress.coveredHectares.toStringAsFixed(2)} ha '
        '· ${progress.cumulativeTreeCount} trees';
  }

  Future<void> _showPlotCoverageDialog([PlotData? initialPlot]) async {
    final plots = List<PlotData>.of(PlotService.instance.plots)
      ..sort((a, b) => a.name.compareTo(b.name));
    if (plots.isEmpty) {
      _showError('Plot geometry is not available yet.');
      return;
    }

    final selectedPlot = initialPlot != null && plots.contains(initialPlot)
        ? initialPlot
        : plots.first;
    final existingProgress = _plotCoverageProgress[selectedPlot.name];
    final now = DateTime.now();
    final isEditingToday =
        existingProgress != null &&
        existingProgress.workDate.year == now.year &&
        existingProgress.workDate.month == now.month &&
        existingProgress.workDate.day == now.day;

    if (isEditingToday) {
      if (!mounted) return;
      final editExisting = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Edit harvesting data?'),
          content: Text(
            'Harvesting data for ${selectedPlot.name} was already saved today. '
            'Do you want to edit and replace it?',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogContext).pop(false),
              child: const Text('No'),
            ),
            FilledButton(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              child: const Text('Yes'),
            ),
          ],
        ),
      );
      if (editExisting != true) return;
    }

    final plotArea = await PlotCoverageGeometry.areaInHectaresInBackground(
      selectedPlot.parts,
    );
    var initialMandays = existingProgress?.mandays;
    if (initialMandays == null) {
      final today = DateTime.now();
      for (final progress in _plotCoverageProgress.values) {
        if (progress.workDate.year == today.year &&
            progress.workDate.month == today.month &&
            progress.workDate.day == today.day) {
          initialMandays = progress.mandays;
          break;
        }
      }
    }

    final initialTreeCount = isEditingToday
        ? existingProgress.dailyTreeCount
        : 0;
    final treesController = TextEditingController(
      text: initialTreeCount > 0 ? initialTreeCount.toString() : '',
    );
    final mandaysController = TextEditingController(
      text: initialMandays?.toStringAsFixed(1) ?? '',
    );
    final formKey = GlobalKey<FormState>();
    var direction = existingProgress?.coverageDirection;
    var workDate = existingProgress?.workDate ?? DateTime.now();
    var isCompleted = existingProgress?.completed ?? false;
    var isSaving = false;
    final initialDirection = direction;
    final initialCompleted = isCompleted;
    final initialMandaysValue = initialMandays;
    final initialWorkDate = workDate;

    bool hasChanges() {
      final currentTrees = int.tryParse(treesController.text.trim()) ?? 0;
      final currentMandays =
          double.tryParse(mandaysController.text.trim()) ?? initialMandaysValue;
      return isCompleted != initialCompleted ||
          currentTrees != initialTreeCount ||
          direction != initialDirection ||
          currentMandays != initialMandaysValue ||
          workDate.year != initialWorkDate.year ||
          workDate.month != initialWorkDate.month ||
          workDate.day != initialWorkDate.day;
    }

    var isDirty = false;

    void refreshDirty(StateSetter setDialogState) {
      final nextDirty = hasChanges();
      if (nextDirty == isDirty) return;
      setDialogState(() => isDirty = nextDirty);
    }

    if (!mounted) return;
    final dialogNavigator = Navigator.of(context);
    await showDialog<void>(
      context: context,
      barrierDismissible: !isSaving,
      builder: (dialogContext) => StatefulBuilder(
        builder: (dialogContext, setDialogState) {
          final enteredTrees = int.tryParse(treesController.text) ?? 0;
          final baseCumulativeTrees = isEditingToday
              ? existingProgress.baseCumulativeTreeCount
              : existingProgress?.cumulativeTreeCount ?? 0;
          final cumulativeTrees = baseCumulativeTrees + enteredTrees;
          final coveredAfterUpdate = isCompleted
              ? plotArea
              : math.min(cumulativeTrees / 143, plotArea);
          final coveragePercent = plotArea > 0
              ? (coveredAfterUpdate / plotArea * 100).clamp(0, 100)
              : 0;

          return AlertDialog(
            backgroundColor: Colors.white,
            elevation: 18,
            clipBehavior: Clip.antiAlias,
            insetPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 16,
            ),
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(20),
              side: BorderSide(
                color: AppColors.softGreen.withValues(alpha: 0.65),
              ),
            ),
            titlePadding: const EdgeInsets.fromLTRB(18, 10, 10, 2),
            contentPadding: const EdgeInsets.fromLTRB(18, 2, 18, 6),
            actionsPadding: const EdgeInsets.fromLTRB(18, 2, 18, 12),
            buttonPadding: const EdgeInsets.symmetric(horizontal: 8),
            title: Row(
              children: [
                const Expanded(
                  child: Text(
                    'Add harvesting data',
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      fontSize: 15,
                      height: 1.2,
                    ),
                  ),
                ),
                OutlinedButton.icon(
                  onPressed: isSaving
                      ? null
                      : () async {
                          final picked = await showDatePicker(
                            context: dialogContext,
                            initialDate: workDate,
                            firstDate: DateTime(2020),
                            lastDate: DateTime.now().add(
                              const Duration(days: 365),
                            ),
                          );
                          if (picked != null) {
                            setDialogState(() {
                              workDate = DateTime(
                                picked.year,
                                picked.month,
                                picked.day,
                              );
                              isDirty = hasChanges();
                            });
                          }
                        },
                  icon: const Icon(Icons.calendar_today_outlined, size: 13),
                  label: Text(
                    '${workDate.day} '
                    '${_monthName(workDate.month)} ${workDate.year}',
                    style: const TextStyle(
                      fontSize: 10,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: AppColors.darkGreen,
                    visualDensity: VisualDensity.compact,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(8),
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                IconButton(
                  onPressed: isSaving ? null : () => dialogNavigator.pop(),
                  icon: const Icon(Icons.close, size: 20),
                  tooltip: 'Close',
                ),
              ],
            ),
            content: SizedBox(
              width: 640,
              child: SingleChildScrollView(
                child: Form(
                  key: formKey,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      _CoveragePlotCard(plotName: selectedPlot.name),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: _CoverageSummaryCard(
                              label: 'Plot area',
                              value: '${plotArea.toStringAsFixed(2)} ha',
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: _CoverageSummaryCard(
                              label: 'Mandays on plot',
                              value: (existingProgress?.mandays ?? 0)
                                  .toStringAsFixed(2),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 14),
                      const Text(
                        'Harvesting status',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Container(
                        decoration: BoxDecoration(
                          color: AppColors.cream,
                          borderRadius: BorderRadius.circular(16),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: _CoverageStatusButton(
                                label: 'Completed',
                                selected: isCompleted,
                                icon: Icons.check,
                                onTap: isSaving
                                    ? null
                                    : () => setDialogState(() {
                                        isCompleted = true;
                                        isDirty = hasChanges();
                                      }),
                              ),
                            ),
                            Expanded(
                              child: _CoverageStatusButton(
                                label: 'Not completed',
                                selected: !isCompleted,
                                onTap: isSaving
                                    ? null
                                    : () => setDialogState(() {
                                        isCompleted = false;
                                        isDirty = hasChanges();
                                      }),
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (!isCompleted) ...[
                        const SizedBox(height: 14),
                        const Text(
                          'New trees covered',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 8),
                        TextFormField(
                          controller: treesController,
                          enabled: !isSaving,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          onChanged: (_) => refreshDirty(setDialogState),
                          decoration: const InputDecoration(
                            hintText: 'Enter tree count',
                            hintStyle: TextStyle(fontSize: 16),
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 11,
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.all(
                                Radius.circular(12),
                              ),
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.all(
                                Radius.circular(12),
                              ),
                              borderSide: BorderSide(
                                color: Color(0xFF9AA982),
                                width: 1.2,
                              ),
                            ),
                            focusedBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.all(
                                Radius.circular(12),
                              ),
                              borderSide: BorderSide(
                                color: AppColors.darkGreen,
                                width: 1.5,
                              ),
                            ),
                          ),
                          validator: (value) {
                            final trees = int.tryParse(value ?? '');
                            if (trees == null || trees <= 0) {
                              return 'Enter a positive tree count';
                            }
                            return null;
                          },
                        ),
                      ],
                      const SizedBox(height: 9),
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: AppColors.softGreen.withValues(alpha: 0.22),
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                const Expanded(
                                  child: Text(
                                    'Coverage after update',
                                    style: TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 13,
                                    ),
                                  ),
                                ),
                                Text(
                                  '${coveredAfterUpdate.toStringAsFixed(2)} ha',
                                  style: const TextStyle(
                                    fontWeight: FontWeight.w700,
                                    fontSize: 14,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            LinearProgressIndicator(
                              value: coveragePercent / 100,
                              minHeight: 5,
                              borderRadius: BorderRadius.circular(8),
                              color: isCompleted
                                  ? const Color(0xFF4CAF50)
                                  : const Color(0xFFFFC107),
                              backgroundColor: Colors.white,
                            ),
                            const SizedBox(height: 8),
                            Text(
                              isCompleted
                                  ? '100% of the plot will be marked complete.'
                                  : 'About ${coveragePercent.toStringAsFixed(0)}% '
                                        'of the plot. Area uses cumulative trees '
                                        'divided by 143.',
                              style: TextStyle(
                                color: Colors.grey.shade700,
                                fontSize: 11,
                                height: 1.35,
                              ),
                            ),
                          ],
                        ),
                      ),
                      if (direction != null) ...[
                        const SizedBox(height: 9),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 10,
                          ),
                          decoration: BoxDecoration(
                            color: Colors.grey.shade100,
                            borderRadius: BorderRadius.circular(12),
                          ),
                          child: Row(
                            children: [
                              Icon(
                                direction == CoverageDirection.eastToWest
                                    ? Icons.arrow_back
                                    : Icons.arrow_forward,
                                color: AppColors.darkGreen,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  direction == CoverageDirection.eastToWest
                                      ? 'Continues east to west from the saved start direction.'
                                      : 'Continues west to east from the saved start direction.',
                                ),
                              ),
                            ],
                          ),
                        ),
                      ] else ...[
                        const SizedBox(height: 9),
                        const Text(
                          'Please specify direction',
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 8),
                        Row(
                          children: [
                            Expanded(
                              child: _CoverageDirectionButton(
                                label: 'East to West',
                                icon: Icons.arrow_back,
                                selected:
                                    direction == CoverageDirection.eastToWest,
                                onTap: isSaving
                                    ? null
                                    : () => setDialogState(() {
                                        direction =
                                            CoverageDirection.eastToWest;
                                        isDirty = hasChanges();
                                      }),
                              ),
                            ),
                            const SizedBox(width: 7),
                            Expanded(
                              child: _CoverageDirectionButton(
                                label: 'West to East',
                                icon: Icons.arrow_forward,
                                selected:
                                    direction == CoverageDirection.westToEast,
                                onTap: isSaving
                                    ? null
                                    : () => setDialogState(() {
                                        direction =
                                            CoverageDirection.westToEast;
                                        isDirty = hasChanges();
                                      }),
                              ),
                            ),
                          ],
                        ),
                      ],
                      const SizedBox(height: 14),
                      const Text(
                        'No. of mandays for the day',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: mandaysController,
                        enabled: !isSaving,
                        keyboardType: const TextInputType.numberWithOptions(
                          decimal: true,
                        ),
                        onChanged: (_) => refreshDirty(setDialogState),
                        decoration: const InputDecoration(
                          hintText: 'Enter mandays',
                          hintStyle: TextStyle(fontSize: 16),
                          contentPadding: EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 11,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(12)),
                          ),
                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(12)),
                            borderSide: BorderSide(
                              color: Color(0xFF9AA982),
                              width: 1.2,
                            ),
                          ),
                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.all(Radius.circular(12)),
                            borderSide: BorderSide(
                              color: AppColors.darkGreen,
                              width: 1.5,
                            ),
                          ),
                        ),
                        validator: (value) {
                          final mandays = double.tryParse(value ?? '');
                          if (mandays == null || mandays <= 0) {
                            return 'Enter a positive manday value';
                          }
                          return null;
                        },
                      ),
                      const SizedBox(height: 6),
                      Text(
                        'This value will be reused for all plots logged today.',
                        style: TextStyle(
                          color: Colors.grey.shade700,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            actions: [
              OutlinedButton(
                onPressed: isSaving ? null : () => dialogNavigator.pop(),
                style: OutlinedButton.styleFrom(
                  foregroundColor: AppColors.darkGreen,
                  minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(22),
                  ),
                  textStyle: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                child: const Text('Cancel'),
              ),
              FilledButton.icon(
                onPressed: isSaving || !isDirty
                    ? null
                    : () async {
                        if (!formKey.currentState!.validate()) return;
                        if (!isCompleted && direction == null) {
                          ScaffoldMessenger.of(dialogContext).showSnackBar(
                            const SnackBar(
                              content: Text(
                                'Please specify a coverage direction.',
                              ),
                            ),
                          );
                          return;
                        }
                        final trees = int.tryParse(treesController.text) ?? 0;
                        final mandays = double.parse(mandaysController.text);
                        final selectedDirection =
                            direction ?? CoverageDirection.eastToWest;

                        setDialogState(() => isSaving = true);
                        try {
                          final plotArea =
                              await PlotCoverageGeometry.areaInHectaresInBackground(
                                selectedPlot.parts,
                              );
                          final baseCumulativeTrees = isEditingToday
                              ? existingProgress.baseCumulativeTreeCount
                              : existingProgress?.cumulativeTreeCount ?? 0;
                          final cumulativeTrees = isCompleted
                              ? (plotArea * 143).round()
                              : baseCumulativeTrees + trees;
                          final coveredHectares = isCompleted
                              ? plotArea
                              : math.min(cumulativeTrees / 143, plotArea);
                          final clipped =
                              await PlotCoverageGeometry.clipToCoverageInBackground(
                                parts: selectedPlot.parts,
                                requestedHectares: coveredHectares,
                                direction: selectedDirection,
                              );
                          final progress = PlotCoverageProgress(
                            activityId: _coverageActivityId,
                            plotId: selectedPlot.name,
                            completed: isCompleted,
                            cumulativeTreeCount: cumulativeTrees,
                            baseCumulativeTreeCount: baseCumulativeTrees,
                            dailyTreeCount: isCompleted
                                ? existingProgress?.dailyTreeCount ?? 0
                                : trees,
                            coveredHectares: coveredHectares,
                            mandays: mandays,
                            workDate: workDate,
                            coverageDirection: selectedDirection,
                            updatedAt: DateTime.now(),
                          );
                          await PlotCoverageService.instance.save(progress);
                          if (!mounted) return;
                          setState(
                            () => _plotCoverageProgress[selectedPlot.name] =
                                progress,
                          );
                          await _rebuildCoverageLayer(
                            overrideGeometry: {selectedPlot.name: clipped},
                          );
                          dialogNavigator.pop();
                          _showInfoBanner(
                            '${selectedPlot.name}: '
                            '${coveredHectares.toStringAsFixed(2)} ha covered',
                          );
                        } catch (e, st) {
                          debugPrint(
                            '[PLOT COVERAGE] ERROR saving progress: $e\n$st',
                          );
                          if (mounted) {
                            setDialogState(() => isSaving = false);
                            _showError(
                              'Plot coverage could not be saved. Please try again.',
                            );
                          }
                        }
                      },
                icon: isSaving
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.save_outlined),
                label: const Text('Save activity data'),
                style: FilledButton.styleFrom(
                  backgroundColor: isDirty
                      ? AppColors.darkGreen
                      : Colors.grey.shade400,
                  foregroundColor: Colors.white,
                  minimumSize: const Size(0, 44),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 13,
                  ),
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(22),
                  ),
                  textStyle: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );

    treesController.dispose();
    mandaysController.dispose();
  }

  String _monthName(int month) => const [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ][month - 1];

  // ---------------------------------------------------------------------------
  // DELETE + SYNC HELPERS
  // ---------------------------------------------------------------------------

  Future<void> _deleteCollection(FruitCollection c) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Delete Collection'),
        content: Text(
          'Delete ${c.fruitType} — Qty ${c.quantity} '
          'recorded on ${_formatDate(c.timestamp)}?\n\nThis cannot be undone.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    final ok = await DatabaseService.instance.deleteCollection(c.id);
    if (!mounted) return;
    if (ok) {
      setState(() {
        _collections.removeWhere((x) => x.id == c.id);
        _rebuildMarkers();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(
          content: Text('Collection deleted.'),
          backgroundColor: Colors.red,
        ),
      );
    } else {
      _showError('Failed to delete. Please try again.');
    }
  }

  Future<bool> _syncCollection(FruitCollection c) async {
    final ok = await SupabaseSyncService.instance.uploadCollection(c);
    if (!mounted) return ok;
    if (ok) {
      setState(() {
        final idx = _collections.indexWhere((x) => x.id == c.id);
        if (idx != -1) {
          _collections[idx] = _collections[idx].copyWith(isSynced: true);
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${c.fruitType} marked as synced.'),
          backgroundColor: AppColors.darkGreen,
        ),
      );
    } else {
      _showError('Could not sync collection. It remains pending locally.');
    }
    return ok;
  }

  // ---------------------------------------------------------------------------
  // COLLECTIONS SHEET
  // ---------------------------------------------------------------------------

  void _showCollectionsList() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (ctx) => _CollectionsSheet(
        collections: _collections,
        onDelete: (c) async {
          Navigator.pop(ctx);
          await _deleteCollection(c);
        },
        onSync: _syncCollection,
        onSyncAll: () async {
          final summary = await _uploadPendingFruitCollections();
          if (!mounted) return List<FruitCollection>.of(_collections);
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  summary.isSuccessful
                      ? '${summary.succeeded} collection${summary.succeeded == 1 ? '' : 's'} synchronized.'
                      : '${summary.succeeded} synchronized, ${summary.failed} failed. ${summary.error ?? 'Failed records were kept for retry.'}',
                ),
                backgroundColor: summary.isSuccessful
                    ? AppColors.darkGreen
                    : Colors.red.shade700,
              ),
            );
          }
          return List<FruitCollection>.of(_collections);
        },
        formatDate: _formatDate,
      ),
    );
  }

  String _formatDate(DateTime dt) {
    final d = dt.day.toString().padLeft(2, '0');
    final mo = dt.month.toString().padLeft(2, '0');
    final y = dt.year;
    final h = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    return '$d/$mo/$y  $h:$mi';
  }

  /// Picks a nice round distance (metres) for the scale bar given
  /// the current number of metres per pixel, targeting ~120px width.
  /// Returns (displayLabel, barWidthPx).
  (String label, double widthPx) _computeScaleBar(double metresPerPixel) {
    const targetPx = 120.0;
    final rawMetres = targetPx * metresPerPixel;
    const niceSteps = <double>[
      1,
      2,
      5,
      10,
      20,
      50,
      100,
      200,
      500,
      1000,
      2000,
      5000,
      10000,
      20000,
      50000,
      100000,
      200000,
      500000,
      1000000,
    ];
    double chosen = niceSteps.first;
    for (final step in niceSteps) {
      if (step <= rawMetres * 1.6) chosen = step;
    }
    final widthPx = chosen / metresPerPixel;
    if (chosen >= 1000) {
      return (
        '${(chosen / 1000).toStringAsFixed(chosen % 1000 == 0 ? 0 : 1)} km',
        widthPx,
      );
    }
    return ('$chosen m', widthPx);
  }

  // ---------------------------------------------------------------------------
  // FEATURES PANEL
  // ---------------------------------------------------------------------------

  void _showFeaturesPanel() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx2, setSheetState) => _FeaturesPanel(
          engine: _mapController?.engine,
          plotLayerIds:
              _mapController?.engine?.layerManager.layers
                  .where((l) => l.id == 'plots')
                  .map((l) => l.id)
                  .toList() ??
              [],
          importedLayers: List.of(_importedLayers),
          onToggleLayer: (layerId, visible) {
            _mapController?.engine?.setLayerVisibility(layerId, visible);
            // Mirror visibility in _importedLayers state.
            setState(() {
              final idx = _importedLayers.indexWhere(
                (m) => m.layerId == layerId,
              );
              if (idx >= 0) {
                _importedLayers[idx] = _importedLayers[idx].copyWith(
                  visible: visible,
                );
              }
            });
            setSheetState(() {});
          },
          onZoomToLayer: (layerId) {
            Navigator.pop(ctx2);
            _mapController?.engine?.zoomToLayerExtent(layerId);
          },
          onImportKml: () async {
            Navigator.pop(ctx2);
            await _importKml();
          },
          onShowAll: () {
            Navigator.pop(ctx2);
            _flyToPlotsExtent();
          },
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // DATA TABLE
  // ---------------------------------------------------------------------------

  void _showDataTable() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _DataTableSheet(
        collections: _collections,
        formatDate: _formatDate,
        role: widget.role,
        onApplyToMap: (ids) {
          setState(() {
            _mapFilterIds = ids;
            _rebuildMarkers();
          });
        },
        onClearMapFilter: () {
          setState(() {
            _mapFilterIds = null;
            _rebuildMarkers();
          });
        },
      ),
    );
  }

  void _showHarvesterData() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) =>
          _HarvesterSheet(collections: _collections, formatDate: _formatDate),
    );
  }

  // ---------------------------------------------------------------------------
  // KML IMPORT
  // ---------------------------------------------------------------------------

  Future<void> _importKml() async {
    final engine = _mapController?.engine;
    if (engine == null) {
      _showError('Map not ready — please wait and try again.');
      return;
    }

    // Pick a KML or KMZ file.
    FilePickerResult? result;
    try {
      result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['kml', 'kmz'],
        withData: true,
      );
    } catch (e) {
      _showError('Could not open file picker: $e');
      return;
    }

    if (result == null || result.files.isEmpty) return;
    final file = result.files.first;
    final bytes = file.bytes;
    if (bytes == null) {
      _showError('Could not read file data.');
      return;
    }

    final fileName = file.name;
    final layerName = fileName.replaceAll(
      RegExp(r'\.(kml|kmz)$', caseSensitive: false),
      '',
    );
    final layerId = 'kml_${DateTime.now().millisecondsSinceEpoch}';

    try {
      final kmlString = String.fromCharCodes(bytes);
      final fc = _kmlToGeoJson(kmlString, layerName);

      if (fc == null || (fc['features'] as List).isEmpty) {
        _showError('No polygon features found in "$fileName".');
        return;
      }

      final featureCount = (fc['features'] as List).length;
      debugPrint('[KML] Importing $featureCount features from "$fileName"');

      engine.addLayer(
        buildVectorLayerFromGeoJson(
          id: layerId,
          name: layerName,
          featureCollection: fc,
          zIndex: 100 + _importedLayers.length,
          style: LayerStyle(
            fillColor: _kmlImportColor(
              _importedLayers.length,
            ).withValues(alpha: 0.45),
            strokeColor: _kmlImportColor(_importedLayers.length),
            strokeWidth: 1.5,
          ),
          labelConfig: const LayerLabelConfig(
            field: 'name',
            minimumZoom: 15.9,
            priority: 2,
            textColor: Color(0xCC444444),
            fontSize: 9.0,
            fontWeight: FontWeight.w600,
            fontFamily: 'Times New Roman',
          ),
        ),
      );

      setState(() {
        _importedLayers.add(
          _ImportedLayerMeta(
            layerId: layerId,
            name: layerName,
            featureCount: featureCount,
            color: _kmlImportColor(_importedLayers.length),
            visible: true,
          ),
        );
      });

      // Zoom to the imported layer immediately.
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => engine.zoomToLayerExtent(layerId),
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              '"$layerName" imported — $featureCount feature${featureCount == 1 ? '' : 's'}',
            ),
            backgroundColor: AppColors.darkGreen,
          ),
        );
      }
    } catch (e, st) {
      debugPrint('[KML] Import failed: $e\n$st');
      _showError('Failed to import "$fileName": $e');
    }
  }

  /// Parse a KML string and return a GeoJSON FeatureCollection map.
  /// Supports Polygon, MultiPolygon, LineString, and MultiGeometry placemarks.
  ///
  /// LineString placemarks are emitted as GeoJSON LineString / MultiLineString
  /// features so they can be registered as line-geometry VectorMapLayers.
  /// Polygon placemarks are emitted as Polygon / MultiPolygon features as before.
  /// Placemarks that contain both types are split into separate features.
  static Map<String, dynamic>? _kmlToGeoJson(
    String kmlString,
    String defaultName, {
    Map<String, String>? roadIdByPlacemarkId,
  }) {
    final document = xml.XmlDocument.parse(kmlString);
    final placemarks = document.findAllElements('Placemark');
    final features = <Map<String, dynamic>>[];

    for (final pm in placemarks) {
      final nameEl = pm.getElement('name');
      final pmName = nameEl?.innerText.trim() ?? defaultName;
      final description = pm.getElement('description')?.innerText ?? '';
      final roadId =
          roadIdByPlacemarkId?[pm.getAttribute('id')] ??
          _kmlRoadIdFromDescription(description);

      // ── LineString geometry ───────────────────────────────────────────────
      final lineStrings = pm.findAllElements('LineString').toList();
      if (lineStrings.isNotEmpty) {
        final allLines = <List<dynamic>>[];
        for (final ls in lineStrings) {
          final coords = _kmlLineStringCoords(ls);
          if (coords != null) allLines.add(coords);
        }
        if (allLines.isNotEmpty) {
          if (allLines.length == 1) {
            features.add({
              'type': 'Feature',
              'properties': {
                'name': pmName,
                if (roadId != null && roadId.isNotEmpty) 'roadid': roadId,
              },
              'geometry': {'type': 'LineString', 'coordinates': allLines.first},
            });
          } else {
            features.add({
              'type': 'Feature',
              'properties': {
                'name': pmName,
                if (roadId != null && roadId.isNotEmpty) 'roadid': roadId,
              },
              'geometry': {'type': 'MultiLineString', 'coordinates': allLines},
            });
          }
        }
        // Road KML placemarks contain only LineStrings — skip polygon pass.
        continue;
      }

      // ── Polygon geometry ──────────────────────────────────────────────────
      final polygons = pm.findAllElements('Polygon').toList();
      if (polygons.isEmpty) continue;

      if (polygons.length == 1) {
        final rings = _kmlPolygonRings(polygons.first);
        if (rings == null) continue;
        features.add({
          'type': 'Feature',
          'properties': {'name': pmName},
          'geometry': {'type': 'Polygon', 'coordinates': rings},
        });
      } else {
        final allRings = <List<dynamic>>[];
        for (final poly in polygons) {
          final rings = _kmlPolygonRings(poly);
          if (rings != null) allRings.add(rings);
        }
        if (allRings.isEmpty) continue;
        features.add({
          'type': 'Feature',
          'properties': {'name': pmName},
          'geometry': {'type': 'MultiPolygon', 'coordinates': allRings},
        });
      }
    }

    if (features.isEmpty) return null;
    return {'type': 'FeatureCollection', 'features': features};
  }

  static String? _kmlRoadIdFromDescription(String description) => RegExp(
    r'<td>\s*roadid\s*</td>\s*<td>\s*([^<]+?)\s*</td>',
    caseSensitive: false,
    multiLine: true,
  ).firstMatch(description)?.group(1)?.trim();

  /// Extract coordinate pairs from a KML LineString element.
  ///
  /// KML coordinates are whitespace-separated "lng,lat[,alt]" tuples.
  /// Returns a GeoJSON coordinate array [[lng,lat], ...] or null if the
  /// string contains fewer than 2 valid points.
  static List<dynamic>? _kmlLineStringCoords(xml.XmlElement lineString) {
    final coordsEl = lineString.getElement('coordinates');
    if (coordsEl == null) return null;
    final raw = coordsEl.innerText.trim().split(RegExp(r'\s+'));
    final coords = <List<double>>[];
    for (final token in raw) {
      final parts = token.split(',');
      if (parts.length < 2) continue;
      final lng = double.tryParse(parts[0]);
      final lat = double.tryParse(parts[1]);
      if (lng == null || lat == null) continue;
      coords.add([lng, lat]);
    }
    return coords.length >= 2 ? coords : null;
  }

  /// Extract outer/inner rings from a KML Polygon element.
  /// Returns a GeoJSON coordinate array [[outerRing], [innerRing...]] or null.
  static List<dynamic>? _kmlPolygonRings(xml.XmlElement polygon) {
    final rings = <List<dynamic>>[];

    void parseRing(xml.XmlElement? ringEl) {
      if (ringEl == null) return;
      final coordsEl = ringEl.getElement('coordinates');
      if (coordsEl == null) return;
      final coords = coordsEl.innerText.trim().split(RegExp(r'\s+'));
      final ring = <List<double>>[];
      for (final coord in coords) {
        final parts = coord.split(',');
        if (parts.length < 2) continue;
        final lng = double.tryParse(parts[0]);
        final lat = double.tryParse(parts[1]);
        if (lng == null || lat == null) continue;
        ring.add([lng, lat]);
      }
      if (ring.length >= 4) rings.add(ring);
    }

    parseRing(polygon.getElement('outerBoundaryIs')?.getElement('LinearRing'));
    for (final inner in polygon.findElements('innerBoundaryIs')) {
      parseRing(inner.getElement('LinearRing'));
    }

    return rings.isEmpty ? null : rings;
  }

  /// Cycling palette for imported KML layers.
  static Color _kmlImportColor(int index) {
    const colors = [
      Color(0xFF1565C0), // blue
      Color(0xFF6A1B9A), // purple
      Color(0xFFBF360C), // deep orange
      Color(0xFF00695C), // teal
      Color(0xFFF57F17), // amber
      Color(0xFF37474F), // blue-grey
    ];
    return colors[index % colors.length];
  }

  // ---------------------------------------------------------------------------
  // PLOT SEARCH
  // ---------------------------------------------------------------------------

  void _showPlotSearch() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) => _PlotSearchSheet(
        plots: PlotService.instance.plots,
        onSelected: (plot) {
          Navigator.pop(ctx);
          _flyToPlot(plot);
        },
        onShowAll: () {
          Navigator.pop(ctx);
          _flyToPlotsExtent();
        },
        onPlotRipeChanged: (plotName, isRipe) {
          setState(() {
            if (isRipe) {
              _ripeNamesOnMap.add(plotName);
            } else {
              _ripeNamesOnMap.remove(plotName);
            }
          });
          _rebuildPlotPolygons();
        },
      ),
    );
  }

  /// Zoom to a specific plot and highlight it.
  ///
  /// Bounding box is computed from ALL rings (handles MultiPolygon features
  /// where rings.first alone does not cover the full extent).
  /// 80 px padding ensures small plots are not edge-clipped.
  void _flyToPlot(PlotData plot) {
    var minLat = double.infinity;
    var maxLat = -double.infinity;
    var minLng = double.infinity;
    var maxLng = -double.infinity;
    double sumLat = 0;
    double sumLng = 0;
    int vertexCount = 0;

    // Scan ALL rings to compute both the bounding box and the true
    // geometric centroid (mean of every vertex across every ring).
    for (final ring in plot.rings) {
      for (final pt in ring) {
        if (pt.latitude < minLat) minLat = pt.latitude;
        if (pt.latitude > maxLat) maxLat = pt.latitude;
        if (pt.longitude < minLng) minLng = pt.longitude;
        if (pt.longitude > maxLng) maxLng = pt.longitude;
        sumLat += pt.latitude;
        sumLng += pt.longitude;
        vertexCount++;
      }
    }

    // True geometric centre of the polygon (vertex mean across all rings).
    // Falls back to the pre-computed centroid if rings were somehow empty.
    final center = vertexCount > 0
        ? LatLng(sumLat / vertexCount, sumLng / vertexCount)
        : plot.centroid;

    final bounds = LatLngBounds(
      southwest: LatLng(minLat, minLng),
      northeast: LatLng(maxLat, maxLng),
    );

    // Highlight the selected plot, then animate to it.
    setState(() => _selectedPlotName = plot.name);
    _rebuildPlotPolygons();

    // Zoom so the plot fills the screen: tight padding (16 px) so the
    // polygon occupies nearly the full viewport, centred on the geometric
    // centre rather than the bbox midpoint.
    _mapController?.animateCamera(
      CameraUpdate.newLatLngBoundsWithCenter(bounds, 16, center),
    );
  }

  // ---------------------------------------------------------------------------
  // BUILD
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final bottomPad = MediaQuery.of(context).padding.bottom;
    return Scaffold(
      appBar: AppBar(
        title: Text(
          'FFB Tracker  ·  ${widget.role.roleLabel}',
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        backgroundColor: AppColors.darkGreen,
        foregroundColor: Colors.white,
        elevation: 0,
        automaticallyImplyLeading: false, // no back to login once signed in
        actions: [
          IconButton(
            icon: _refreshing
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Icon(Icons.refresh),
            tooltip: 'Refresh data',
            onPressed: _refreshing ? null : _refreshFromSupabase,
          ),
          IconButton(
            icon: const Icon(Icons.logout),
            tooltip: 'Sign out',
            onPressed: () async {
              final navigator = Navigator.of(context);
              final confirmed = await showDialog<bool>(
                context: context,
                builder: (dialogContext) => AlertDialog(
                  title: const Text('Sign out?'),
                  content: const Text(
                    'This action will sign you out of the app.',
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext, false),
                      child: const Text('Cancel'),
                    ),
                    TextButton(
                      onPressed: () => Navigator.pop(dialogContext, true),
                      child: const Text('Sign out'),
                    ),
                  ],
                ),
              );
              if (confirmed != true || !mounted) return;

              AppSession.instance.signOut();
              navigator.pushAndRemoveUntil(
                MaterialPageRoute(builder: (_) => const WelcomeScreen()),
                (_) => false,
              );
            },
          ),
        ],
      ),
      body: Stack(
        children: [
          // ── MapSpace engine: GeoJSON polygons/labels + optional basemap ──
          // RepaintBoundary isolates the heavy map raster thread from toolbar
          // and overlay repaints — parent setState (e.g. badge count, sync
          // indicator) no longer forces the map canvas to repaint.
          RepaintBoundary(
            child: CustomMapWidget(
              initialCameraPosition: const CameraPosition(
                target: _fallbackLocation,
                zoom: 15.0, // initial zoom — overridden by _flyToPlotsExtent
              ),
              markers:
                  _cachedMarkers, // only collection teardrop pins (engine owns labels)
              polygons:
                  _plotPolygons, // selection highlight overlay (empty if none selected)
              onMapCreated: (controller) {
                _mapController = controller;
                debugPrint('[MAP] ✅ Custom map controller created');
                // Try to register the plots layer now in case plots finished
                // loading before the map was attached.
                unawaited(_ensurePlotsLayerRegistered());
                // Try to register the roads layer for the same race reason.
                _ensureRoadsLayerRegistered();
                unawaited(_rebuildCoverageLayer());
                // Defer the camera move to the next frame so flutter_map has a
                // valid viewport size when fitCamera is called.
                if (_plotBounds != null) {
                  debugPrint(
                    '[MAP] 🎯 Plots already loaded, flying to estate...',
                  );
                  WidgetsBinding.instance.addPostFrameCallback(
                    (_) => _flyToPlotsExtent(),
                  );
                } else {
                  debugPrint('[MAP] ⏳ Waiting for plots to load...');
                }
                // If the user is on-site, also follow them.
                _maybeFollowUser();
              },
              onCameraMove: _onCameraMoved,
              // Collectors cannot add fruit records; long-press is a no-op for them.
              // The _addCollection method carries an independent guard as well.
              onLongPress: widget.role == UserRole.logger
                  ? _addCollection
                  : null,
              myLocationEnabled: !_locationLoading,
              locationNotifier: _locationNotifier,
              // Resolve per-feature road colors from the in-memory condition map.
              // Called by the canvas on every render pass for line layers so
              // condition color changes are reflected immediately after _loadRoadConditions().
              lineFeatureColorResolver: (layerId, featureIds) {
                if (layerId != 'roads') return const {};
                final overrides = <String, Color>{};
                for (final id in featureIds) {
                  final condition = RoadCondition.fromString(
                    _roadConditions[id],
                  );
                  if (condition != RoadCondition.good) {
                    overrides[id] = condition.strokeColor;
                  }
                }
                return overrides;
              },
              lineFeatureBufferColorResolver: (layerId, featureIds) {
                if (layerId != 'roads') return const {};
                final overrides = <String, Color>{};
                for (final id in featureIds) {
                  final bufferColor = RoadCondition.fromString(
                    _roadConditions[id],
                  ).bufferColor;
                  if (bufferColor != null) overrides[id] = bufferColor;
                }
                return overrides;
              },
              onFeatureTap: (layerId, featureId, properties) {
                // Route engine polygon taps to the existing plot-select flow.
                if (layerId.startsWith('plots')) {
                  final plotName = featureId;
                  setState(
                    () => _selectedPlotName = _selectedPlotName == plotName
                        ? null
                        : plotName,
                  );
                  _rebuildPlotPolygons();
                } else if (layerId == 'roads') {
                  // Road segment tapped — open condition editor.
                  _showRoadCondition(
                    featureId,
                    roadName: properties['road_name']?.toString(),
                  );
                }
              },
            ),
          ), // RepaintBoundary
          // ── DB loading overlay (transparent, dismisses automatically) ──
          if (_dbLoading)
            const Positioned(
              top: 12,
              left: 0,
              right: 0,
              child: Center(child: _LoadingPill(label: 'Loading collections…')),
            ),

          // ── LEFT TOOLBAR ──────────────────────────────────────────
          Positioned(
            left: 16,
            top: 16,
            child: Column(
              children: [
                _MapToolButton(
                  icon: Icons.search,
                  tooltip: 'Search',
                  onPressed: _showPlotSearch,
                ),
                const SizedBox(height: 10),
                _MapToolButton(
                  icon: Icons.info_outline,
                  tooltip: 'Information',
                  onPressed: _showMapInfo,
                ),
                const SizedBox(height: 10),
                _MapToolButton(
                  icon: Icons.layers_outlined,
                  tooltip: 'Features',
                  onPressed: _showFeaturesPanel,
                ),
                const SizedBox(height: 10),
                _MapToolButton(
                  icon: Icons.table_chart_outlined,
                  tooltip: 'Data',
                  onPressed: _showDataTable,
                ),
                if (widget.role == UserRole.logger) ...[
                  const SizedBox(height: 10),
                  _MapToolButton(
                    icon: Icons.people_outlined,
                    tooltip: 'Harvester Data',
                    onPressed: _showHarvesterData,
                  ),
                ],
              ],
            ),
          ),

          // ── SCALE BAR (top-right corner) ──────────────────────────
          Positioned(
            right: 16,
            top: 16,
            child: ValueListenableBuilder<({double zoom, double lat})>(
              valueListenable: _cameraStateNotifier,
              builder: (_, cam, __) => _MapScaleBar(
                zoom: cam.zoom,
                centerLat: cam.lat,
                computeScaleBar: _computeScaleBar,
              ),
            ),
          ),

          // ── BOTTOM-RIGHT CONTROLS ─────────────────────────────────
          Positioned(
            right: 16,
            bottom: bottomPad + 16,
            child: Column(
              children: [
                // Add Collection — visible and active only for loggers.
                // Collectors do not see this button at all.
                if (widget.role == UserRole.logger)
                  _MapToolButton(
                    icon: Icons.add_location_alt,
                    tooltip: 'Add Collection',
                    onPressed: () {
                      final pos =
                          _mapController?.cameraPosition?.target ??
                          _currentLocation;
                      if (pos == null) {
                        _showError(
                          'Location not available yet. Try long-pressing the map instead.',
                        );
                        return;
                      }
                      _addCollection(pos);
                    },
                  ),
                if (widget.role == UserRole.logger) const SizedBox(height: 10),
                Container(
                  decoration: BoxDecoration(
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(16),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.18),
                        blurRadius: 10,
                        offset: const Offset(0, 3),
                      ),
                    ],
                  ),
                  child: Column(
                    children: [
                      // Zoom in
                      IconButton(
                        icon: const Icon(Icons.add, color: AppColors.darkGreen),
                        tooltip: 'Zoom In',
                        onPressed: _zoomIn,
                      ),
                      const Divider(height: 1),
                      // Go to my location
                      IconButton(
                        icon: const Icon(
                          Icons.my_location,
                          color: AppColors.darkGreen,
                        ),
                        tooltip: 'My Location',
                        onPressed: _goToMyLocation,
                      ),
                      const Divider(height: 1),
                      // Zoom out
                      IconButton(
                        icon: const Icon(
                          Icons.remove,
                          color: AppColors.darkGreen,
                        ),
                        tooltip: 'Zoom Out',
                        onPressed: _zoomOut,
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),

          // ── COLLECTION COUNT (tap to view list) ──────────────────
          Positioned(
            left: 16,
            bottom: bottomPad + 16,
            child: GestureDetector(
              onTap: _showCollectionsList,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 10,
                ),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.18),
                      blurRadius: 8,
                    ),
                  ],
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(
                      Icons.location_on,
                      color: AppColors.darkGreen,
                      size: 20,
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '${_collections.length} collections',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                    const SizedBox(width: 6),
                    const Icon(
                      Icons.keyboard_arrow_up,
                      color: AppColors.darkGreen,
                      size: 16,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// LOADING PILL  (small top-of-map status indicator)
// =============================================================================

class _LoadingPill extends StatelessWidget {
  final String label;
  const _LoadingPill({required this.label});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.93),
        borderRadius: BorderRadius.circular(20),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.12),
            blurRadius: 8,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              valueColor: AlwaysStoppedAnimation<Color>(AppColors.darkGreen),
            ),
          ),
          const SizedBox(width: 8),
          Text(
            label,
            style: const TextStyle(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              color: AppColors.nearBlack,
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// MAP TOOL BUTTON
// =============================================================================

class _MapToolButton extends StatelessWidget {
  final IconData icon;
  final String tooltip;
  final VoidCallback onPressed;

  const _MapToolButton({
    required this.icon,
    required this.tooltip,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) {
    return Material(
      elevation: 4,
      borderRadius: BorderRadius.circular(12),
      color: Colors.white,
      child: InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: onPressed,
        child: SizedBox(
          width: 48,
          height: 48,
          child: Tooltip(
            message: tooltip,
            child: Icon(icon, color: AppColors.darkGreen),
          ),
        ),
      ),
    );
  }
}

// =============================================================================
// MAP SCALE BAR  (top-right, dynamic — updates on zoom)
// =============================================================================

class _MapScaleBar extends StatelessWidget {
  final double zoom;
  final double centerLat;
  final (String label, double widthPx) Function(double metresPerPixel)
  computeScaleBar;

  const _MapScaleBar({
    required this.zoom,
    required this.centerLat,
    required this.computeScaleBar,
  });

  @override
  Widget build(BuildContext context) {
    // Standard Web Mercator meters-per-pixel formula (same as Google Maps / Leaflet)
    final metresPerPixel =
        156543.03392 * math.cos(centerLat * math.pi / 180) / math.pow(2, zoom);
    final info = computeScaleBar(metresPerPixel);
    final widthPx = info.$2.clamp(30.0, 200.0);
    final label = info.$1;

    return Container(
      padding: const EdgeInsets.fromLTRB(10, 7, 10, 7),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.93),
        borderRadius: BorderRadius.circular(10),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.15),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.end,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: const TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.w700,
              color: AppColors.nearBlack,
            ),
          ),
          const SizedBox(height: 4),
          // The scale bar line: 3-segment rule with end-ticks
          SizedBox(
            width: widthPx,
            height: 12,
            child: Stack(
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: 0,
                  child: Container(
                    height: 3,
                    decoration: const BoxDecoration(color: AppColors.nearBlack),
                  ),
                ),
                // Left end tick
                Positioned(
                  left: 0,
                  top: 0,
                  child: Container(
                    width: 2,
                    height: 10,
                    color: AppColors.nearBlack,
                  ),
                ),
                // Right end tick
                Positioned(
                  right: 0,
                  top: 0,
                  child: Container(
                    width: 2,
                    height: 10,
                    color: AppColors.nearBlack,
                  ),
                ),
                // Middle tick for the "nice step"
                if (widthPx > 80)
                  Positioned(
                    left: widthPx / 2 - 1,
                    top: 0,
                    child: Container(
                      width: 2,
                      height: 7,
                      color: AppColors.nearBlack,
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _CoveragePlotCard extends StatelessWidget {
  final String plotName;

  const _CoveragePlotCard({required this.plotName});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 13, vertical: 11),
      decoration: BoxDecoration(
        color: AppColors.softGreen.withValues(alpha: 0.28),
        borderRadius: BorderRadius.circular(11),
        border: Border.all(color: AppColors.softGreen),
      ),
      child: Row(
        children: [
          const Icon(Icons.map_outlined, color: AppColors.darkGreen, size: 18),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  'Plot',
                  style: TextStyle(color: Color(0xFF5D6C5E), fontSize: 11),
                ),
                Text(
                  plotName,
                  style: const TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ],
            ),
          ),
          const Icon(
            Icons.check_circle_outline,
            color: AppColors.darkGreen,
            size: 20,
          ),
        ],
      ),
    );
  }
}

class _CoverageSummaryCard extends StatelessWidget {
  final String label;
  final String value;

  const _CoverageSummaryCard({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        color: AppColors.cream,
        borderRadius: BorderRadius.circular(12),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: const TextStyle(color: Color(0xFF5D6C5E), fontSize: 11),
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w800),
          ),
        ],
      ),
    );
  }
}

class _CoverageStatusButton extends StatelessWidget {
  final String label;
  final bool selected;
  final IconData? icon;
  final VoidCallback? onTap;

  const _CoverageStatusButton({
    required this.label,
    required this.selected,
    this.icon,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        foregroundColor: selected
            ? AppColors.darkGreen
            : const Color(0xFF5D6C5E),
        backgroundColor: selected ? Colors.white : Colors.transparent,
        minimumSize: const Size.fromHeight(44),
        side: BorderSide.none,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (icon != null && selected) ...[
            Icon(icon, color: const Color(0xFF5D6C5E), size: 18),
            const SizedBox(width: 8),
          ],
          Flexible(
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: selected ? AppColors.darkGreen : const Color(0xFF5D6C5E),
                fontSize: 12,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Icon(icon, color: AppColors.darkGreen, size: 18),
        ],
      ),
    );
  }
}

class _CoverageDirectionButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool selected;
  final VoidCallback? onTap;

  const _CoverageDirectionButton({
    required this.label,
    required this.icon,
    required this.selected,
    this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onTap,
      style: OutlinedButton.styleFrom(
        foregroundColor: selected
            ? AppColors.darkGreen
            : const Color(0xFF5D6C5E),
        backgroundColor: AppColors.cream,
        minimumSize: const Size.fromHeight(44),
        side: BorderSide(
          color: selected ? AppColors.darkGreen : AppColors.softGreen,
          width: selected ? 1.5 : 1,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(11)),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          Icon(
            selected ? Icons.radio_button_checked : Icons.radio_button_off,
            color: selected ? AppColors.darkGreen : const Color(0xFF5D6C5E),
            size: 18,
          ),
          const SizedBox(width: 7),
          Flexible(
            child: Text(
              label,
              textAlign: TextAlign.center,
              style: const TextStyle(
                color: AppColors.nearBlack,
                fontSize: 12,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// ADD COLLECTION DIALOG
// =============================================================================

class AddCollectionDialog extends StatefulWidget {
  final LatLng position;

  /// Plot name automatically detected by PlotFinder before the dialog opens.
  /// Null means no nearby plot was found.
  final String? detectedPlotName;

  final Iterable<({LatLng position, String? harvesterCode})> priorLocations;

  final Future<void> Function({
    required String fruitType,
    required int quantity,
    double? weightKg,
    String? plotName,
    String? harvesterCode,
    int? rowCount,
    int? ripe,
    int? overRipe,
    int? rotten,
    int? underRipe,
    required DateTime locationPickedAt,
  })
  onSave;

  const AddCollectionDialog({
    super.key,
    required this.position,
    required this.onSave,
    required this.priorLocations,
    this.detectedPlotName,
  });

  @override
  State<AddCollectionDialog> createState() => _AddCollectionDialogState();
}

class _AddCollectionDialogState extends State<AddCollectionDialog> {
  String _selectedType = 'FFB';
  bool _saving = false;

  // Records the moment this dialog was opened — used for the days counter.
  late final DateTime _locationPickedAt;

  // Ticker to refresh the days display every minute while the dialog is open.
  Timer? _clockTick;

  final List<String> _fruitTypes = ['FFB', 'Loose Fruit'];

  final _quantityController = TextEditingController(text: '1');
  final _weightController = TextEditingController();
  final _harvesterController = TextEditingController();
  final _rowCountController = TextEditingController();

  // ── Fruit status section ─────────────────────────────────────────────────
  bool _statusExpanded = false;
  final _ripeController = TextEditingController();
  final _overRipeController = TextEditingController();
  final _rottenController = TextEditingController();
  final _underRipeController = TextEditingController();

  @override
  void initState() {
    super.initState();
    _locationPickedAt = DateTime.now();
    _harvesterController.addListener(_onHarvesterChanged);
    // Refresh the "days on ground" chip every 60 s so it stays accurate for
    // long-lived sessions (unlikely but defensive).
    _clockTick = Timer.periodic(const Duration(minutes: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _clockTick?.cancel();
    _quantityController.dispose();
    _weightController.dispose();
    _harvesterController.dispose();
    _rowCountController.dispose();
    _ripeController.dispose();
    _overRipeController.dispose();
    _rottenController.dispose();
    _underRipeController.dispose();
    super.dispose();
  }

  bool get _isLooseFruit => _selectedType == 'Loose Fruit';

  // ── Parsers ──────────────────────────────────────────────────────────────

  int? get _parsedQuantity {
    final v = int.tryParse(_quantityController.text.trim());
    return (v != null && v > 0) ? v : null;
  }

  double? get _parsedWeight {
    final t = _weightController.text.trim();
    if (t.isEmpty) return null;
    final v = double.tryParse(t);
    return (v != null && v > 0) ? v : null;
  }

  int? get _parsedRowCount {
    final value = int.tryParse(_rowCountController.text.trim());
    return value != null && value > 0 ? value : null;
  }

  void _onHarvesterChanged() {
    if (mounted) setState(() {});
  }

  int? _parseCount(TextEditingController c) {
    final t = c.text.trim();
    if (t.isEmpty) return null;
    final v = int.tryParse(t);
    return (v != null && v >= 0) ? v : null;
  }

  // ── Days on ground ───────────────────────────────────────────────────────

  // ── Decoration helpers ───────────────────────────────────────────────────

  InputDecoration _fieldDecoration(String label, {String? suffix}) =>
      InputDecoration(
        labelText: label,
        suffixText: suffix,
        suffixStyle: const TextStyle(
          color: AppColors.darkGreen,
          fontWeight: FontWeight.w600,
        ),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 12,
        ),
      );

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final plotLabel = widget.detectedPlotName ?? 'No nearby plot found';
    final hasPlot = widget.detectedPlotName != null;
    final showRowsField = shouldShowRowsField(
      harvesterCode: _harvesterController.text,
      position: widget.position,
      priorLocations: widget.priorLocations,
    );

    return AlertDialog(
      title: const Text(
        'Add Fruit Collection',
        style: TextStyle(fontWeight: FontWeight.bold),
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            // ── PLOT (auto-detected) ─────────────────────────────────────
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: hasPlot
                    ? AppColors.darkGreen.withValues(alpha: 0.08)
                    : Colors.orange.shade50,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(
                  color: hasPlot
                      ? AppColors.darkGreen.withValues(alpha: 0.35)
                      : Colors.orange.shade200,
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    hasPlot ? Icons.crop_square : Icons.warning_amber_rounded,
                    size: 16,
                    color: hasPlot
                        ? AppColors.darkGreen
                        : Colors.orange.shade700,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          'Plot',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: Colors.grey.shade600,
                          ),
                        ),
                        Text(
                          plotLabel,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w700,
                            color: hasPlot
                                ? AppColors.darkGreen
                                : Colors.orange.shade800,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),

            const SizedBox(height: 16),

            // ── HARVESTER CODE ───────────────────────────────────────────
            TextField(
              controller: _harvesterController,
              textCapitalization: TextCapitalization.characters,
              decoration: _fieldDecoration('Harvester Code').copyWith(
                prefixIcon: const Icon(Icons.badge_outlined),
                hintText: 'e.g. H-042',
              ),
            ),

            const SizedBox(height: 16),

            // ── FRUIT TYPE ───────────────────────────────────────────────
            DropdownButtonFormField<String>(
              initialValue: _selectedType,
              decoration: InputDecoration(
                labelText: 'Fruit Type',
                prefixIcon: const Icon(Icons.eco_outlined),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(8),
                ),
              ),
              items: _fruitTypes
                  .map((t) => DropdownMenuItem(value: t, child: Text(t)))
                  .toList(),
              onChanged: (value) {
                if (value != null) {
                  setState(() {
                    _selectedType = value;
                    if (!_isLooseFruit) _weightController.clear();
                  });
                }
              },
            ),

            const SizedBox(height: 16),

            // ── QUANTITY ─────────────────────────────────────────────────
            TextField(
              controller: _quantityController,
              keyboardType: TextInputType.number,
              decoration: _fieldDecoration('Quantity'),
            ),

            if (showRowsField) ...[
              const SizedBox(height: 16),
              TextField(
                controller: _rowCountController,
                keyboardType: TextInputType.number,
                inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                decoration: _fieldDecoration('Number of Rows'),
              ),
            ],

            // ── WEIGHT (Loose Fruit only) ────────────────────────────────
            if (_isLooseFruit) ...[
              const SizedBox(height: 16),
              TextField(
                controller: _weightController,
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: _fieldDecoration('Weight', suffix: 'kg'),
              ),
            ],

            const SizedBox(height: 16),

            // ── FRUIT STATUS (expandable, FFB only) ─────────────────────
            if (!_isLooseFruit)
              _FruitStatusSection(
                expanded: _statusExpanded,
                onToggle: () =>
                    setState(() => _statusExpanded = !_statusExpanded),
                ripeController: _ripeController,
                overRipeController: _overRipeController,
                rottenController: _rottenController,
                underRipeController: _underRipeController,
                fieldDecoration: _fieldDecoration,
              ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        ElevatedButton.icon(
          onPressed: _saving
              ? null
              : () async {
                  final qty = _parsedQuantity;
                  if (qty == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Please enter a valid quantity.'),
                      ),
                    );
                    return;
                  }
                  if (_isLooseFruit &&
                      _parsedWeight == null &&
                      _weightController.text.trim().isNotEmpty) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Please enter a valid weight in kg.'),
                      ),
                    );
                    return;
                  }
                  if (showRowsField && _parsedRowCount == null) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('Please enter a valid number of rows.'),
                      ),
                    );
                    return;
                  }
                  setState(() => _saving = true);
                  final harvester = _harvesterController.text.trim().isEmpty
                      ? null
                      : _harvesterController.text.trim();
                  await widget.onSave(
                    fruitType: _selectedType,
                    quantity: qty,
                    weightKg: _isLooseFruit ? _parsedWeight : null,
                    plotName: widget.detectedPlotName,
                    harvesterCode: harvester,
                    rowCount: showRowsField ? _parsedRowCount : null,
                    ripe: _parseCount(_ripeController),
                    overRipe: _parseCount(_overRipeController),
                    rotten: _parseCount(_rottenController),
                    underRipe: _parseCount(_underRipeController),
                    locationPickedAt: _locationPickedAt,
                  );
                },
          style: ElevatedButton.styleFrom(
            backgroundColor: AppColors.darkGreen,
            foregroundColor: Colors.white,
          ),
          icon: _saving
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: Colors.white,
                  ),
                )
              : const Icon(Icons.save),
          label: const Text('Save'),
        ),
      ],
    );
  }
}

// =============================================================================
// FRUIT STATUS SECTION  (expandable panel inside AddCollectionDialog)
// =============================================================================

/// An expandable panel that lets the logger record ripeness-category counts.
/// Kept as a separate widget so the state class stays readable.
class _FruitStatusSection extends StatelessWidget {
  final bool expanded;
  final VoidCallback onToggle;
  final TextEditingController ripeController;
  final TextEditingController overRipeController;
  final TextEditingController rottenController;
  final TextEditingController underRipeController;
  final InputDecoration Function(String label, {String? suffix})
  fieldDecoration;

  const _FruitStatusSection({
    required this.expanded,
    required this.onToggle,
    required this.ripeController,
    required this.overRipeController,
    required this.rottenController,
    required this.underRipeController,
    required this.fieldDecoration,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: BoxDecoration(
        border: Border.all(
          color: expanded
              ? AppColors.darkGreen.withValues(alpha: 0.45)
              : Colors.grey.shade300,
        ),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        children: [
          // ── Header / toggle row ──────────────────────────────────────
          InkWell(
            borderRadius: const BorderRadius.vertical(top: Radius.circular(8)),
            onTap: onToggle,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(
                    Icons.bar_chart_rounded,
                    size: 18,
                    color: expanded
                        ? AppColors.darkGreen
                        : Colors.grey.shade600,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Fruit Status',
                      style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: expanded
                            ? AppColors.darkGreen
                            : Colors.grey.shade700,
                      ),
                    ),
                  ),
                  Icon(
                    expanded
                        ? Icons.keyboard_arrow_up
                        : Icons.keyboard_arrow_down,
                    size: 20,
                    color: expanded
                        ? AppColors.darkGreen
                        : Colors.grey.shade500,
                  ),
                ],
              ),
            ),
          ),

          // ── Expandable count fields ──────────────────────────────────
          if (expanded) ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 12),
              child: Column(
                children: [
                  // Row 1: Ripe + Over-ripe
                  Row(
                    children: [
                      Expanded(
                        child: _StatusCountField(
                          controller: ripeController,
                          label: 'Ripe',
                          color: AppColors.darkGreen,
                          fieldDecoration: fieldDecoration,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _StatusCountField(
                          controller: overRipeController,
                          label: 'Over-ripe',
                          color: Colors.orange.shade700,
                          fieldDecoration: fieldDecoration,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  // Row 2: Rotten + Under-ripe
                  Row(
                    children: [
                      Expanded(
                        child: _StatusCountField(
                          controller: rottenController,
                          label: 'Rotten',
                          color: Colors.red.shade700,
                          fieldDecoration: fieldDecoration,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: _StatusCountField(
                          controller: underRipeController,
                          label: 'Under-ripe',
                          color: Colors.blue.shade600,
                          fieldDecoration: fieldDecoration,
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }
}

/// Single count text field used inside [_FruitStatusSection].
class _StatusCountField extends StatelessWidget {
  final TextEditingController controller;
  final String label;
  final Color color;
  final InputDecoration Function(String label, {String? suffix})
  fieldDecoration;

  const _StatusCountField({
    required this.controller,
    required this.label,
    required this.color,
    required this.fieldDecoration,
  });

  @override
  Widget build(BuildContext context) {
    return TextField(
      controller: controller,
      keyboardType: TextInputType.number,
      decoration: fieldDecoration(
        label,
      ).copyWith(labelStyle: TextStyle(color: color, fontSize: 13)),
    );
  }
}

// =============================================================================
// PLOT SEARCH SHEET
// =============================================================================

class _PlotSearchSheet extends StatefulWidget {
  final List<PlotData> plots;
  final void Function(PlotData) onSelected;

  /// Called when the user taps "Show All" — navigates the map to the full
  /// extent of all plots using the same zoom/camera mechanism as plot search.
  final VoidCallback onShowAll;

  /// Called after a plot's ripe status changes so the map overlay updates.
  final void Function(String plotName, bool isRipe) onPlotRipeChanged;

  const _PlotSearchSheet({
    required this.plots,
    required this.onSelected,
    required this.onShowAll,
    required this.onPlotRipeChanged,
  });

  @override
  State<_PlotSearchSheet> createState() => _PlotSearchSheetState();
}

class _PlotSearchSheetState extends State<_PlotSearchSheet> {
  final _searchController = TextEditingController();
  final Map<String, List<PlotData>> _queryCache = {};
  List<PlotData> _allSortedPlots = const [];
  List<PlotData> _results = const [];

  // Set of plot names that are currently marked ripe — loaded from DB on open
  // and updated optimistically when the user confirms a status change.
  Set<String> _ripeNames = {};

  @override
  void initState() {
    super.initState();
    _syncSortedPlots();
    _searchController.addListener(_onQueryChanged);
    _loadRipeNames();
  }

  @override
  void didUpdateWidget(covariant _PlotSearchSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.plots, widget.plots)) {
      _queryCache.clear();
      _syncSortedPlots();
      _onQueryChanged();
    }
  }

  void _syncSortedPlots() {
    _allSortedPlots = List.of(widget.plots)
      ..sort((a, b) => a.name.compareTo(b.name));
    _results = List.of(_allSortedPlots);
  }

  Future<void> _loadRipeNames() async {
    final names = await PlotRipeService.instance.getRipeNames();
    if (mounted) setState(() => _ripeNames = names);
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  void _onQueryChanged() {
    final q = _searchController.text.trim().toLowerCase();
    if (q.isEmpty) {
      if (_results.isNotEmpty && _results.length == _allSortedPlots.length) {
        return;
      }
      setState(() {
        _results = List.of(_allSortedPlots);
      });
      return;
    }

    final cached = _queryCache[q];
    if (cached != null) {
      if (identical(_results, cached)) return;
      setState(() => _results = List.of(cached));
      return;
    }

    setState(() {
      final list = _allSortedPlots
          .where((p) => p.name.toLowerCase().contains(q))
          .toList(growable: false);
      _queryCache[q] = list;
      _results = list;
    });
  }

  Future<void> _toggleRipe(PlotData plot) async {
    final isCurrentlyRipe = _ripeNames.contains(plot.name);
    final nextRipe = !isCurrentlyRipe;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(nextRipe ? 'Mark plot as ripe?' : 'Mark plot as unripe?'),
        content: Text(
          'Plot ${plot.name} will be marked as '
          '${nextRipe ? 'ripe' : 'unripe'}.',
          style: const TextStyle(fontSize: 14),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('NO'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            style: TextButton.styleFrom(foregroundColor: Colors.red),
            child: Text(nextRipe ? 'MARK RIPE' : 'MARK UNRIPE'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    await PlotRipeService.instance.setRipe(plot.name, ripe: nextRipe);
    if (mounted) {
      setState(() {
        if (nextRipe) {
          _ripeNames.add(plot.name);
        } else {
          _ripeNames.remove(plot.name);
        }
      });
      widget.onPlotRipeChanged(plot.name, nextRipe);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        minChildSize: 0.4,
        maxChildSize: 0.92,
        builder: (_, scrollController) {
          return Column(
            children: [
              // ── drag handle ──────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 8),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

              // ── header ───────────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 16, 12),
                child: Row(
                  children: [
                    const Icon(
                      Icons.search,
                      color: AppColors.darkGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    const Text(
                      'Search Plots',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: AppColors.nearBlack,
                      ),
                    ),
                    const Spacer(),
                    // ── Show All button ────────────────────────────────────
                    TextButton.icon(
                      onPressed: widget.onShowAll,
                      icon: const Icon(
                        Icons.fit_screen,
                        size: 16,
                        color: AppColors.darkGreen,
                      ),
                      label: const Text(
                        'Show All',
                        style: TextStyle(
                          fontSize: 13,
                          color: AppColors.darkGreen,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),

              // ── search field ─────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                child: TextField(
                  controller: _searchController,
                  textCapitalization: TextCapitalization.characters,
                  decoration: InputDecoration(
                    hintText: 'e.g. IN24, A10, AN3…',
                    prefixIcon: const Icon(
                      Icons.search,
                      color: AppColors.darkGreen,
                    ),
                    suffixIcon: _searchController.text.isNotEmpty
                        ? IconButton(
                            icon: const Icon(Icons.clear, size: 18),
                            onPressed: () {
                              _searchController.clear();
                            },
                          )
                        : null,
                    filled: true,
                    fillColor: AppColors.cream,
                    contentPadding: const EdgeInsets.symmetric(
                      horizontal: 16,
                      vertical: 12,
                    ),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide.none,
                    ),
                    focusedBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: const BorderSide(
                        color: AppColors.darkGreen,
                        width: 1.5,
                      ),
                    ),
                  ),
                ),
              ),

              // ── result count ─────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 6),
                child: Row(
                  children: [
                    Text(
                      '${_results.length} plot${_results.length == 1 ? '' : 's'} found',
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.grey.shade500,
                      ),
                    ),
                  ],
                ),
              ),

              const Divider(height: 1),

              // ── list ─────────────────────────────────────────────────────
              Expanded(
                child: _results.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(32),
                          child: Text(
                            'No plots match "${_searchController.text}"',
                            style: TextStyle(
                              color: Colors.grey.shade500,
                              fontSize: 14,
                            ),
                            textAlign: TextAlign.center,
                          ),
                        ),
                      )
                    : ListView.separated(
                        controller: scrollController,
                        itemCount: _results.length,
                        separatorBuilder: (_, __) =>
                            const Divider(height: 1, indent: 16),
                        itemBuilder: (_, i) {
                          final plot = _results[i];
                          return ListTile(
                            leading: Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: AppColors.softGreen.withValues(
                                  alpha: 0.3,
                                ),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Icon(
                                Icons.crop_square,
                                color: AppColors.darkGreen,
                                size: 20,
                              ),
                            ),
                            title: Text(
                              plot.name,
                              style: const TextStyle(
                                fontWeight: FontWeight.w700,
                                fontSize: 14,
                                color: AppColors.nearBlack,
                              ),
                            ),
                            subtitle: Text(
                              '${plot.centroid.latitude.toStringAsFixed(4)}, '
                              '${plot.centroid.longitude.toStringAsFixed(4)}',
                              style: TextStyle(
                                fontSize: 11,
                                color: Colors.grey.shade500,
                              ),
                            ),
                            trailing: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                // ── Ripe button ───────────────────────────
                                GestureDetector(
                                  onTap: () => _toggleRipe(plot),
                                  child: Container(
                                    width: 32,
                                    height: 32,
                                    alignment: Alignment.center,
                                    child: _ripeNames.contains(plot.name)
                                        ? const Icon(
                                            Icons.circle,
                                            color: Colors.red,
                                            size: 20,
                                          )
                                        : Icon(
                                            Icons.circle_outlined,
                                            color: Colors.grey.shade400,
                                            size: 20,
                                          ),
                                  ),
                                ),
                                const SizedBox(width: 2),
                                const Icon(
                                  Icons.chevron_right,
                                  color: AppColors.darkGreen,
                                ),
                              ],
                            ),
                            onTap: () => widget.onSelected(plot),
                          );
                        },
                      ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// =============================================================================
// COLLECTION DETAIL SHEET  (shown when a map pin is tapped)
// =============================================================================

// =============================================================================
// COLLECTION DETAIL SHEET  (shown when a map pin is tapped)
// =============================================================================
//
// Layout is unchanged for loggers — all existing information rows are
// preserved exactly.  Collectors additionally see a "Collected" action
// button at the bottom when the fruit has not yet been collected.
//
// The sheet is a StatefulWidget so it can reflect the optimistic collected
// state locally after the button is tapped (before the bottom sheet closes).

class _CollectionDetailSheet extends StatefulWidget {
  final FruitCollection collection;

  /// The role of the currently signed-in user.
  final UserRole role;

  /// Called when the collector taps "Collected", passing the counted qty.
  /// Null for loggers — the button is not rendered at all.
  final Future<void> Function(int? collectedQty, String? collectorCode)?
  onMarkCollected;

  const _CollectionDetailSheet({
    required this.collection,
    required this.role,
    this.onMarkCollected,
  });

  @override
  State<_CollectionDetailSheet> createState() => _CollectionDetailSheetState();
}

class _CollectionDetailSheetState extends State<_CollectionDetailSheet> {
  // Local optimistic flag — set to true immediately when the collector taps
  // the button so the sheet reflects the new state while the async DB write
  // is in flight (and before the sheet closes).
  bool _markingCollected = false;
  final _collectedQtyController = TextEditingController();
  final _collectorCodeController = TextEditingController();
  bool _editingCode = false; // true while the user is changing the code

  @override
  void initState() {
    super.initState();
    _loadCollectorCode();
  }

  Future<void> _loadCollectorCode() async {
    final saved = await CollectorCodeMemory.instance.load();
    if (saved != null && mounted) {
      setState(() {
        _collectorCodeController.text = saved;
        _editingCode = false;
      });
    }
  }

  @override
  void dispose() {
    _collectedQtyController.dispose();
    _collectorCodeController.dispose();
    super.dispose();
  }

  String _fmt(DateTime dt) {
    final d = dt.day.toString().padLeft(2, '0');
    final mo = dt.month.toString().padLeft(2, '0');
    final h = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    return '$d/$mo/${dt.year}  $h:$mi';
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.collection;
    final isFFB = c.fruitType == 'FFB';
    final pinColor = isFFB ? Colors.green : Colors.orange;
    final isCollector = widget.role == UserRole.collector;
    final alreadyCollected = c.isCollected || _markingCollected;

    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.all(Radius.circular(20)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // ── drag handle ──────────────────────────────────────────────────
          const SizedBox(height: 10),
          Container(
            width: 36,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.grey.shade300,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 14),

          // ── header row ───────────────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                // Symbology colour — matches the map pin colour exactly
                Container(
                  width: 20,
                  height: 20,
                  decoration: BoxDecoration(
                    color: pinColor,
                    shape: BoxShape.circle,
                    boxShadow: [
                      BoxShadow(
                        color: pinColor.withValues(alpha: 0.35),
                        blurRadius: 4,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 10),
                Text(
                  c.fruitType,
                  style: const TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: AppColors.nearBlack,
                  ),
                ),
                const Spacer(),
                // Show collected badge if already collected; otherwise sync status.
                if (alreadyCollected) ...[
                  const Icon(
                    Icons.check_circle,
                    size: 18,
                    color: AppColors.darkGreen,
                  ),
                  const SizedBox(width: 4),
                  const Text(
                    'Collected',
                    style: TextStyle(
                      fontSize: 12,
                      color: AppColors.darkGreen,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ] else ...[
                  Icon(
                    c.isSynced ? Icons.cloud_done : Icons.cloud_off,
                    size: 18,
                    color: c.isSynced ? AppColors.darkGreen : Colors.grey,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    c.isSynced ? 'Synced' : 'Not synced',
                    style: TextStyle(
                      fontSize: 12,
                      color: c.isSynced ? AppColors.darkGreen : Colors.grey,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 14),
          const Divider(height: 1, indent: 20, endIndent: 20),
          const SizedBox(height: 14),

          // ── detail rows — unchanged from logger view ──────────────────────
          _DetailRow(
            icon: Icons.numbers,
            label: 'Quantity',
            value: '${c.quantity}',
          ),
          _DetailRow(
            icon: Icons.scale,
            label: 'Weight',
            value: c.weightKg != null
                ? '${c.weightKg!.toStringAsFixed(1)} kg'
                : '—',
          ),
          _DetailRow(
            icon: Icons.schedule,
            label: 'Recorded',
            value: _fmt(c.timestamp),
          ),
          // Days on field — shown only when locationPickedAt was captured.
          // For collected fruit the count stops at collectedAt; for pending
          // fruit it counts up to today.
          if (c.locationPickedAt != null)
            _DetailRow(
              icon: Icons.hourglass_empty,
              label: 'Days on field',
              value: () {
                final end = (c.isCollected && c.collectedAt != null)
                    ? c.collectedAt!
                    : DateTime.now();
                final days = end.difference(c.locationPickedAt!).inDays;
                return days == 0
                    ? 'Less than a day'
                    : '$days day${days == 1 ? '' : 's'}';
              }(),
            ),
          _DetailRow(
            icon: Icons.location_on_outlined,
            label: 'Location',
            value:
                '${c.latitude.toStringAsFixed(5)}, ${c.longitude.toStringAsFixed(5)}',
          ),
          if (c.notes != null && c.notes!.isNotEmpty)
            _DetailRow(icon: Icons.notes, label: 'Notes', value: c.notes!),
          // ── Harvester code ──────────────────────────────────────────────
          if (c.harvesterCode != null && c.harvesterCode!.isNotEmpty)
            _DetailRow(
              icon: Icons.badge_outlined,
              label: 'Harvester',
              value: c.harvesterCode!,
            ),
          // ── Fruit status counts ─────────────────────────────────────────
          if (c.ripe != null ||
              c.overRipe != null ||
              c.rotten != null ||
              c.underRipe != null) ...[
            if (c.ripe != null)
              _DetailRow(
                icon: Icons.check_circle_outline,
                label: 'Ripe',
                value: '${c.ripe}',
              ),
            if (c.overRipe != null)
              _DetailRow(
                icon: Icons.warning_amber_outlined,
                label: 'Over-ripe',
                value: '${c.overRipe}',
              ),
            if (c.rotten != null)
              _DetailRow(
                icon: Icons.cancel_outlined,
                label: 'Rotten',
                value: '${c.rotten}',
              ),
            if (c.underRipe != null)
              _DetailRow(
                icon: Icons.hourglass_bottom_outlined,
                label: 'Under-ripe',
                value: '${c.underRipe}',
              ),
          ],
          // Show who collected and when if already collected.
          if (alreadyCollected && c.collectedBy != null)
            _DetailRow(
              icon: Icons.person_outline,
              label: 'Collector',
              value: c.collectedBy!,
            ),
          if (alreadyCollected && c.collectedAt != null)
            _DetailRow(
              icon: Icons.event_available,
              label: 'Collected',
              value: _fmt(c.collectedAt!),
            ),

          // ── Collector action — ONLY visible to collectors ─────────────────
          // The button is not present in the widget tree for loggers at all;
          // it is not merely disabled.
          if (isCollector) ...[
            const Divider(height: 1, indent: 20, endIndent: 20),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 6),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // ── Qty counted field (only when not yet collected) ──────
                  if (!alreadyCollected) ...[
                    TextField(
                      controller: _collectedQtyController,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: 'Qty collected (counted)',
                        hintText: 'Enter fruit count',
                        prefixIcon: const Icon(
                          Icons.numbers,
                          color: AppColors.darkGreen,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                        ),
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 12,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    // ── Collector code field ─────────────────────────────
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _collectorCodeController,
                            enabled:
                                _editingCode ||
                                _collectorCodeController.text.isEmpty,
                            textCapitalization: TextCapitalization.characters,
                            decoration: InputDecoration(
                              labelText: 'Collector code',
                              hintText: 'Enter collector ID',
                              prefixIcon: const Icon(
                                Icons.badge_outlined,
                                color: AppColors.darkGreen,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 12,
                              ),
                              // Show a lock icon when auto-filled and not editing.
                              suffixIcon:
                                  (!_editingCode &&
                                      _collectorCodeController.text.isNotEmpty)
                                  ? const Icon(
                                      Icons.lock_outline,
                                      size: 16,
                                      color: Colors.grey,
                                    )
                                  : null,
                            ),
                            onChanged: (_) => setState(() {}),
                          ),
                        ),
                        // Change button — only shown when a code is already filled in
                        if (!_editingCode &&
                            _collectorCodeController.text.isNotEmpty) ...[
                          const SizedBox(width: 8),
                          TextButton(
                            onPressed: () {
                              setState(() {
                                _editingCode = true;
                                _collectorCodeController.clear();
                              });
                            },
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.orange.shade700,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                            child: const Text(
                              'Change',
                              style: TextStyle(fontSize: 12),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 12),
                  ],
                  SizedBox(
                    width: double.infinity,
                    height: 48,
                    child: alreadyCollected
                        ? OutlinedButton.icon(
                            onPressed: null,
                            icon: const Icon(
                              Icons.check_circle_outline,
                              color: AppColors.darkGreen,
                            ),
                            label: const Text(
                              'Already collected',
                              style: TextStyle(color: AppColors.darkGreen),
                            ),
                            style: OutlinedButton.styleFrom(
                              side: const BorderSide(
                                color: AppColors.darkGreen,
                              ),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                          )
                        : ElevatedButton.icon(
                            onPressed: _markingCollected
                                ? null
                                : () async {
                                    setState(() => _markingCollected = true);
                                    final qtyText = _collectedQtyController.text
                                        .trim();
                                    final qty = int.tryParse(qtyText);
                                    final code = _collectorCodeController.text
                                        .trim();
                                    if (code.isNotEmpty) {
                                      await CollectorCodeMemory.instance.save(
                                        code,
                                      );
                                    }
                                    await widget.onMarkCollected?.call(
                                      qty,
                                      code.isEmpty ? null : code,
                                    );
                                    if (mounted) {
                                      setState(() => _markingCollected = false);
                                    }
                                  },
                            icon: _markingCollected
                                ? const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: Colors.white,
                                    ),
                                  )
                                : const Icon(Icons.check_circle_outline),
                            label: Text(
                              _markingCollected ? 'Saving…' : 'Collected',
                            ),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: AppColors.darkGreen,
                              foregroundColor: Colors.white,
                              elevation: 2,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                          ),
                  ),
                ],
              ),
            ),
          ],

          const SizedBox(height: 20),
        ],
      ),
    );
  }
}

/// Single labelled row used inside [_CollectionDetailSheet].
class _DetailRow extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;

  const _DetailRow({
    required this.icon,
    required this.label,
    required this.value,
  });

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: AppColors.darkGreen),
          const SizedBox(width: 10),
          SizedBox(
            width: 72,
            child: Text(
              label,
              style: const TextStyle(
                fontSize: 13,
                color: Colors.grey,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: const TextStyle(
                fontSize: 13,
                color: AppColors.nearBlack,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// ROAD CONDITION SHEET
// =============================================================================
//
// Floating card sheet that lets any user view and edit the condition of a
// road segment.  Matches the visual style of _CollectionDetailSheet exactly:
// 12 px margin on all sides, 20 px rounded corners, drag handle pill.
//
// The three condition choices are presented as full-width radio-style tiles.
// Tapping Save persists the choice via RoadConditionService and re-colors
// the road on the map.

class _RoadConditionSheet extends StatefulWidget {
  final String roadId;
  final String? roadName;
  final RoadCondition initialCondition;

  /// Called when the user taps Save.  Receives the chosen condition.
  final Future<void> Function(RoadCondition condition) onSave;

  const _RoadConditionSheet({
    required this.roadId,
    this.roadName,
    required this.initialCondition,
    required this.onSave,
  });

  @override
  State<_RoadConditionSheet> createState() => _RoadConditionSheetState();
}

class _RoadConditionSheetState extends State<_RoadConditionSheet> {
  late RoadCondition _selected;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _selected = widget.initialCondition;
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.all(Radius.circular(20)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // ── drag handle ──────────────────────────────────────────────────
          const SizedBox(height: 10),
          Container(
            width: 36,
            height: 4,
            decoration: BoxDecoration(
              color: Colors.grey.shade300,
              borderRadius: BorderRadius.circular(2),
            ),
          ),
          const SizedBox(height: 14),

          // ── header ───────────────────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Row(
              children: [
                const Icon(
                  Icons.add_road,
                  size: 20,
                  color: AppColors.darkGreen,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    widget.roadName == null || widget.roadName!.isEmpty
                        ? 'Road ${widget.roadId}'
                        : '${widget.roadName} (${widget.roadId})',
                    style: const TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: AppColors.nearBlack,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: Text(
              'Road condition',
              style: TextStyle(fontSize: 13, color: Colors.grey.shade500),
            ),
          ),
          const SizedBox(height: 14),
          const Divider(height: 1, indent: 20, endIndent: 20),
          const SizedBox(height: 8),

          // ── condition tiles ───────────────────────────────────────────────
          for (final condition in RoadCondition.values)
            _ConditionTile(
              condition: condition,
              selected: _selected == condition,
              onTap: () => setState(() => _selected = condition),
            ),

          const SizedBox(height: 8),
          const Divider(height: 1, indent: 20, endIndent: 20),
          const SizedBox(height: 12),

          // ── save button ───────────────────────────────────────────────────
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 0),
            child: SizedBox(
              width: double.infinity,
              height: 48,
              child: ElevatedButton.icon(
                onPressed: _saving
                    ? null
                    : () async {
                        setState(() => _saving = true);
                        // Capture navigator before the async gap so the
                        // BuildContext is not used across an await boundary.
                        final nav = Navigator.of(context);
                        await widget.onSave(_selected);
                        if (!mounted) return;
                        nav.pop();
                      },
                icon: _saving
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.save_outlined),
                label: Text(_saving ? 'Saving…' : 'Save'),
                style: ElevatedButton.styleFrom(
                  backgroundColor: AppColors.darkGreen,
                  foregroundColor: Colors.white,
                  elevation: 2,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(8),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
        ],
      ),
    );
  }
}

/// Single condition option tile used inside [_RoadConditionSheet].
class _ConditionTile extends StatelessWidget {
  final RoadCondition condition;
  final bool selected;
  final VoidCallback onTap;

  const _ConditionTile({
    required this.condition,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final color = condition.strokeColor;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
        child: Row(
          children: [
            // Dashed line swatch — mirrors the road symbology exactly.
            // No border box, just the colored dashes on a transparent ground.
            SizedBox(
              width: 32,
              height: 28,
              child: CustomPaint(painter: _DashLinePainter(color: color)),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Text(
                condition.label,
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                  color: selected ? AppColors.nearBlack : Colors.grey.shade700,
                ),
              ),
            ),
            // Radio dot
            Container(
              width: 20,
              height: 20,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? AppColors.darkGreen : Colors.grey.shade400,
                  width: 2,
                ),
              ),
              child: selected
                  ? Center(
                      child: Container(
                        width: 10,
                        height: 10,
                        decoration: const BoxDecoration(
                          shape: BoxShape.circle,
                          color: AppColors.darkGreen,
                        ),
                      ),
                    )
                  : null,
            ),
          ],
        ),
      ),
    );
  }
}

/// Paints a short dashed line centred in its bounds, matching the road
/// symbology used on the map (two dashes with a gap between them).
class _DashLinePainter extends CustomPainter {
  final Color color;
  const _DashLinePainter({required this.color});

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    final y = size.height / 2;
    // Two dashes: each 9 px wide, separated by a 5 px gap, centred.
    const dashW = 9.0;
    const gap = 5.0;
    const total = dashW * 2 + gap;
    final startX = (size.width - total) / 2;

    canvas.drawLine(Offset(startX, y), Offset(startX + dashW, y), paint);
    canvas.drawLine(
      Offset(startX + dashW + gap, y),
      Offset(startX + dashW + gap + dashW, y),
      paint,
    );
  }

  @override
  bool shouldRepaint(_DashLinePainter old) => old.color != color;
}

// =============================================================================
// COLLECTIONS SHEET  (with delete + sync per row, sync-all button)
// =============================================================================

class _CollectionsSheet extends StatefulWidget {
  final List<FruitCollection> collections;
  final Future<void> Function(FruitCollection) onDelete;
  final Future<bool> Function(FruitCollection) onSync;
  final Future<List<FruitCollection>> Function() onSyncAll;
  final String Function(DateTime) formatDate;

  const _CollectionsSheet({
    required this.collections,
    required this.onDelete,
    required this.onSync,
    required this.onSyncAll,
    required this.formatDate,
  });

  @override
  State<_CollectionsSheet> createState() => _CollectionsSheetState();
}

class _CollectionsSheetState extends State<_CollectionsSheet> {
  late List<FruitCollection> _local;
  bool _syncingAll = false;

  @override
  void initState() {
    super.initState();
    // Take a local copy so the sheet can update its own list independently
    _local = List.of(widget.collections);
  }

  int get _unsyncedCount => _local.where((c) => !c.isSynced).length;

  @override
  Widget build(BuildContext context) {
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.55,
      minChildSize: 0.35,
      maxChildSize: 0.92,
      builder: (_, scrollController) {
        return Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: Column(
            children: [
              // ── drag handle ───────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 4),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

              // ── header row ───────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 8, 12, 8),
                child: Row(
                  children: [
                    const Icon(
                      Icons.list_alt,
                      color: AppColors.darkGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Text(
                      'Collections (${_local.length})',
                      style: const TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: AppColors.nearBlack,
                      ),
                    ),
                    const Spacer(),

                    // ── Sync All button ─────────────────────────────────────
                    if (_unsyncedCount > 0)
                      TextButton.icon(
                        onPressed: _syncingAll
                            ? null
                            : () async {
                                setState(() => _syncingAll = true);
                                try {
                                  final refreshed = await widget.onSyncAll();
                                  if (mounted) {
                                    setState(() => _local = refreshed);
                                  }
                                } finally {
                                  if (mounted) {
                                    setState(() => _syncingAll = false);
                                  }
                                }
                              },
                        icon: _syncingAll
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.cloud_upload, size: 16),
                        label: Text(
                          'Sync all ($_unsyncedCount)',
                          style: const TextStyle(fontSize: 12),
                        ),
                        style: TextButton.styleFrom(
                          foregroundColor: AppColors.darkGreen,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 10,
                            vertical: 6,
                          ),
                        ),
                      ),

                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
              ),

              const Divider(height: 1),

              // ── list ─────────────────────────────────────────────────────
              Expanded(
                child: _local.isEmpty
                    ? const Center(
                        child: Padding(
                          padding: EdgeInsets.all(32),
                          child: Text(
                            'No collections yet.\nLong-press the map to add one.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: Colors.grey, fontSize: 14),
                          ),
                        ),
                      )
                    : ListView.separated(
                        controller: scrollController,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 0,
                          vertical: 4,
                        ),
                        itemCount: _local.length,
                        separatorBuilder: (_, __) =>
                            const Divider(height: 1, indent: 16),
                        itemBuilder: (_, i) {
                          final c = _local[i];
                          final isLoose = c.fruitType == 'Loose Fruit';
                          return Dismissible(
                            key: ValueKey(c.id),
                            direction: DismissDirection.endToStart,
                            background: Container(
                              alignment: Alignment.centerRight,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 20,
                              ),
                              color: Colors.red.shade600,
                              child: const Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  Icon(
                                    Icons.delete_outline,
                                    color: Colors.white,
                                    size: 26,
                                  ),
                                  SizedBox(height: 4),
                                  Text(
                                    'Delete',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            confirmDismiss: (_) async {
                              // Let the parent handle the confirmation dialog
                              await widget.onDelete(c);
                              return false; // parent already removed from state
                            },
                            child: ListTile(
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 16,
                                vertical: 4,
                              ),
                              leading: Container(
                                width: 12,
                                height: 12,
                                margin: const EdgeInsets.only(top: 4),
                                decoration: BoxDecoration(
                                  shape: BoxShape.circle,
                                  color: isLoose
                                      ? Colors.orange
                                      : AppColors.darkGreen,
                                ),
                              ),
                              title: Row(
                                children: [
                                  Text(
                                    c.fruitType,
                                    style: const TextStyle(
                                      fontWeight: FontWeight.w700,
                                      fontSize: 14,
                                      color: AppColors.nearBlack,
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  // qty badge
                                  _Badge(
                                    label: 'Qty: ${c.quantity}',
                                    bg: AppColors.cream,
                                    fg: AppColors.darkGreen,
                                  ),
                                  if (isLoose && c.weightKg != null) ...[
                                    const SizedBox(width: 6),
                                    _Badge(
                                      label:
                                          '${c.weightKg!.toStringAsFixed(1)} kg',
                                      bg: Colors.orange.shade50,
                                      fg: Colors.orange.shade800,
                                    ),
                                  ],
                                  const SizedBox(width: 6),
                                  // synced indicator
                                  if (c.isSynced)
                                    const Icon(
                                      Icons.cloud_done,
                                      color: AppColors.darkGreen,
                                      size: 14,
                                    )
                                  else
                                    const Icon(
                                      Icons.cloud_off,
                                      color: Colors.grey,
                                      size: 14,
                                    ),
                                ],
                              ),
                              subtitle: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '${c.latitude.toStringAsFixed(5)}, '
                                    '${c.longitude.toStringAsFixed(5)}',
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Colors.grey.shade600,
                                    ),
                                  ),
                                  Text(
                                    widget.formatDate(c.timestamp),
                                    style: TextStyle(
                                      fontSize: 11,
                                      color: Colors.grey.shade500,
                                    ),
                                  ),
                                ],
                              ),
                              // Sync button on the right
                              trailing: c.isSynced
                                  ? null
                                  : IconButton(
                                      icon: const Icon(
                                        Icons.cloud_upload,
                                        color: AppColors.darkGreen,
                                        size: 20,
                                      ),
                                      tooltip: 'Mark as synced',
                                      onPressed: () async {
                                        final synced = await widget.onSync(c);
                                        if (mounted && synced) {
                                          setState(() {
                                            final idx = _local.indexWhere(
                                              (x) => x.id == c.id,
                                            );
                                            if (idx != -1) {
                                              _local[idx] = _local[idx]
                                                  .copyWith(isSynced: true);
                                            }
                                          });
                                        }
                                      },
                                    ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// Tiny reusable pill badge used inside the collections sheet
class _Badge extends StatelessWidget {
  final String label;
  final Color bg;
  final Color fg;

  const _Badge({required this.label, required this.bg, required this.fg});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(
        label,
        style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: fg),
      ),
    );
  }
}

// =============================================================================
// IMPORTED LAYER METADATA
// =============================================================================

/// Lightweight record tracking every KML layer imported during the session.
class _ImportedLayerMeta {
  final String layerId;
  final String name;
  final int featureCount;
  final Color color;
  final bool visible;

  const _ImportedLayerMeta({
    required this.layerId,
    required this.name,
    required this.featureCount,
    required this.color,
    required this.visible,
  });

  _ImportedLayerMeta copyWith({bool? visible}) => _ImportedLayerMeta(
    layerId: layerId,
    name: name,
    featureCount: featureCount,
    color: color,
    visible: visible ?? this.visible,
  );
}

// =============================================================================
// FEATURES PANEL
// =============================================================================

class _FeaturesPanel extends StatefulWidget {
  final MapSpaceMapEngine? engine;

  /// Layer ids that belong to the built-in YOP plot groups.
  final List<String> plotLayerIds;

  /// KML layers imported by the user.
  final List<_ImportedLayerMeta> importedLayers;

  final void Function(String layerId, bool visible) onToggleLayer;
  final void Function(String layerId) onZoomToLayer;
  final VoidCallback onImportKml;
  final VoidCallback onShowAll;

  const _FeaturesPanel({
    required this.engine,
    required this.plotLayerIds,
    required this.importedLayers,
    required this.onToggleLayer,
    required this.onZoomToLayer,
    required this.onImportKml,
    required this.onShowAll,
  });

  @override
  State<_FeaturesPanel> createState() => _FeaturesPanelState();
}

class _FeaturesPanelState extends State<_FeaturesPanel> {
  // Local visibility map so the panel updates immediately on toggle.
  late Map<String, bool> _visMap;
  int? _cachedPlotFeatureCount;
  List<String>? _lastPlotLayerIds;
  MapSpaceMapEngine? _lastEngine;

  @override
  void initState() {
    super.initState();
    _visMap = {};
    final engine = widget.engine;
    if (engine != null) {
      for (final l in engine.layerManager.layers) {
        _visMap[l.id] = l.visible;
      }
    }
  }

  int get _plotFeatureCount {
    final engine = widget.engine;
    final allPlotIds = widget.plotLayerIds;
    if (engine == null || allPlotIds.isEmpty) {
      return 0;
    }
    if (_lastEngine == engine &&
        _lastPlotLayerIds != null &&
        _lastPlotLayerIds!.length == allPlotIds.length &&
        _lastPlotLayerIds!.every((id) => allPlotIds.contains(id))) {
      return _cachedPlotFeatureCount ?? 0;
    }

    _lastEngine = engine;
    _lastPlotLayerIds = List<String>.unmodifiable(allPlotIds);
    int total = 0;
    for (final id in allPlotIds) {
      final l = engine.layerManager.findById(id);
      if (l != null && l is VectorMapLayer) {
        total += l.features.length;
      }
    }
    _cachedPlotFeatureCount = total;
    return total;
  }

  void _toggle(String layerId) {
    final next = !(_visMap[layerId] ?? true);
    setState(() => _visMap[layerId] = next);
    widget.onToggleLayer(layerId, next);
  }

  @override
  Widget build(BuildContext context) {
    // ── Determine plot group visibility (all-on / all-off) ────────────────
    final allPlotIds = widget.plotLayerIds;
    final plotsVisible =
        allPlotIds.isEmpty || allPlotIds.any((id) => _visMap[id] ?? true);

    // Feature count from engine
    final plotFeatureCount = _plotFeatureCount;

    return Container(
      decoration: const BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.55,
        minChildSize: 0.35,
        maxChildSize: 0.90,
        builder: (_, scrollController) {
          return Column(
            children: [
              // ── Drag handle ───────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 8),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

              // ── Header ────────────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 8, 10),
                child: Row(
                  children: [
                    const Icon(
                      Icons.layers_outlined,
                      color: AppColors.darkGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    const Text(
                      'Map Features',
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: AppColors.nearBlack,
                      ),
                    ),
                    const Spacer(),
                    // Import KML button
                    TextButton.icon(
                      onPressed: widget.onImportKml,
                      icon: const Icon(
                        Icons.add,
                        size: 16,
                        color: AppColors.darkGreen,
                      ),
                      label: const Text(
                        'Import KML',
                        style: TextStyle(
                          fontSize: 13,
                          color: AppColors.darkGreen,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      style: TextButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 4,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                      onPressed: () => Navigator.pop(context),
                    ),
                  ],
                ),
              ),

              const Divider(height: 1),

              // ── Layer list ────────────────────────────────────────────────
              Expanded(
                child: ListView(
                  controller: scrollController,
                  children: [
                    // ── Plot polygons group ────────────────────────────────
                    _FeatureGroupTile(
                      icon: Icons.crop_square,
                      iconColor: const Color(0xFF558B2F),
                      title: 'Plot Polygons',
                      subtitle: '$plotFeatureCount plots · YOP colour-coded',
                      visible: plotsVisible,
                      onToggle: () {
                        final next = !plotsVisible;
                        for (final id in allPlotIds) {
                          setState(() => _visMap[id] = next);
                          widget.onToggleLayer(id, next);
                        }
                      },
                      onZoom: widget.onShowAll,
                    ),

                    if (widget.importedLayers.isNotEmpty) ...[
                      const Divider(height: 1, indent: 16),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                        child: Text(
                          'IMPORTED LAYERS',
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w700,
                            color: Colors.grey.shade500,
                            letterSpacing: 0.8,
                          ),
                        ),
                      ),
                      for (final meta in widget.importedLayers)
                        _FeatureGroupTile(
                          icon: Icons.polyline,
                          iconColor: meta.color,
                          title: meta.name,
                          subtitle:
                              '${meta.featureCount} feature${meta.featureCount == 1 ? '' : 's'}',
                          visible: _visMap[meta.layerId] ?? meta.visible,
                          onToggle: () => _toggle(meta.layerId),
                          onZoom: () => widget.onZoomToLayer(meta.layerId),
                        ),
                    ],

                    if (widget.importedLayers.isEmpty)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
                        child: Text(
                          'Tap "Import KML" above to add more feature layers.',
                          style: TextStyle(
                            fontSize: 13,
                            color: Colors.grey.shade500,
                          ),
                        ),
                      ),

                    const SizedBox(height: 16),
                  ],
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

// =============================================================================
// FEATURE GROUP TILE
// =============================================================================

class _FeatureGroupTile extends StatelessWidget {
  final IconData icon;
  final Color iconColor;
  final String title;
  final String subtitle;
  final bool visible;
  final VoidCallback onToggle;
  final VoidCallback onZoom;

  const _FeatureGroupTile({
    required this.icon,
    required this.iconColor,
    required this.title,
    required this.subtitle,
    required this.visible,
    required this.onToggle,
    required this.onZoom,
  });

  @override
  Widget build(BuildContext context) {
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      leading: Container(
        width: 38,
        height: 38,
        decoration: BoxDecoration(
          color: iconColor.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(icon, color: iconColor, size: 20),
      ),
      title: Text(
        title,
        style: TextStyle(
          fontWeight: FontWeight.w600,
          fontSize: 14,
          color: visible ? AppColors.nearBlack : Colors.grey.shade400,
        ),
      ),
      subtitle: Text(
        subtitle,
        style: TextStyle(
          fontSize: 11,
          color: visible ? Colors.grey.shade500 : Colors.grey.shade400,
        ),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          // Zoom-to button
          IconButton(
            icon: const Icon(Icons.fit_screen, size: 20),
            color: AppColors.darkGreen,
            tooltip: 'Zoom to layer',
            onPressed: onZoom,
          ),
          // Eye toggle
          IconButton(
            icon: Icon(
              visible ? Icons.visibility : Icons.visibility_off,
              size: 22,
              color: visible ? AppColors.darkGreen : Colors.grey.shade400,
            ),
            tooltip: visible ? 'Hide layer' : 'Show layer',
            onPressed: onToggle,
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// DATA TABLE SHEET
// =============================================================================
//
// Filterable full-dataset view of all fruit collection records.
// Available to both Logger and Collector — no write operations are exposed.
//
// Columns: Date Logged | Fruit Type | Plot | Qty | Status
//
// Filters:
//   • Fruit type  — All / FFB / Loose Fruit
//   • Plot        — All / any plot name present in the records
//   • Date range  — from / to (inclusive, based on collectionDate)
//   • Status      — All / Not Collected / Collected
//
// The sheet reads directly from the [collections] list passed in — the same
// list that drives the map markers.  No second database or cache is used.
// Filtering is purely in-memory and does not affect the map display.

enum _StatusFilter { all, notCollected, collected }

enum _CollectorSort { date, qtyLogged, qtyCollected, difference }

enum _LoggerSort { date, type, plot, qty, status, days }

enum _HarvesterSort { code, qty }

class _DataTableSheet extends StatefulWidget {
  final List<FruitCollection> collections;
  final String Function(DateTime) formatDate;
  final UserRole role;

  /// Called when the user taps "Apply to Map" — receives the set of IDs that
  /// match the current filters so the map can hide everything else.
  final void Function(Set<String> ids) onApplyToMap;

  /// Called when the user taps "Clear Map Filter" — removes any active map
  /// filter so all (non-collected) pins are shown again.
  final VoidCallback onClearMapFilter;

  const _DataTableSheet({
    required this.collections,
    required this.formatDate,
    required this.role,
    required this.onApplyToMap,
    required this.onClearMapFilter,
  });

  @override
  State<_DataTableSheet> createState() => _DataTableSheetState();
}

class _DataTableSheetState extends State<_DataTableSheet> {
  // ── Filter state ──────────────────────────────────────────────────────────
  String _fruitTypeFilter = 'All';
  String _plotFilter = 'All Plots';
  DateTime? _fromDate;
  DateTime? _toDate;
  _StatusFilter _statusFilter = _StatusFilter.all;

  // Sort — collector table only
  _CollectorSort _sortField = _CollectorSort.date;
  bool _sortAsc = false;

  /// Minimum days on field. Null = no minimum.
  int? _minDaysFilter;

  /// True while the current _filtered set has been applied to the map.
  bool _mapFilterApplied = false;

  // Sort for the logger table
  _LoggerSort _loggerSort = _LoggerSort.date;
  bool _loggerSortAsc = false;

  List<String>? _cachedPlotOptions;
  List<FruitCollection>? _cachedFiltered;
  List<FruitCollection>? _cachedSortedFiltered;
  DateTime? _nextMinDaysTransition;

  String? _lastFruitTypeFilter;
  String? _lastPlotFilter;
  DateTime? _lastFromDate;
  DateTime? _lastToDate;
  DateTime? _lastDefaultWeekStart;
  _StatusFilter? _lastStatusFilter;
  int? _lastMinDaysFilter;
  _LoggerSort? _lastLoggerSort;
  bool? _lastLoggerSortAsc;
  _CollectorSort? _lastCollectorSort;
  bool? _lastCollectorSortAsc;

  @override
  void didUpdateWidget(covariant _DataTableSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.collections, widget.collections)) {
      _cachedPlotOptions = null;
      _invalidateFiltered();
    }
  }

  void _invalidateFiltered() {
    _cachedFiltered = null;
    _cachedSortedFiltered = null;
    _nextMinDaysTransition = null;
    _lastFruitTypeFilter = null;
    _lastPlotFilter = null;
    _lastFromDate = null;
    _lastToDate = null;
    _lastDefaultWeekStart = null;
    _lastStatusFilter = null;
    _lastMinDaysFilter = null;
    _lastLoggerSort = null;
    _lastLoggerSortAsc = null;
    _lastCollectorSort = null;
    _lastCollectorSortAsc = null;
  }

  // ── Derived data ──────────────────────────────────────────────────────────

  /// Sorted unique plot names from ALL records (for the plot filter dropdown).
  List<String> get _plotOptions {
    return _cachedPlotOptions ??= _buildPlotOptions();
  }

  List<String> _buildPlotOptions() {
    final names =
        widget.collections
            .map((c) => c.plotName)
            .whereType<String>()
            .toSet()
            .toList()
          ..sort();
    return ['All Plots', ...names];
  }

  /// Filtered and sorted records for the table.
  List<FruitCollection> get _filtered {
    final defaultWeekStart = _currentWeekStart;
    if (_minDaysFilter != null &&
        _nextMinDaysTransition != null &&
        !DateTime.now().isBefore(_nextMinDaysTransition!)) {
      _invalidateFiltered();
    }
    if (_cachedFiltered != null &&
        _lastFruitTypeFilter == _fruitTypeFilter &&
        _lastPlotFilter == _plotFilter &&
        _lastFromDate == _fromDate &&
        _lastToDate == _toDate &&
        _lastDefaultWeekStart == defaultWeekStart &&
        _lastStatusFilter == _statusFilter &&
        _lastMinDaysFilter == _minDaysFilter &&
        _lastLoggerSort == _loggerSort &&
        _lastLoggerSortAsc == _loggerSortAsc) {
      return _cachedFiltered!;
    }
    _lastFruitTypeFilter = _fruitTypeFilter;
    _lastPlotFilter = _plotFilter;
    _lastFromDate = _fromDate;
    _lastToDate = _toDate;
    _lastDefaultWeekStart = defaultWeekStart;
    _lastStatusFilter = _statusFilter;
    _lastMinDaysFilter = _minDaysFilter;
    _lastLoggerSort = _loggerSort;
    _lastLoggerSortAsc = _loggerSortAsc;
    _cachedSortedFiltered = null;
    return _cachedFiltered = _buildFiltered();
  }

  List<FruitCollection> _buildFiltered() {
    _nextMinDaysTransition = null;
    final hasDateFilter = _fromDate != null || _toDate != null;
    final currentWeekStart = _currentWeekStart;
    final currentWeekEnd = currentWeekStart.add(const Duration(days: 4));
    final filtered = widget.collections
        .where((c) {
          // Fruit type filter
          if (_fruitTypeFilter != 'All' && c.fruitType != _fruitTypeFilter) {
            return false;
          }
          // Plot filter
          if (_plotFilter != 'All Plots') {
            if ((c.plotName ?? '') != _plotFilter) return false;
          }
          // Date range filter (inclusive on both ends, compared by date only)
          if (_fromDate != null) {
            final from = DateTime(
              _fromDate!.year,
              _fromDate!.month,
              _fromDate!.day,
            );
            final ts = DateTime(
              c.timestamp.year,
              c.timestamp.month,
              c.timestamp.day,
            );
            if (ts.isBefore(from)) return false;
          }
          if (_toDate != null) {
            final to = DateTime(_toDate!.year, _toDate!.month, _toDate!.day);
            final ts = DateTime(
              c.timestamp.year,
              c.timestamp.month,
              c.timestamp.day,
            );
            if (ts.isAfter(to)) return false;
          }
          if (!hasDateFilter) {
            final ts = DateTime(
              c.timestamp.year,
              c.timestamp.month,
              c.timestamp.day,
            );
            if (ts.isBefore(currentWeekStart) || ts.isAfter(currentWeekEnd)) {
              return false;
            }
          }
          // Status filter
          if (_statusFilter == _StatusFilter.collected && !c.isCollected) {
            return false;
          }
          if (_statusFilter == _StatusFilter.notCollected && c.isCollected) {
            return false;
          }
          // Days-on-field minimum filter
          if (_minDaysFilter != null) {
            final ref = c.locationPickedAt ?? c.timestamp;
            final now = DateTime.now();
            final eligibleAt = ref.add(Duration(days: _minDaysFilter!));
            if (eligibleAt.isAfter(now) &&
                (_nextMinDaysTransition == null ||
                    eligibleAt.isBefore(_nextMinDaysTransition!))) {
              _nextMinDaysTransition = eligibleAt;
            }
            final days = now.difference(ref).inDays;
            if (days < _minDaysFilter!) return false;
          }
          return true;
        })
        .toList(growable: false);

    filtered.sort((a, b) {
      int cmp;
      switch (_loggerSort) {
        case _LoggerSort.date:
          cmp = a.timestamp.compareTo(b.timestamp);
          break;
        case _LoggerSort.type:
          cmp = a.fruitType.compareTo(b.fruitType);
          break;
        case _LoggerSort.plot:
          cmp = (a.plotName ?? '').compareTo(b.plotName ?? '');
          break;
        case _LoggerSort.qty:
          cmp = a.quantity.compareTo(b.quantity);
          break;
        case _LoggerSort.status:
          cmp = (a.isCollected ? 1 : 0).compareTo(b.isCollected ? 1 : 0);
          break;
        case _LoggerSort.days:
          final aRef = a.locationPickedAt ?? a.timestamp;
          final bRef = b.locationPickedAt ?? b.timestamp;
          cmp = aRef.compareTo(bRef);
          break;
      }
      return _loggerSortAsc ? cmp : -cmp;
    });
    return filtered;
  }

  bool get _filtersActive =>
      _fruitTypeFilter != 'All' ||
      _plotFilter != 'All Plots' ||
      _fromDate != null ||
      _toDate != null ||
      _statusFilter != _StatusFilter.all ||
      _minDaysFilter != null;

  // ── Helpers ───────────────────────────────────────────────────────────────

  DateTime get _currentWeekStart {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return today.subtract(Duration(days: today.weekday - DateTime.monday));
  }

  /// Sorted version of _filtered for the collector table.
  List<FruitCollection> get _sortedFiltered {
    if (_cachedSortedFiltered != null &&
        _lastCollectorSort == _sortField &&
        _lastCollectorSortAsc == _sortAsc &&
        _lastFruitTypeFilter == _fruitTypeFilter &&
        _lastPlotFilter == _plotFilter &&
        _lastFromDate == _fromDate &&
        _lastToDate == _toDate &&
        _lastStatusFilter == _statusFilter &&
        _lastMinDaysFilter == _minDaysFilter) {
      return _cachedSortedFiltered!;
    }
    _lastCollectorSort = _sortField;
    _lastCollectorSortAsc = _sortAsc;
    return _cachedSortedFiltered = _buildSortedFiltered();
  }

  List<FruitCollection> _buildSortedFiltered() {
    final list = List<FruitCollection>.of(_filtered, growable: false);
    list.sort((a, b) {
      int cmp;
      switch (_sortField) {
        case _CollectorSort.date:
          final ad = a.isCollected
              ? (a.collectedAt ?? a.timestamp)
              : a.timestamp;
          final bd = b.isCollected
              ? (b.collectedAt ?? b.timestamp)
              : b.timestamp;
          cmp = ad.compareTo(bd);
          break;
        case _CollectorSort.qtyLogged:
          cmp = a.quantity.compareTo(b.quantity);
          break;
        case _CollectorSort.qtyCollected:
          cmp = (a.collectedQty ?? 0).compareTo(b.collectedQty ?? 0);
          break;
        case _CollectorSort.difference:
          final da = (a.collectedQty ?? 0) - a.quantity;
          final db2 = (b.collectedQty ?? 0) - b.quantity;
          cmp = da.compareTo(db2);
          break;
      }
      return _sortAsc ? cmp : -cmp;
    });
    return list;
  }

  void _toggleSort(_CollectorSort field) {
    setState(() {
      if (_sortField == field) {
        _sortAsc = !_sortAsc;
      } else {
        _sortField = field;
        _sortAsc = false;
      }
      _cachedSortedFiltered = null;
    });
  }

  void _toggleLoggerSort(_LoggerSort field) {
    setState(() {
      if (_loggerSort == field) {
        _loggerSortAsc = !_loggerSortAsc;
      } else {
        _loggerSort = field;
        _loggerSortAsc = false;
      }
      _invalidateFiltered();
    });
  }

  Widget _loggerSortIcon(_LoggerSort field) {
    if (_loggerSort != field) return const SizedBox.shrink();
    return Icon(
      _loggerSortAsc ? Icons.arrow_upward : Icons.arrow_downward,
      size: 10,
      color: Colors.white,
    );
  }

  Widget _loggerHdr(
    String label,
    _LoggerSort field, {
    TextAlign align = TextAlign.left,
  }) {
    return InkWell(
      onTap: () => _toggleLoggerSort(field),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: align == TextAlign.right
            ? Alignment.centerRight
            : align == TextAlign.center
            ? Alignment.center
            : Alignment.centerLeft,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 2),
            _loggerSortIcon(field),
          ],
        ),
      ),
    );
  }

  void _resetFilters() {
    setState(() {
      _fruitTypeFilter = 'All';
      _plotFilter = 'All Plots';
      _fromDate = null;
      _toDate = null;
      _statusFilter = _StatusFilter.all;
      _minDaysFilter = null;
      _invalidateFiltered();
    });
    // Also clear the map filter so pins return to normal.
    if (_mapFilterApplied) {
      _mapFilterApplied = false;
      widget.onClearMapFilter();
    }
  }

  Future<void> _pickDate({required bool isFrom}) async {
    final initial = (isFrom ? _fromDate : _toDate) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(primary: AppColors.darkGreen),
        ),
        child: child!,
      ),
    );
    if (picked == null) return;
    setState(() {
      if (isFrom) {
        _fromDate = picked;
        // Ensure from ≤ to
        if (_toDate != null && picked.isAfter(_toDate!)) {
          _toDate = picked;
        }
      } else {
        _toDate = picked;
        if (_fromDate != null && picked.isBefore(_fromDate!)) {
          _fromDate = picked;
        }
      }
      _invalidateFiltered();
    });
  }

  String _shortDate(DateTime? dt) {
    if (dt == null) return 'Any';
    return '${dt.day.toString().padLeft(2, '0')}/'
        '${dt.month.toString().padLeft(2, '0')}/'
        '${dt.year}';
  }

  /// Date-only string for the table (no time component).
  String _dateOnly(DateTime dt) =>
      '${dt.day.toString().padLeft(2, '0')}/'
      '${dt.month.toString().padLeft(2, '0')}/'
      '${dt.year}';

  /// Days elapsed since the fruit was logged, shown as a string.
  /// Uses [locationPickedAt] when available, falls back to [timestamp].
  String _daysOnGround(FruitCollection c) {
    final ref = c.locationPickedAt ?? c.timestamp;
    final d = DateTime.now().difference(ref).inDays;
    return '$d';
  }

  /// Colour for the days counter: green (0–1), orange (2–3), red (4+).
  Color _daysColor(FruitCollection c) {
    final ref = c.locationPickedAt ?? c.timestamp;
    final d = DateTime.now().difference(ref).inDays;
    if (d <= 1) return AppColors.darkGreen;
    if (d <= 3) return Colors.orange.shade700;
    return Colors.red.shade700;
  }

  // ── Build ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final rows = _filtered;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      minChildSize: 0.5,
      maxChildSize: 0.97,
      builder: (_, scrollCtrl) {
        return Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: Column(
            children: [
              // ── Drag handle ───────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 6),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

              // ── Header ────────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
                child: Row(
                  children: [
                    const Icon(
                      Icons.table_chart_outlined,
                      color: AppColors.darkGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Data  (${rows.length} record${rows.length == 1 ? '' : 's'})',
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: AppColors.nearBlack,
                        ),
                      ),
                    ),
                    if (_filtersActive)
                      TextButton.icon(
                        onPressed: _resetFilters,
                        icon: const Icon(Icons.filter_alt_off, size: 16),
                        label: const Text(
                          'Reset',
                          style: TextStyle(fontSize: 12),
                        ),
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.orange.shade800,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                        ),
                      ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
              ),

              // ── Filter bar ────────────────────────────────────────────
              Container(
                color: AppColors.cream,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // Row 1: fruit type + status
                    Row(
                      children: [
                        // Fruit type chips
                        _FilterChip(
                          label: 'All',
                          selected: _fruitTypeFilter == 'All',
                          onTap: () => setState(() {
                            _fruitTypeFilter = 'All';
                            _invalidateFiltered();
                          }),
                        ),
                        const SizedBox(width: 6),
                        _FilterChip(
                          label: 'FFB',
                          selected: _fruitTypeFilter == 'FFB',
                          onTap: () => setState(() {
                            _fruitTypeFilter = 'FFB';
                            _invalidateFiltered();
                          }),
                        ),
                        const SizedBox(width: 6),
                        _FilterChip(
                          label: 'Loose Fruit',
                          selected: _fruitTypeFilter == 'Loose Fruit',
                          onTap: () => setState(() {
                            _fruitTypeFilter = 'Loose Fruit';
                            _invalidateFiltered();
                          }),
                        ),
                        const Spacer(),
                        // Status dropdown
                        DropdownButton<_StatusFilter>(
                          value: _statusFilter,
                          isDense: true,
                          underline: const SizedBox.shrink(),
                          style: const TextStyle(
                            fontSize: 12,
                            color: AppColors.nearBlack,
                            fontWeight: FontWeight.w500,
                          ),
                          items: const [
                            DropdownMenuItem(
                              value: _StatusFilter.all,
                              child: Text('All Status'),
                            ),
                            DropdownMenuItem(
                              value: _StatusFilter.notCollected,
                              child: Text('Not Collected'),
                            ),
                            DropdownMenuItem(
                              value: _StatusFilter.collected,
                              child: Text('Collected'),
                            ),
                          ],
                          onChanged: (v) {
                            if (v != null) {
                              setState(() {
                                _statusFilter = v;
                                _invalidateFiltered();
                              });
                            }
                          },
                        ),
                      ],
                    ),

                    const SizedBox(height: 8),

                    // Row 2: plot dropdown + date range
                    Row(
                      children: [
                        // Plot dropdown — fixed width so it doesn't consume the full row
                        SizedBox(
                          width: 130,
                          child: DropdownButton<String>(
                            value: _plotOptions.contains(_plotFilter)
                                ? _plotFilter
                                : 'All Plots',
                            isExpanded: true,
                            isDense: true,
                            underline: Container(
                              height: 1,
                              color: Colors.grey.shade300,
                            ),
                            style: const TextStyle(
                              fontSize: 12,
                              color: AppColors.nearBlack,
                              fontWeight: FontWeight.w500,
                            ),
                            items: _plotOptions
                                .map(
                                  (p) => DropdownMenuItem(
                                    value: p,
                                    child: Text(p),
                                  ),
                                )
                                .toList(),
                            onChanged: (v) {
                              if (v != null) {
                                setState(() {
                                  _plotFilter = v;
                                  _invalidateFiltered();
                                });
                              }
                            },
                          ),
                        ),
                        const SizedBox(width: 12),
                        const Spacer(),
                        // From date
                        GestureDetector(
                          onTap: () => _pickDate(isFrom: true),
                          child: _DateChip(
                            label: 'From',
                            value: _shortDate(_fromDate),
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            '–',
                            style: TextStyle(color: Colors.grey, fontSize: 12),
                          ),
                        ),
                        // To date
                        GestureDetector(
                          onTap: () => _pickDate(isFrom: false),
                          child: _DateChip(
                            label: 'To',
                            value: _shortDate(_toDate),
                          ),
                        ),
                      ],
                    ),

                    const SizedBox(height: 8),

                    // Row 3: days-on-field filter + Apply/Clear map buttons
                    Row(
                      children: [
                        // Days-on-field minimum filter
                        const Icon(
                          Icons.hourglass_empty,
                          size: 14,
                          color: AppColors.darkGreen,
                        ),
                        const SizedBox(width: 4),
                        const Text(
                          '≥',
                          style: TextStyle(
                            fontSize: 12,
                            color: AppColors.nearBlack,
                          ),
                        ),
                        const SizedBox(width: 4),
                        SizedBox(
                          width: 42,
                          height: 28,
                          child: TextField(
                            keyboardType: TextInputType.number,
                            textAlign: TextAlign.center,
                            style: const TextStyle(fontSize: 12),
                            decoration: InputDecoration(
                              isDense: true,
                              hintText: '0',
                              hintStyle: TextStyle(
                                fontSize: 11,
                                color: Colors.grey.shade400,
                              ),
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 6,
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(
                                  color: Colors.grey.shade300,
                                  width: 1,
                                ),
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(6),
                                borderSide: BorderSide(
                                  color: Colors.grey.shade300,
                                  width: 1,
                                ),
                              ),
                            ),
                            onChanged: (v) {
                              final parsed = int.tryParse(v.trim());
                              setState(() {
                                _minDaysFilter = (parsed != null && parsed > 0)
                                    ? parsed
                                    : null;
                                _invalidateFiltered();
                              });
                            },
                          ),
                        ),
                        const SizedBox(width: 4),
                        Text(
                          'days on field',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.grey.shade600,
                          ),
                        ),
                        const Spacer(),
                        // Apply to map button
                        if (!_mapFilterApplied)
                          TextButton.icon(
                            onPressed: () {
                              final ids = _filtered.map((c) => c.id).toSet();
                              setState(() => _mapFilterApplied = true);
                              widget.onApplyToMap(ids);
                            },
                            icon: const Icon(Icons.map_outlined, size: 14),
                            label: const Text(
                              'Apply to Map',
                              style: TextStyle(fontSize: 11),
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: AppColors.darkGreen,
                              backgroundColor: AppColors.darkGreen.withValues(
                                alpha: 0.08,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                        // Clear map filter button (replaces Apply when active)
                        if (_mapFilterApplied)
                          TextButton.icon(
                            onPressed: () {
                              setState(() => _mapFilterApplied = false);
                              widget.onClearMapFilter();
                            },
                            icon: const Icon(Icons.layers_clear, size: 14),
                            label: const Text(
                              'Clear Map Filter',
                              style: TextStyle(fontSize: 11),
                            ),
                            style: TextButton.styleFrom(
                              foregroundColor: Colors.orange.shade800,
                              backgroundColor: Colors.orange.withValues(
                                alpha: 0.08,
                              ),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                            ),
                          ),
                      ],
                    ),
                  ],
                ),
              ),

              // ── Summary / table — branch on role ─────────────────────
              if (widget.role == UserRole.collector)
                _CollectorTableSection(
                  rows: _sortedFiltered,
                  sortField: _sortField,
                  sortAsc: _sortAsc,
                  onToggleSort: _toggleSort,
                  dateOnly: _dateOnly,
                )
              else ...[
                // ── Sum Qty summary bar ───────────────────────────────
                Container(
                  color: Colors.grey.shade100,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  child: Row(
                    children: [
                      Text(
                        '${rows.length} record${rows.length == 1 ? '' : 's'}',
                        style: TextStyle(
                          fontSize: 11,
                          color: Colors.grey.shade600,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      const Spacer(),
                      const Text(
                        'Sum Qty: ',
                        style: TextStyle(
                          fontSize: 11,
                          color: AppColors.nearBlack,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                      Text(
                        '${rows.fold<int>(0, (sum, c) => sum + c.quantity)}',
                        style: const TextStyle(
                          fontSize: 13,
                          color: AppColors.darkGreen,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ],
                  ),
                ),

                // ── Table header ──────────────────────────────────────────
                Container(
                  color: AppColors.darkGreen,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: _loggerHdr('Date Logged', _LoggerSort.date),
                      ),
                      Expanded(
                        flex: 2,
                        child: _loggerHdr('Type', _LoggerSort.type),
                      ),
                      Expanded(
                        flex: 2,
                        child: _loggerHdr('Plot', _LoggerSort.plot),
                      ),
                      SizedBox(
                        width: 30,
                        child: _loggerHdr(
                          'Qty',
                          _LoggerSort.qty,
                          align: TextAlign.right,
                        ),
                      ),
                      const SizedBox(width: 6),
                      SizedBox(
                        width: 66,
                        child: _loggerHdr(
                          'Status',
                          _LoggerSort.status,
                          align: TextAlign.center,
                        ),
                      ),
                      const SizedBox(width: 6),
                      SizedBox(
                        width: 34,
                        child: _loggerHdr(
                          'Days',
                          _LoggerSort.days,
                          align: TextAlign.center,
                        ),
                      ),
                    ],
                  ),
                ),

                // ── Table rows ────────────────────────────────────────────
                Expanded(
                  child: rows.isEmpty
                      ? Center(
                          child: Padding(
                            padding: const EdgeInsets.all(32),
                            child: Text(
                              _filtersActive
                                  ? 'No records match the current filters.\nTap Reset to clear them.'
                                  : 'No fruit records yet.',
                              textAlign: TextAlign.center,
                              style: TextStyle(
                                color: Colors.grey.shade500,
                                fontSize: 14,
                              ),
                            ),
                          ),
                        )
                      : ListView.builder(
                          controller: scrollCtrl,
                          itemCount: rows.length,
                          itemBuilder: (_, i) {
                            final c = rows[i];
                            final isEven = i % 2 == 0;
                            final isFFB = c.fruitType == 'FFB';
                            return Container(
                              color: isEven
                                  ? Colors.white
                                  : Colors.grey.shade50,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 7,
                              ),
                              child: Row(
                                children: [
                                  // Date (no time)
                                  Expanded(
                                    flex: 3,
                                    child: Text(
                                      _dateOnly(c.timestamp),
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: AppColors.nearBlack,
                                      ),
                                    ),
                                  ),
                                  // Fruit type
                                  Expanded(
                                    flex: 2,
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 8,
                                          height: 8,
                                          margin: const EdgeInsets.only(
                                            right: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            shape: BoxShape.circle,
                                            color: isFFB
                                                ? AppColors.darkGreen
                                                : Colors.orange,
                                          ),
                                        ),
                                        Flexible(
                                          child: Text(
                                            isFFB ? 'FFB' : 'Loose',
                                            style: const TextStyle(
                                              fontSize: 11,
                                              color: AppColors.nearBlack,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  // Plot
                                  Expanded(
                                    flex: 2,
                                    child: Text(
                                      c.plotName ?? '—',
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: c.plotName != null
                                            ? FontWeight.w600
                                            : FontWeight.w400,
                                        color: c.plotName != null
                                            ? AppColors.nearBlack
                                            : Colors.grey.shade400,
                                      ),
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                  // Quantity
                                  SizedBox(
                                    width: 30,
                                    child: Text(
                                      '${c.quantity}',
                                      textAlign: TextAlign.right,
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: AppColors.nearBlack,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  // Status badge
                                  SizedBox(
                                    width: 66,
                                    child: Center(
                                      child: c.isCollected
                                          // Collected: keep the green pill badge.
                                          ? Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: AppColors.darkGreen
                                                    .withValues(alpha: 0.12),
                                                borderRadius:
                                                    BorderRadius.circular(20),
                                                border: Border.all(
                                                  color: AppColors.darkGreen
                                                      .withValues(alpha: 0.4),
                                                ),
                                              ),
                                              child: const Text(
                                                'Collected',
                                                textAlign: TextAlign.center,
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.w600,
                                                  color: AppColors.darkGreen,
                                                ),
                                              ),
                                            )
                                          // Pending: orange text, no border/background.
                                          : Text(
                                              'Pending',
                                              textAlign: TextAlign.center,
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.w600,
                                                color: Colors.orange.shade800,
                                              ),
                                            ),
                                    ),
                                  ),
                                  const SizedBox(width: 6),
                                  // Days on ground — blank when already collected
                                  SizedBox(
                                    width: 34,
                                    child: c.isCollected
                                        ? const SizedBox.shrink()
                                        : Text(
                                            _daysOnGround(c),
                                            textAlign: TextAlign.center,
                                            style: TextStyle(
                                              fontSize: 11,
                                              fontWeight: FontWeight.w700,
                                              color: _daysColor(c),
                                            ),
                                          ),
                                  ),
                                ],
                              ),
                            );
                          },
                        ),
                ),
              ], // end logger branch
            ],
          ),
        );
      },
    );
  }
}

// ── Small helpers used only by _DataTableSheet ────────────────────────────────

// =============================================================================
// COLLECTOR TABLE SECTION
// =============================================================================

/// The collector-specific table view embedded inside [_DataTableSheet].
/// Shows: Date | Qty Logged | Qty Collected | Difference.
/// A totals row sits above the data rows.
/// Column headers are tappable for sort.
class _CollectorTableSection extends StatelessWidget {
  final List<FruitCollection> rows;
  final _CollectorSort sortField;
  final bool sortAsc;
  final void Function(_CollectorSort) onToggleSort;
  final String Function(DateTime) dateOnly;

  const _CollectorTableSection({
    required this.rows,
    required this.sortField,
    required this.sortAsc,
    required this.onToggleSort,
    required this.dateOnly,
  });

  Widget _sortIcon(_CollectorSort field) {
    if (sortField != field) return const SizedBox.shrink();
    return Icon(
      sortAsc ? Icons.arrow_upward : Icons.arrow_downward,
      size: 10,
      color: Colors.white,
    );
  }

  Widget _hdr(
    String label,
    _CollectorSort field, {
    TextAlign align = TextAlign.center,
  }) {
    return InkWell(
      onTap: () => onToggleSort(field),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        mainAxisAlignment: align == TextAlign.right
            ? MainAxisAlignment.end
            : align == TextAlign.left
            ? MainAxisAlignment.start
            : MainAxisAlignment.center,
        children: [
          Text(
            label,
            style: const TextStyle(
              color: Colors.white,
              fontSize: 10,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(width: 2),
          _sortIcon(field),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final totalLogged = rows.fold<int>(0, (s, c) => s + c.quantity);
    final totalCollected = rows.fold<int>(
      0,
      (s, c) => s + (c.collectedQty ?? 0),
    );
    final totalDiff = totalCollected - totalLogged;

    return Expanded(
      child: Column(
        children: [
          // ── Totals row ───────────────────────────────────────────────
          Container(
            color: Colors.grey.shade100,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: Text(
                    '${rows.length} record${rows.length == 1 ? '' : 's'}',
                    style: TextStyle(
                      fontSize: 11,
                      color: Colors.grey.shade600,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                const Expanded(flex: 2, child: SizedBox.shrink()),
                Expanded(
                  flex: 2,
                  child: Text(
                    '$totalLogged',
                    textAlign: TextAlign.right,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: AppColors.nearBlack,
                    ),
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: Text(
                    '$totalCollected',
                    textAlign: TextAlign.right,
                    style: const TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: AppColors.darkGreen,
                    ),
                  ),
                ),
                Expanded(
                  flex: 1,
                  child: Text(
                    '${totalDiff >= 0 ? '+' : ''}$totalDiff',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w800,
                      color: totalDiff >= 0
                          ? AppColors.darkGreen
                          : Colors.red.shade700,
                    ),
                  ),
                ),
              ],
            ),
          ),

          // ── Column header ────────────────────────────────────────────
          Container(
            color: AppColors.darkGreen,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                Expanded(
                  flex: 3,
                  child: _hdr(
                    'Date',
                    _CollectorSort.date,
                    align: TextAlign.left,
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: _hdr(
                    'Plot',
                    _CollectorSort.date,
                    align: TextAlign.left,
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: _hdr(
                    'Logged',
                    _CollectorSort.qtyLogged,
                    align: TextAlign.right,
                  ),
                ),
                Expanded(
                  flex: 2,
                  child: _hdr(
                    'Collected',
                    _CollectorSort.qtyCollected,
                    align: TextAlign.right,
                  ),
                ),
                Expanded(
                  flex: 1,
                  child: _hdr(
                    'Diff',
                    _CollectorSort.difference,
                    align: TextAlign.right,
                  ),
                ),
              ],
            ),
          ),

          // ── Rows ─────────────────────────────────────────────────────
          Expanded(
            child: rows.isEmpty
                ? Center(
                    child: Text(
                      'No records match the current filters.',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: Colors.grey.shade500,
                        fontSize: 14,
                      ),
                    ),
                  )
                : ListView.builder(
                    itemCount: rows.length,
                    itemBuilder: (_, i) {
                      final c = rows[i];
                      final isEven = i % 2 == 0;
                      final diff = (c.collectedQty ?? 0) - c.quantity;

                      // Date cell: green if collected, orange if pending.
                      final dateStr = c.isCollected && c.collectedAt != null
                          ? dateOnly(c.collectedAt!)
                          : dateOnly(c.timestamp);
                      final dateColor = c.isCollected
                          ? AppColors.darkGreen
                          : Colors.orange.shade800;

                      return Container(
                        color: isEven ? Colors.white : Colors.grey.shade50,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 7,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              flex: 3,
                              child: Text(
                                dateStr,
                                style: TextStyle(
                                  fontSize: 11,
                                  fontWeight: FontWeight.w600,
                                  color: dateColor,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                c.plotName ?? '—',
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 10,
                                  fontWeight: c.plotName != null
                                      ? FontWeight.w600
                                      : FontWeight.w400,
                                  color: c.plotName != null
                                      ? AppColors.nearBlack
                                      : Colors.grey.shade400,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                '${c.quantity}',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: AppColors.nearBlack,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 2,
                              child: Text(
                                c.collectedQty != null
                                    ? '${c.collectedQty}'
                                    : '—',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: AppColors.darkGreen,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            Expanded(
                              flex: 1,
                              child: c.collectedQty == null
                                  ? const SizedBox.shrink()
                                  : Text(
                                      '${diff >= 0 ? '+' : ''}$diff',
                                      textAlign: TextAlign.right,
                                      style: TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w700,
                                        color: diff >= 0
                                            ? AppColors.darkGreen
                                            : Colors.red.shade700,
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}

class _FilterChip extends StatelessWidget {
  final String label;
  final bool selected;
  final VoidCallback onTap;

  const _FilterChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: selected ? AppColors.darkGreen : Colors.white,
          borderRadius: BorderRadius.circular(20),
          border: Border.all(
            color: selected ? AppColors.darkGreen : Colors.grey.shade300,
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 11,
            fontWeight: FontWeight.w600,
            color: selected ? Colors.white : Colors.grey.shade600,
          ),
        ),
      ),
    );
  }
}

class _DateChip extends StatelessWidget {
  final String label;
  final String value;

  const _DateChip({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final isSet = value != 'Any';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: isSet
            ? AppColors.darkGreen.withValues(alpha: 0.1)
            : Colors.white,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(
          color: isSet
              ? AppColors.darkGreen.withValues(alpha: 0.4)
              : Colors.grey.shade300,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            label,
            style: TextStyle(
              fontSize: 9,
              color: Colors.grey.shade500,
              fontWeight: FontWeight.w500,
            ),
          ),
          Text(
            value,
            style: TextStyle(
              fontSize: 11,
              color: isSet ? AppColors.darkGreen : Colors.grey.shade600,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

// =============================================================================
// HARVESTER DATA SHEET
// =============================================================================

/// Aggregated summary of collections grouped by harvester code.
class _HarvesterRow {
  final String harvesterCode;
  final int totalCollections;
  final int totalQty;
  final int displayedFfbQty;
  final Set<String> plots; // unique plot names visited (all time)
  /// Plots and quantities for the displayed date period.
  final Map<String, int> visiblePlotQty;
  final List<FruitCollection> collections; // all records for this harvester

  const _HarvesterRow({
    required this.harvesterCode,
    required this.totalCollections,
    required this.totalQty,
    required this.displayedFfbQty,
    required this.plots,
    required this.visiblePlotQty,
    required this.collections,
  });
}

class _HarvesterSheet extends StatefulWidget {
  final List<FruitCollection> collections;
  final String Function(DateTime) formatDate;

  const _HarvesterSheet({required this.collections, required this.formatDate});

  @override
  State<_HarvesterSheet> createState() => _HarvesterSheetState();
}

class _HarvesterSheetState extends State<_HarvesterSheet> {
  // ── Filter state ──────────────────────────────────────────────────────────
  DateTime? _fromDate;
  DateTime? _toDate;
  final _searchController = TextEditingController();
  String _searchQuery = '';

  // Sort — default matches previous alphabetical code order
  _HarvesterSort _harvesterSort = _HarvesterSort.code;
  bool _harvesterSortAsc = true;
  List<_HarvesterRow>? _cachedRows;
  DateTime? _cachedToday;
  String _lastSearchQuery = '';
  DateTime? _lastFromDate;
  DateTime? _lastToDate;
  _HarvesterSort _lastSort = _HarvesterSort.code;
  bool _lastSortAsc = true;

  @override
  void didUpdateWidget(covariant _HarvesterSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.collections, widget.collections)) {
      _cachedRows = null;
      _cachedToday = null;
      _lastSearchQuery = '';
      _lastFromDate = null;
      _lastToDate = null;
      _lastSort = _HarvesterSort.code;
      _lastSortAsc = true;
    }
  }

  @override
  void dispose() {
    _searchController.dispose();
    super.dispose();
  }

  // ── Derived data ──────────────────────────────────────────────────────────

  /// Records filtered by the date range only (date filter applies before grouping).
  List<FruitCollection> get _dateFiltered {
    final fromDate = _fromDate;
    final toDate = _toDate;
    if (fromDate == null && toDate == null) {
      return widget.collections;
    }
    return widget.collections
        .where((c) {
          if (fromDate != null) {
            final from = DateTime(fromDate.year, fromDate.month, fromDate.day);
            final ts = DateTime(
              c.timestamp.year,
              c.timestamp.month,
              c.timestamp.day,
            );
            if (ts.isBefore(from)) return false;
          }
          if (toDate != null) {
            final to = DateTime(toDate.year, toDate.month, toDate.day);
            final ts = DateTime(
              c.timestamp.year,
              c.timestamp.month,
              c.timestamp.day,
            );
            if (ts.isAfter(to)) return false;
          }
          return true;
        })
        .toList(growable: false);
  }

  /// Groups date-filtered records by harvester code, then applies the search query.
  List<_HarvesterRow> get _rows {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    final sameDateWindow =
        _cachedToday == today &&
        _lastSearchQuery == _searchQuery &&
        _lastFromDate == _fromDate &&
        _lastToDate == _toDate &&
        _lastSort == _harvesterSort &&
        _lastSortAsc == _harvesterSortAsc;
    if (!sameDateWindow) {
      _cachedRows = null;
      _cachedToday = today;
      _lastSearchQuery = _searchQuery;
      _lastFromDate = _fromDate;
      _lastToDate = _toDate;
      _lastSort = _harvesterSort;
      _lastSortAsc = _harvesterSortAsc;
    }
    return _cachedRows ??= _buildRows();
  }

  List<_HarvesterRow> _buildRows() {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    _cachedToday = today;
    final filtered = _dateFiltered;
    HarvesterCollectionLogEntry toSummaryEntry(FruitCollection collection) =>
        HarvesterCollectionLogEntry(
          harvesterCode: collection.harvesterCode,
          date: collection.timestamp,
          plotName: collection.plotName,
          fruitType: collection.fruitType,
          quantity: collection.quantity,
          collectedQty: collection.collectedQty,
        );
    final ffbQtyByHarvester = _filtersActive
        ? sumFfbQuantitiesByHarvester(filtered.map(toSummaryEntry))
        : sumFfbQuantitiesByHarvesterForDate(
            widget.collections.map(toSummaryEntry),
            today,
          );
    final byCode = <String, List<FruitCollection>>{};

    for (final c in filtered) {
      final code = (c.harvesterCode ?? '').trim();
      if (code.isEmpty) continue;
      (byCode[code] ??= <FruitCollection>[]).add(c);
    }

    var rows = byCode.entries
        .map((e) {
          final recs = e.value;
          final plots = recs
              .map((c) => c.plotName ?? '')
              .where((p) => p.isNotEmpty)
              .toSet();

          final visiblePlotQty = <String, int>{};
          for (final c in recs) {
            final ts = c.timestamp;
            final isToday =
                ts.year == now.year &&
                ts.month == now.month &&
                ts.day == now.day;
            if (_filtersActive || isToday) {
              final p = (c.plotName ?? '').trim();
              if (p.isNotEmpty) {
                visiblePlotQty[p] = (visiblePlotQty[p] ?? 0) + c.quantity;
              }
            }
          }

          return _HarvesterRow(
            harvesterCode: e.key,
            totalCollections: recs.length,
            totalQty: recs.fold(0, (s, c) => s + c.quantity),
            displayedFfbQty: ffbQtyByHarvester[e.key] ?? 0,
            plots: plots,
            visiblePlotQty: visiblePlotQty,
            collections: recs,
          );
        })
        .toList(growable: false);

    if (_searchQuery.isNotEmpty) {
      final q = _searchQuery.toLowerCase();
      rows = rows
          .where((r) => r.harvesterCode.toLowerCase().contains(q))
          .toList(growable: false);
    }

    rows.sort((a, b) {
      int cmp;
      switch (_harvesterSort) {
        case _HarvesterSort.code:
          cmp = a.harvesterCode.compareTo(b.harvesterCode);
          break;
        case _HarvesterSort.qty:
          cmp = a.displayedFfbQty.compareTo(b.displayedFfbQty);
          break;
      }
      return _harvesterSortAsc ? cmp : -cmp;
    });
    return rows;
  }

  void _toggleHarvesterSort(_HarvesterSort field) {
    setState(() {
      if (_harvesterSort == field) {
        _harvesterSortAsc = !_harvesterSortAsc;
      } else {
        _harvesterSort = field;
        _harvesterSortAsc = field == _HarvesterSort.code;
      }
      _cachedRows = null;
    });
  }

  Widget _harvesterSortIcon(_HarvesterSort field) {
    if (_harvesterSort != field) return const SizedBox.shrink();
    return Icon(
      _harvesterSortAsc ? Icons.arrow_upward : Icons.arrow_downward,
      size: 10,
      color: Colors.white,
    );
  }

  Widget _harvesterHdr(
    String label,
    _HarvesterSort field, {
    TextAlign align = TextAlign.left,
  }) {
    return InkWell(
      onTap: () => _toggleHarvesterSort(field),
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: align == TextAlign.right
            ? Alignment.centerRight
            : Alignment.centerLeft,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 11,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(width: 2),
            _harvesterSortIcon(field),
          ],
        ),
      ),
    );
  }

  bool get _filtersActive => _fromDate != null || _toDate != null;

  void _resetFilters() {
    setState(() {
      _fromDate = null;
      _toDate = null;
      _cachedRows = null;
    });
  }

  Future<void> _pickDate({required bool isFrom}) async {
    final initial = (isFrom ? _fromDate : _toDate) ?? DateTime.now();
    final picked = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: DateTime(2000),
      lastDate: DateTime(2100),
      builder: (ctx, child) => Theme(
        data: Theme.of(ctx).copyWith(
          colorScheme: const ColorScheme.light(primary: AppColors.darkGreen),
        ),
        child: child!,
      ),
    );
    if (picked == null) return;
    setState(() {
      if (isFrom) {
        _fromDate = picked;
        if (_toDate != null && picked.isAfter(_toDate!)) {
          _toDate = picked;
        }
      } else {
        _toDate = picked;
        if (_fromDate != null && picked.isBefore(_fromDate!)) {
          _fromDate = picked;
        }
      }
      _cachedRows = null;
    });
  }

  String _shortDate(DateTime? dt) {
    if (dt == null) return 'Any';
    return '${dt.day.toString().padLeft(2, '0')}/'
        '${dt.month.toString().padLeft(2, '0')}/'
        '${dt.year}';
  }

  void _showAttendance() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _AttendanceSheet(collections: widget.collections),
    );
  }

  @override
  Widget build(BuildContext context) {
    final rows = _rows;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      minChildSize: 0.5,
      maxChildSize: 0.97,
      builder: (_, scrollCtrl) {
        return Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: Column(
            children: [
              // ── Drag handle ──────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 6),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),

              // ── Header ───────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
                child: Row(
                  children: [
                    const Icon(
                      Icons.people_outlined,
                      color: AppColors.darkGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        'Harvester Data  (${rows.length} harvester${rows.length == 1 ? '' : 's'})',
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: AppColors.nearBlack,
                        ),
                      ),
                    ),
                    if (_filtersActive)
                      TextButton.icon(
                        onPressed: _resetFilters,
                        icon: const Icon(Icons.filter_alt_off, size: 16),
                        label: const Text(
                          'Reset',
                          style: TextStyle(fontSize: 12),
                        ),
                        style: TextButton.styleFrom(
                          foregroundColor: Colors.orange.shade800,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 4,
                          ),
                        ),
                      ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
              ),

              // ── Filter bar ────────────────────────────────────────────
              Container(
                color: AppColors.cream,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Column(
                  children: [
                    // Search field
                    TextField(
                      controller: _searchController,
                      textCapitalization: TextCapitalization.characters,
                      decoration: InputDecoration(
                        hintText: 'Search harvester code…',
                        hintStyle: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade400,
                        ),
                        prefixIcon: const Icon(
                          Icons.search,
                          color: AppColors.darkGreen,
                          size: 18,
                        ),
                        suffixIcon: _searchQuery.isNotEmpty
                            ? IconButton(
                                icon: const Icon(Icons.clear, size: 16),
                                onPressed: () {
                                  _searchController.clear();
                                  setState(() {
                                    _searchQuery = '';
                                    _cachedRows = null;
                                  });
                                },
                              )
                            : null,
                        isDense: true,
                        filled: true,
                        fillColor: Colors.white,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                      ),
                      onChanged: (v) => setState(() {
                        _searchQuery = v.trim();
                        _cachedRows = null;
                      }),
                    ),
                    const SizedBox(height: 8),
                    // Date range
                    Row(
                      children: [
                        const Icon(
                          Icons.date_range_outlined,
                          size: 14,
                          color: AppColors.darkGreen,
                        ),
                        const SizedBox(width: 6),
                        const Text(
                          'Date:',
                          style: TextStyle(
                            fontSize: 11,
                            color: AppColors.nearBlack,
                          ),
                        ),
                        const SizedBox(width: 8),
                        GestureDetector(
                          onTap: () => _pickDate(isFrom: true),
                          child: _DateChip(
                            label: 'From',
                            value: _shortDate(_fromDate),
                          ),
                        ),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 4),
                          child: Text(
                            '–',
                            style: TextStyle(color: Colors.grey, fontSize: 12),
                          ),
                        ),
                        GestureDetector(
                          onTap: () => _pickDate(isFrom: false),
                          child: _DateChip(
                            label: 'To',
                            value: _shortDate(_toDate),
                          ),
                        ),
                        const Spacer(),
                        TextButton.icon(
                          onPressed: _showAttendance,
                          icon: const Icon(Icons.fact_check_outlined, size: 16),
                          label: const Text(
                            'Attendance',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          style: TextButton.styleFrom(
                            foregroundColor: AppColors.darkGreen,
                            backgroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            minimumSize: const Size(0, 36),
                            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              // ── Summary bar ───────────────────────────────────────────
              Container(
                color: Colors.grey.shade100,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                child: Row(
                  children: [
                    Text(
                      '${rows.length} harvester${rows.length == 1 ? '' : 's'}',
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.grey.shade600,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      'Total qty: ',
                      style: TextStyle(
                        fontSize: 11,
                        color: Colors.grey.shade600,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    Text(
                      '${rows.fold<int>(0, (s, r) => s + r.totalQty)}',
                      style: const TextStyle(
                        fontSize: 13,
                        color: AppColors.darkGreen,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
              ),

              // ── Column header ─────────────────────────────────────────
              Container(
                color: AppColors.darkGreen,
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                child: Row(
                  children: [
                    SizedBox(
                      width: 72,
                      child: _harvesterHdr('Harvester', _HarvesterSort.code),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _filtersActive
                            ? 'Plots in range  (qty)'
                            : 'Plots today  (qty)',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                    SizedBox(
                      width: 54,
                      child: _harvesterHdr(
                        _filtersActive ? 'FFB qty' : 'FFB today',
                        _HarvesterSort.qty,
                        align: TextAlign.right,
                      ),
                    ),
                    const SizedBox(width: 24), // chevron column
                  ],
                ),
              ),

              // ── List ─────────────────────────────────────────────────
              Expanded(
                child: rows.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(32),
                          child: Text(
                            _filtersActive || _searchQuery.isNotEmpty
                                ? 'No harvesters match the current filters.'
                                : 'No harvester codes recorded yet.\n'
                                      'Enter a harvester code when adding a collection.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                              color: Colors.grey.shade500,
                              fontSize: 14,
                            ),
                          ),
                        ),
                      )
                    : ListView.separated(
                        controller: scrollCtrl,
                        itemCount: rows.length,
                        separatorBuilder: (_, __) =>
                            const Divider(height: 1, indent: 16),
                        itemBuilder: (_, i) {
                          final row = rows[i];
                          final isEven = i % 2 == 0;
                          return InkWell(
                            onTap: () => _showDetail(context, row),
                            child: Container(
                              color: isEven
                                  ? Colors.white
                                  : Colors.grey.shade50,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 9,
                              ),
                              child: Row(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  // Harvester code
                                  SizedBox(
                                    width: 72,
                                    child: Text(
                                      row.harvesterCode,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: AppColors.nearBlack,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  // Plots in the active date range, or today.
                                  Expanded(
                                    child: row.visiblePlotQty.isEmpty
                                        ? Text(
                                            '—',
                                            style: TextStyle(
                                              fontSize: 11,
                                              color: Colors.grey.shade400,
                                            ),
                                          )
                                        : Wrap(
                                            spacing: 4,
                                            runSpacing: 4,
                                            children:
                                                (row.visiblePlotQty.entries
                                                        .toList()
                                                      ..sort(
                                                        (a, b) => a.key
                                                            .compareTo(b.key),
                                                      ))
                                                    .map(
                                                      (e) => Container(
                                                        padding:
                                                            const EdgeInsets.symmetric(
                                                              horizontal: 5,
                                                              vertical: 2,
                                                            ),
                                                        decoration: BoxDecoration(
                                                          color: AppColors
                                                              .softGreen
                                                              .withValues(
                                                                alpha: 0.28,
                                                              ),
                                                          borderRadius:
                                                              BorderRadius.circular(
                                                                4,
                                                              ),
                                                          border: Border.all(
                                                            color: AppColors
                                                                .darkGreen
                                                                .withValues(
                                                                  alpha: 0.3,
                                                                ),
                                                          ),
                                                        ),
                                                        child: Text(
                                                          '${e.key} · ${e.value}',
                                                          style:
                                                              const TextStyle(
                                                                fontSize: 10,
                                                                fontWeight:
                                                                    FontWeight
                                                                        .w600,
                                                                color: AppColors
                                                                    .darkGreen,
                                                              ),
                                                        ),
                                                      ),
                                                    )
                                                    .toList(),
                                          ),
                                  ),
                                  const SizedBox(width: 6),
                                  // FFB quantity logged today
                                  SizedBox(
                                    width: 54,
                                    child: Text(
                                      '${row.displayedFfbQty}',
                                      textAlign: TextAlign.right,
                                      style: const TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w700,
                                        color: AppColors.darkGreen,
                                      ),
                                    ),
                                  ),
                                  // Chevron
                                  const SizedBox(
                                    width: 24,
                                    child: Icon(
                                      Icons.chevron_right,
                                      color: AppColors.darkGreen,
                                      size: 18,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _showDetail(BuildContext context, _HarvesterRow row) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => _HarvesterDetailSheet(row: row),
    );
  }
}

class _AttendanceSheet extends StatefulWidget {
  final List<FruitCollection> collections;

  const _AttendanceSheet({required this.collections});

  @override
  State<_AttendanceSheet> createState() => _AttendanceSheetState();
}

class _AttendanceSheetState extends State<_AttendanceSheet> {
  late DateTime _selectedMonth;

  @override
  void initState() {
    super.initState();
    final now = DateTime.now();
    _selectedMonth = DateTime(now.year, now.month);
  }

  String _dateOnly(DateTime date) =>
      '${date.day.toString().padLeft(2, '0')}/'
      '${date.month.toString().padLeft(2, '0')}/'
      '${date.year}';

  String _shortMonth(int month) => const [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ][month - 1];

  Future<void> _selectMonth() async {
    final recordedYears = widget.collections.map((c) => c.timestamp.year);
    final years = <int>{DateTime.now().year, ...recordedYears}.toList()..sort();
    final yearOptions = List.generate(
      years.last - years.first + 1,
      (index) => years.first + index,
    );
    var month = _selectedMonth.month;
    var year = _selectedMonth.year;

    final selectedMonth = await showDialog<DateTime>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: const Text('Filter by month'),
          content: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Month'),
                    DropdownButton<int>(
                      value: month,
                      isExpanded: true,
                      items: List.generate(
                        12,
                        (index) => DropdownMenuItem(
                          value: index + 1,
                          child: Text(_shortMonth(index + 1)),
                        ),
                      ),
                      onChanged: (value) {
                        if (value == null) return;
                        setDialogState(() => month = value);
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Year'),
                    DropdownButton<int>(
                      value: year,
                      isExpanded: true,
                      items: yearOptions
                          .map(
                            (value) => DropdownMenuItem(
                              value: value,
                              child: Text('$value'),
                            ),
                          )
                          .toList(),
                      onChanged: (value) {
                        if (value == null) return;
                        setDialogState(() => year = value);
                      },
                    ),
                  ],
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, DateTime(year, month)),
              child: const Text('Apply'),
            ),
          ],
        ),
      ),
    );
    if (selectedMonth == null) return;
    setState(() => _selectedMonth = selectedMonth);
  }

  @override
  Widget build(BuildContext context) {
    final attendanceEntries = widget.collections
        .map(
          (collection) => HarvesterAttendanceEntry(
            harvesterCode: collection.harvesterCode,
            date: collection.timestamp,
            quantity: collection.quantity,
          ),
        )
        .toList(growable: false);
    final monthEntries = attendanceEntries
        .where(
          (entry) =>
              entry.date.year == _selectedMonth.year &&
              entry.date.month == _selectedMonth.month,
        )
        .toList(growable: false);
    final attendance = summarizeWeeklyHarvesterAttendance(monthEntries);
    final monthlyAttendance = summarizeMonthlyHarvesterAttendance(
      attendanceEntries,
      throughMonth: _selectedMonth,
    );
    final selectedMonthAverage = monthlyAttendance.first;
    final monthlyAverages = monthlyAttendance.reversed
        .map(
          (month) =>
              '${_shortMonth(month.monthStart.month)} . '
              '${month.averageHarvestersPresent ?? '—'}',
        )
        .join(' | ');
    final groupedByWeek = <DateTime, List<WeeklyHarvesterAttendance>>{};
    for (final row in attendance) {
      (groupedByWeek[row.weekStart] ??= []).add(row);
    }
    final weeks = groupedByWeek.entries.toList(growable: false);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      minChildSize: 0.45,
      maxChildSize: 0.95,
      builder: (_, scrollController) {
        return Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 6),
                child: Container(
                  width: 40,
                  height: 4,
                  decoration: BoxDecoration(
                    color: Colors.grey.shade300,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 8, 8),
                child: Row(
                  children: [
                    const Icon(
                      Icons.fact_check_outlined,
                      color: AppColors.darkGreen,
                      size: 22,
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Text(
                        '${_shortMonth(_selectedMonth.month)} attendance - '
                        '${selectedMonthAverage.averageHarvestersPresent ?? '—'} '
                        'avg. harvesters daily',
                        style: const TextStyle(
                          fontSize: 17,
                          fontWeight: FontWeight.w700,
                          color: AppColors.nearBlack,
                        ),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                child: Row(
                  children: [
                    Expanded(
                      child: Text(
                        monthlyAverages,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12,
                          color: Colors.grey.shade600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      onPressed: _selectMonth,
                      icon: const Icon(Icons.calendar_month_outlined, size: 15),
                      label: Text(
                        '${_shortMonth(_selectedMonth.month)} '
                        '${_selectedMonth.year}',
                        style: const TextStyle(fontSize: 11),
                      ),
                      style: OutlinedButton.styleFrom(
                        foregroundColor: AppColors.darkGreen,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        minimumSize: const Size(0, 34),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        side: BorderSide(
                          color: AppColors.darkGreen.withValues(alpha: 0.35),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1),
              const Padding(
                padding: EdgeInsets.fromLTRB(20, 10, 20, 8),
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    'Weekly Attendance',
                    style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: AppColors.nearBlack,
                    ),
                  ),
                ),
              ),
              const Divider(height: 1),
              Expanded(
                child: weeks.isEmpty
                    ? Center(
                        child: Text(
                          'No attendance recorded for '
                          '${_shortMonth(_selectedMonth.month)} '
                          '${_selectedMonth.year}.',
                          style: TextStyle(
                            color: Colors.grey.shade600,
                            fontSize: 14,
                          ),
                        ),
                      )
                    : ListView.separated(
                        controller: scrollController,
                        padding: const EdgeInsets.all(12),
                        itemCount: weeks.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 10),
                        itemBuilder: (_, index) {
                          final week = weeks[index];
                          final weekEnd = week.value.first.weekEnd;
                          return Container(
                            decoration: BoxDecoration(
                              border: Border.all(color: Colors.grey.shade200),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            clipBehavior: Clip.antiAlias,
                            child: Column(
                              children: [
                                Container(
                                  width: double.infinity,
                                  color: AppColors.cream,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 9,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          '${_dateOnly(week.key)} – '
                                          '${_dateOnly(weekEnd)}',
                                          style: const TextStyle(
                                            color: AppColors.darkGreen,
                                            fontSize: 12,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 8),
                                      Text(
                                        'Avg. ${week.value.first.averageHarvestersPresent} harvesters',
                                        style: const TextStyle(
                                          color: AppColors.darkGreen,
                                          fontSize: 11,
                                          fontWeight: FontWeight.w700,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                Container(
                                  color: AppColors.darkGreen,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 7,
                                  ),
                                  child: const Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          'Harvester number',
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        width: 76,
                                        child: Text(
                                          'Days present',
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                      SizedBox(
                                        width: 84,
                                        child: Text(
                                          'Total fruits',
                                          textAlign: TextAlign.right,
                                          style: TextStyle(
                                            color: Colors.white,
                                            fontSize: 10,
                                            fontWeight: FontWeight.w700,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                for (var i = 0; i < week.value.length; i++)
                                  Container(
                                    color: i.isEven
                                        ? Colors.white
                                        : Colors.grey.shade50,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 8,
                                    ),
                                    child: Row(
                                      children: [
                                        Expanded(
                                          child: Text(
                                            week.value[i].harvesterCode,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                              color: AppColors.nearBlack,
                                            ),
                                          ),
                                        ),
                                        SizedBox(
                                          width: 76,
                                          child: Text(
                                            '${week.value[i].daysPresent}',
                                            textAlign: TextAlign.center,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700,
                                              color: AppColors.darkGreen,
                                            ),
                                          ),
                                        ),
                                        SizedBox(
                                          width: 84,
                                          child: Text(
                                            '${week.value[i].totalFruits}',
                                            textAlign: TextAlign.right,
                                            style: const TextStyle(
                                              fontSize: 12,
                                              fontWeight: FontWeight.w700,
                                              color: AppColors.darkGreen,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                              ],
                            ),
                          );
                        },
                      ),
              ),
            ],
          ),
        );
      },
    );
  }
}

// =============================================================================
// HARVESTER DETAIL SHEET
// =============================================================================

class _HarvesterDetailSheet extends StatelessWidget {
  final _HarvesterRow row;

  const _HarvesterDetailSheet({required this.row});

  @override
  Widget build(BuildContext context) {
    // Sort collections newest first.
    final recs = List.of(row.collections)
      ..sort((a, b) => b.timestamp.compareTo(a.timestamp));
    final collectionSummary = summarizeHarvesterCollections(
      recs.map(
        (collection) => HarvesterCollectionLogEntry(
          date: collection.timestamp,
          plotName: collection.plotName,
          fruitType: collection.fruitType,
          quantity: collection.quantity,
          collectedQty: collection.collectedQty,
        ),
      ),
    );

    String dateLabel(DateTime date) =>
        '${date.day.toString().padLeft(2, '0')}/'
        '${date.month.toString().padLeft(2, '0')}/'
        '${date.year}';

    // Aggregate fruit status counts across all collections.
    int ripe = 0, overRipe = 0, rotten = 0, underRipe = 0;
    for (final c in recs) {
      ripe += c.ripe ?? 0;
      overRipe += c.overRipe ?? 0;
      rotten += c.rotten ?? 0;
      underRipe += c.underRipe ?? 0;
    }
    final hasStatus = ripe + overRipe + rotten + underRipe > 0;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      minChildSize: 0.4,
      maxChildSize: 0.97,
      builder: (_, scrollCtrl) {
        return Container(
          decoration: const BoxDecoration(
            color: Colors.white,
            borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── Drag handle ────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 6),
                child: Center(
                  child: Container(
                    width: 40,
                    height: 4,
                    decoration: BoxDecoration(
                      color: Colors.grey.shade300,
                      borderRadius: BorderRadius.circular(2),
                    ),
                  ),
                ),
              ),

              // ── Header ────────────────────────────────────────────────
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 12, 10),
                child: Row(
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 4,
                      ),
                      decoration: BoxDecoration(
                        color: AppColors.darkGreen.withValues(alpha: 0.10),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Icon(
                            Icons.badge_outlined,
                            color: AppColors.darkGreen,
                            size: 16,
                          ),
                          const SizedBox(width: 6),
                          Text(
                            row.harvesterCode,
                            style: const TextStyle(
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                              color: AppColors.darkGreen,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Spacer(),
                    IconButton(
                      icon: const Icon(Icons.close, size: 20),
                      onPressed: () => Navigator.pop(context),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ],
                ),
              ),

              const Divider(height: 1),

              Expanded(
                child: ListView(
                  controller: scrollCtrl,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 12,
                  ),
                  children: [
                    // ── Summary stats ──────────────────────────────────
                    Row(
                      children: [
                        _StatTile(
                          label: 'Collections',
                          value: '${row.totalCollections}',
                          icon: Icons.format_list_numbered,
                        ),
                        const SizedBox(width: 10),
                        _StatTile(
                          label: 'Total Qty',
                          value: '${row.totalQty}',
                          icon: Icons.inventory_2_outlined,
                        ),
                        const SizedBox(width: 10),
                        _StatTile(
                          label: 'Plots',
                          value: '${row.plots.length}',
                          icon: Icons.crop_square,
                        ),
                      ],
                    ),

                    // ── Fruit status summary ───────────────────────────
                    if (hasStatus) ...[
                      const SizedBox(height: 16),
                      const Text(
                        'Fruit Status Summary',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: AppColors.nearBlack,
                        ),
                      ),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          if (ripe > 0)
                            _StatusPill(
                              label: 'Ripe',
                              count: ripe,
                              color: AppColors.darkGreen,
                            ),
                          if (overRipe > 0) ...[
                            const SizedBox(width: 6),
                            _StatusPill(
                              label: 'Over-ripe',
                              count: overRipe,
                              color: Colors.orange.shade700,
                            ),
                          ],
                          if (rotten > 0) ...[
                            const SizedBox(width: 6),
                            _StatusPill(
                              label: 'Rotten',
                              count: rotten,
                              color: Colors.red.shade700,
                            ),
                          ],
                          if (underRipe > 0) ...[
                            const SizedBox(width: 6),
                            _StatusPill(
                              label: 'Under-ripe',
                              count: underRipe,
                              color: Colors.blue.shade600,
                            ),
                          ],
                        ],
                      ),
                    ],

                    // ── Plots visited ──────────────────────────────────
                    if (collectionSummary.weeklyPlots.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      const Text(
                        'Weekly Plots Visited',
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w700,
                          color: AppColors.nearBlack,
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final week in collectionSummary.weeklyPlots) ...[
                        Padding(
                          padding: const EdgeInsets.only(bottom: 6),
                          child: Text(
                            '${dateLabel(week.weekStart)} – '
                            '${dateLabel(week.weekEnd)}',
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: Colors.grey.shade700,
                            ),
                          ),
                        ),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: week.plotsVisited
                              .map(
                                (plot) => Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 10,
                                    vertical: 4,
                                  ),
                                  decoration: BoxDecoration(
                                    color: AppColors.softGreen.withValues(
                                      alpha: 0.3,
                                    ),
                                    borderRadius: BorderRadius.circular(6),
                                    border: Border.all(
                                      color: AppColors.darkGreen.withValues(
                                        alpha: 0.3,
                                      ),
                                    ),
                                  ),
                                  child: Text(
                                    plot,
                                    style: const TextStyle(
                                      fontSize: 11,
                                      fontWeight: FontWeight.w600,
                                      color: AppColors.darkGreen,
                                    ),
                                  ),
                                ),
                              )
                              .toList(),
                        ),
                        const SizedBox(height: 8),
                      ],
                    ],

                    // ── Collections log ────────────────────────────────
                    const SizedBox(height: 16),
                    const Text(
                      'Collections Log',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: AppColors.nearBlack,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Container(
                      decoration: BoxDecoration(
                        color: AppColors.darkGreen,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 8,
                      ),
                      child: const Row(
                        children: [
                          SizedBox(
                            width: 64,
                            child: Text(
                              'Date',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          Expanded(
                            child: Text(
                              'Plots visited',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 48,
                            child: Text(
                              'FFB qty',
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 9,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                          SizedBox(
                            width: 72,
                            child: Text(
                              'Qty collected',
                              textAlign: TextAlign.right,
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 9,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 4),
                    ...collectionSummary.dailyLogs.map((log) {
                      return Container(
                        margin: const EdgeInsets.only(bottom: 6),
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 9,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.grey.shade50,
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(color: Colors.grey.shade200),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            SizedBox(
                              width: 64,
                              child: Text(
                                dateLabel(log.date),
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: AppColors.nearBlack,
                                ),
                              ),
                            ),
                            Expanded(
                              child: Text(
                                log.plotsVisited.isEmpty
                                    ? '—'
                                    : log.plotsVisited.join(', '),
                                style: const TextStyle(
                                  fontSize: 10,
                                  color: AppColors.nearBlack,
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 48,
                              child: Text(
                                '${log.ffbQty}',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.nearBlack,
                                ),
                              ),
                            ),
                            SizedBox(
                              width: 72,
                              child: Text(
                                log.qtyCollected?.toString() ?? '—',
                                textAlign: TextAlign.right,
                                style: const TextStyle(
                                  fontSize: 10,
                                  fontWeight: FontWeight.w600,
                                  color: AppColors.nearBlack,
                                ),
                              ),
                            ),
                          ],
                        ),
                      );
                    }),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// Small stat tile used in the harvester detail header summary.
class _StatTile extends StatelessWidget {
  final String label;
  final String value;
  final IconData icon;

  const _StatTile({
    required this.label,
    required this.value,
    required this.icon,
  });

  @override
  Widget build(BuildContext context) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        decoration: BoxDecoration(
          color: AppColors.cream,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Column(
          children: [
            Icon(icon, size: 16, color: AppColors.darkGreen),
            const SizedBox(height: 4),
            Text(
              value,
              style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w800,
                color: AppColors.darkGreen,
              ),
            ),
            Text(
              label,
              style: TextStyle(fontSize: 10, color: Colors.grey.shade600),
            ),
          ],
        ),
      ),
    );
  }
}

/// Coloured pill showing a fruit-status category and its count.
class _StatusPill extends StatelessWidget {
  final String label;
  final int count;
  final Color color;

  const _StatusPill({
    required this.label,
    required this.count,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: color.withValues(alpha: 0.4)),
      ),
      child: Text(
        '$label: $count',
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
