import 'dart:convert';
import 'dart:isolate';

import 'package:sqflite/sqflite.dart';

import '../../player/domain/models/song.dart';

/// SQLite-backed local library index.
///
/// Replaces the old whole-table JSON blob in SharedPreferences. WAL keeps
/// writes off the UI path, batch upserts keep scan completion O(1) transactions,
/// and payload encode/decode runs in a worker isolate.
class LocalLibraryDatabase {
  static const _databaseName = 'mintmusic_local_library.db';
  static const _version = 1;
  static const _table = 'local_songs';

  Database? _database;

  Future<Database> get _db async {
    final existing = _database;
    if (existing != null) return existing;
    final db = await openDatabase(
      '${await getDatabasesPath()}/$_databaseName',
      version: _version,
      onCreate: _create,
      onUpgrade: (db, oldVersion, newVersion) async {
        await db.execute('DROP TABLE IF EXISTS $_table');
        await _create(db, _version);
      },
    );
    // WAL is best-effort: some desktop/test backends do not expose PRAGMA.
    try {
      await db.rawQuery('PRAGMA journal_mode=WAL');
    } catch (_) {}
    _database = db;
    return db;
  }

  Future<void> _create(Database db, int version) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS $_table (
        id TEXT PRIMARY KEY,
        title_lc TEXT NOT NULL,
        artist_lc TEXT NOT NULL,
        album_lc TEXT NOT NULL,
        payload TEXT NOT NULL
      )
    ''');
    for (final column in const ['title_lc', 'artist_lc', 'album_lc']) {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_local_songs_$column ON $_table($column)',
      );
    }
  }

  static Future<List<String>> _encodePayloads(List<Song> songs) {
    final maps = songs.map((song) => song.toJson()).toList();
    return Isolate.run(() => maps.map(jsonEncode).toList());
  }

  static Future<List<Song>> _decodePayloads(List<String> payloads) async {
    final maps = await Isolate.run<List<Map<String, dynamic>>>(
      () => payloads
          .map((payload) => jsonDecode(payload) as Map<String, dynamic>)
          .toList(),
    );
    return maps.map(Song.fromJson).toList();
  }

  static Map<String, Object?> _row(Song song, String payload) {
    return <String, Object?>{
      'id': song.id,
      'title_lc': song.title.toLowerCase(),
      'artist_lc': song.artist.toLowerCase(),
      'album_lc': song.album.toLowerCase(),
      'payload': payload,
    };
  }

  Future<List<Song>> loadAll() async {
    final rows = await (await _db).query(_table, columns: ['payload']);
    final payloads = rows
        .map((row) => row['payload']?.toString() ?? '')
        .where((payload) => payload.isNotEmpty)
        .toList();
    if (payloads.isEmpty) return const [];
    return _decodePayloads(payloads);
  }

  Future<List<Song>> search(String query, {int limit = 500}) async {
    final lowered = query.trim().toLowerCase();
    if (lowered.isEmpty) return loadAll();
    final like = '%$lowered%';
    final rows = await (await _db).query(
      _table,
      columns: ['payload'],
      where: 'title_lc LIKE ? OR artist_lc LIKE ? OR album_lc LIKE ?',
      whereArgs: [like, like, like],
      limit: limit,
    );
    final payloads = rows
        .map((row) => row['payload']?.toString() ?? '')
        .where((payload) => payload.isNotEmpty)
        .toList();
    if (payloads.isEmpty) return const [];
    return _decodePayloads(payloads);
  }

  Future<void> replaceAll(Iterable<Song> songs) async {
    final list = songs.toList(growable: false);
    final payloads = await _encodePayloads(list);
    final db = await _db;
    await db.transaction((txn) async {
      await txn.delete(_table);
      final batch = txn.batch();
      for (var i = 0; i < list.length; i++) {
        batch.insert(
          _table,
          _row(list[i], payloads[i]),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> upsertAll(Iterable<Song> songs) async {
    final list = songs.toList(growable: false);
    if (list.isEmpty) return;
    final payloads = await _encodePayloads(list);
    final db = await _db;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (var i = 0; i < list.length; i++) {
        batch.insert(
          _table,
          _row(list[i], payloads[i]),
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> deleteByIds(Iterable<String> ids) async {
    final list = ids.toList(growable: false);
    if (list.isEmpty) return;
    final db = await _db;
    await db.transaction((txn) async {
      final batch = txn.batch();
      for (final id in list) {
        batch.delete(_table, where: 'id = ?', whereArgs: [id]);
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> deleteAll() async {
    await (await _db).delete(_table);
  }

  Future<void> close() async {
    await _database?.close();
    _database = null;
  }
}
