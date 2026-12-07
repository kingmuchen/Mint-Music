import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:on_audio_query/on_audio_query.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../../core/performance/quality_budget.dart';
import '../data/local_music_repository.dart';
import '../../player/domain/models/song.dart';
import '../../../shared/services/cover_cache_service.dart';

final localMusicRepositoryProvider = Provider<LocalMusicRepository>((ref) {
  // 保持单例：目录/歌曲索引存在内存里，若随监听者销毁重建，
  // 新实例不会自动 init，导致扫描目录设置"消失"。
  ref.keepAlive();
  return LocalMusicRepository();
});

final onAudioQueryProvider = Provider<OnAudioQuery>((ref) {
  return OnAudioQuery();
});

final coverCacheServiceProvider = Provider<CoverCacheService>((ref) {
  ref.keepAlive();
  return CoverCacheService();
});

final localPermissionProvider = StateProvider<AsyncValue<bool>>((ref) {
  return const AsyncValue.data(false);
});

final localSongsProvider = FutureProvider<List<Song>>((ref) async {
  final repo = ref.watch(localMusicRepositoryProvider);
  await repo.init();
  return repo.getLocalSongs();
});

final localSearchQueryProvider = StateProvider<String>((ref) => '');

final filteredLocalSongsProvider = Provider<List<Song>>((ref) {
  final query = ref.watch(localSearchQueryProvider);
  final songsAsync = ref.watch(localMusicNotifierProvider);
  return songsAsync.when(
    data: (songs) {
      if (query.isEmpty) return songs;
      final q = query.toLowerCase();
      return songs.where((s) =>
          s.title.toLowerCase().contains(q) ||
          s.artist.toLowerCase().contains(q) ||
          s.album.toLowerCase().contains(q)).toList();
    },
    loading: () => [],
    error: (_, _) => [],
  );
});

// ---------------------------------------------------------------- 分类与排序

/// 本地音乐页的浏览视图。默认「全部」。
enum LocalViewMode { all, artist, album, folder }

/// 曲目排序字段。
enum LocalSortBy { title, artist, addedAt, duration }

/// 曲目排序：字段 + 方向。作用于「全部」列表与各分类集合内的曲目。
class LocalSort {
  final LocalSortBy by;
  final bool desc;

  const LocalSort({required this.by, required this.desc});

  static const defaultSort = LocalSort(by: LocalSortBy.title, desc: false);

  LocalSort copyWith({LocalSortBy? by, bool? desc}) {
    return LocalSort(by: by ?? this.by, desc: desc ?? this.desc);
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is LocalSort && other.by == by && other.desc == desc;

  @override
  int get hashCode => Object.hash(by, desc);
}

/// 分类概览中的一组歌曲（歌手 / 专辑 / 文件夹）。
class LocalSongGroup {
  final String key;
  final String name;
  final String subtitle;
  final LocalViewMode kind;
  final Song? coverSong;
  final List<Song> songs;

  const LocalSongGroup({
    required this.key,
    required this.name,
    required this.subtitle,
    required this.kind,
    required this.coverSong,
    required this.songs,
  });
}

final localViewModeProvider = StateProvider<LocalViewMode>((ref) {
  return LocalViewMode.all;
});

/// 分类下钻后选中的分组 key；null 表示展示分组概览。
final localSelectedGroupKeyProvider = StateProvider<String?>((ref) => null);

/// 排序状态，持久化到 SharedPreferences（与 MusicFree 一致）。
final localSortProvider =
    StateNotifierProvider<LocalSortNotifier, LocalSort>((ref) {
  return LocalSortNotifier();
});

class LocalSortNotifier extends StateNotifier<LocalSort> {
  static const _storageKey = 'local_music_sort_v1';

  LocalSortNotifier() : super(LocalSort.defaultSort) {
    _load();
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final stored = prefs.getString(_storageKey);
      if (stored == null || !mounted) return;
      final parts = stored.split(':');
      final by = LocalSortBy.values.firstWhere(
        (v) => v.name == parts.firstOrNull,
        orElse: () => LocalSortBy.title,
      );
      state = LocalSort(by: by, desc: parts.length > 1 && parts[1] == 'desc');
    } catch (_) {
      // 读取失败时保持默认排序，不影响使用。
    }
  }

  Future<void> set(LocalSort sort) async {
    state = sort;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_storageKey, '${sort.by.name}:${sort.desc ? 'desc' : 'asc'}');
    } catch (_) {
      // 写入失败时仅丢失持久化，内存状态仍然生效。
    }
  }
}

/// 统一排序：缺失的添加日期始终排在末尾，且不随降序翻转。
List<Song> sortLocalSongs(List<Song> songs, LocalSort sort) {
  final list = List<Song>.from(songs);
  list.sort((a, b) {
    late final int cmp;
    switch (sort.by) {
      case LocalSortBy.title:
        cmp = a.title.compareTo(b.title);
        break;
      case LocalSortBy.artist:
        cmp = a.artist.compareTo(b.artist);
        break;
      case LocalSortBy.duration:
        cmp = a.duration.compareTo(b.duration);
        break;
      case LocalSortBy.addedAt:
        final av = a.dateAdded;
        final bv = b.dateAdded;
        if (av == null && bv == null) return 0;
        if (av == null) return 1;
        if (bv == null) return -1;
        cmp = av.compareTo(bv);
        break;
    }
    return sort.desc ? -cmp : cmp;
  });
  return list;
}

/// 从文件路径派生文件夹分组 key（规范化分隔符，取所在目录完整路径）。
String _folderKeyOf(Song song) {
  final path = song.filePath;
  if (path == null || path.isEmpty) return '/';
  final normalized = path.replaceAll('\\', '/');
  final idx = normalized.lastIndexOf('/');
  if (idx <= 0) return '/';
  return normalized.substring(0, idx);
}

String _folderNameOf(String key) {
  final parts = key.split('/').where((p) => p.isNotEmpty).toList();
  return parts.isEmpty ? '/' : parts.last;
}

/// 分类概览数据：按名称升序，不受曲目排序影响。
final localGroupsProvider = Provider<List<LocalSongGroup>>((ref) {
  final mode = ref.watch(localViewModeProvider);
  if (mode == LocalViewMode.all) return const [];
  final songs = ref.watch(filteredLocalSongsProvider);

  final buckets = <String, List<Song>>{};
  for (final song in songs) {
    String key;
    switch (mode) {
      case LocalViewMode.artist:
        key = song.artist.trim().isEmpty ? '未知艺术家' : song.artist;
        break;
      case LocalViewMode.album:
        // 复合 key：避免不同歌手的同名专辑被合并。
        key = '${song.album}\u0000${song.artist}';
        break;
      case LocalViewMode.folder:
        key = _folderKeyOf(song);
        break;
      case LocalViewMode.all:
        return const [];
    }
    (buckets[key] ??= <Song>[]).add(song);
  }

  final groups = buckets.entries.map((entry) {
    final first = entry.value.first;
    late final String name;
    late final String subtitle;
    switch (mode) {
      case LocalViewMode.artist:
        name = entry.key;
        subtitle = '${entry.value.length} 首';
        break;
      case LocalViewMode.album:
        name = first.album.trim().isEmpty ? '未知专辑' : first.album;
        subtitle = '${first.artist} · ${entry.value.length} 首';
        break;
      case LocalViewMode.folder:
        name = _folderNameOf(entry.key);
        subtitle = '${entry.value.length} 首';
        break;
      case LocalViewMode.all:
        name = '';
        subtitle = '';
        break;
    }
    return LocalSongGroup(
      key: entry.key,
      name: name,
      subtitle: subtitle,
      kind: mode,
      coverSong: first,
      songs: entry.value,
    );
  }).toList();
  groups.sort((a, b) => a.name.compareTo(b.name));
  return groups;
});

/// 页面实际展示的歌曲列表：搜索 → 分类下钻 → 排序。
/// 「全部」模式展示全部搜索结果；分类概览模式返回空列表（UI 展示分组卡片）。
final localDisplaySongsProvider = Provider<List<Song>>((ref) {
  final mode = ref.watch(localViewModeProvider);
  final filtered = ref.watch(filteredLocalSongsProvider);
  final sort = ref.watch(localSortProvider);

  if (mode == LocalViewMode.all) {
    return sortLocalSongs(filtered, sort);
  }

  final key = ref.watch(localSelectedGroupKeyProvider);
  if (key == null) return const [];

  final groups = ref.watch(localGroupsProvider);
  for (final group in groups) {
    if (group.key == key) return sortLocalSongs(group.songs, sort);
  }
  return const [];
});

/// 已保存的扫描目录。异步加载以确保从持久化恢复
/// （repo 为单例，init 后结果会缓存）。
final scannedDirectoriesProvider = FutureProvider<List<String>>((ref) async {
  final repo = ref.watch(localMusicRepositoryProvider);
  await repo.init();
  return repo.getScannedDirectories();
});

final scanProgressProvider = StateProvider<ScanProgress>((ref) {
  return const ScanProgress();
});

final batchMatchProgressProvider = StateProvider<BatchMatchProgress>((ref) {
  return const BatchMatchProgress();
});

class LocalMusicNotifier extends StateNotifier<AsyncValue<List<Song>>> {
  final Ref _ref;

  LocalMusicNotifier(this._ref) : super(const AsyncValue.loading()) {
    _init();
  }

  Future<void> _init() async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      await repo.init();

      final hasPermission = await repo.checkPermission();
      if (hasPermission) {
        final songs = repo.getLocalSongs();
        // 旧索引没有 dateAdded，借一次扫描从 MediaStore 回填 DATE_ADDED；
        // 该条件只在首次升级后出现，之后不会重复触发。
        final needsDateBackfill = songs.any((s) => s.isLocal && s.dateAdded == null);
        if (songs.isEmpty || needsDateBackfill) {
          await repo.scanAll(
            onProgress: (progress) {
              _ref.read(scanProgressProvider.notifier).state = progress;
            },
          );
        }
      }

      state = AsyncValue.data(repo.getLocalSongs());

      // 后台预加载封面缓存（不阻塞 UI）
      _preloadCovers(repo.getLocalSongs());
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  /// 后台预加载所有本地歌曲的封面到缓存（内存 + 磁盘）。
  /// 首次访问时从 MediaStore 提取，后续直接从缓存读取。
  void _preloadCovers(List<Song> songs) {
    if (songs.isEmpty) return;
    final limit = _ref.read(qualitySettingsProvider).coverPrefetchLimit;
    // Only warm covers that are likely to be seen; warming the whole library
    // caused a burst of MediaStore decodes on first local-page visit.
    final subset = songs.length > limit ? songs.sublist(0, limit) : songs;
    final cache = _ref.read(coverCacheServiceProvider);
    unawaited(cache.preloadBatch(
      subset,
      concurrency: 4,
      onProgress: (completed, total) {
        if (completed % 20 == 0 || completed == total) {
          debugPrint('[LocalMusic] 封面预加载进度: $completed/$total');
        }
      },
    ));
  }

  Future<bool> requestPermissionAndScan() async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      final alreadyGranted = await repo.checkPermission();
      if (!alreadyGranted) {
        final granted = await repo.requestPermission();
        _ref.read(localPermissionProvider.notifier).state = AsyncValue.data(granted);
        if (!granted) return false;
      }
      await scanAll();
      return true;
    } catch (e, st) {
      _ref.read(localPermissionProvider.notifier).state = AsyncValue.error(e, st);
      return false;
    }
  }

  Future<void> addDirectory(String dirPath) async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      await repo.addDirectory(dirPath);
      _refreshScannedDirs();
      state = AsyncValue.data(repo.getLocalSongs());
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> removeDirectory(String dirPath) async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      await repo.removeDirectory(dirPath);
      _refreshScannedDirs();
      state = AsyncValue.data(repo.getLocalSongs());
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> setDirectories(List<String> dirs) async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      await repo.setDirectories(dirs);
      _refreshScannedDirs();
      state = AsyncValue.data(repo.getLocalSongs());
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  /// 目录变更后使扫描目录缓存失效，保证弹窗再次打开时读到最新列表。
  void _refreshScannedDirs() {
    _ref.invalidate(scannedDirectoriesProvider);
  }

  Future<void> scanAll() async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      await repo.scanAll(
        onProgress: (progress) {
          _ref.read(scanProgressProvider.notifier).state = progress;
        },
      );
      state = AsyncValue.data(repo.getLocalSongs());

      // 后台预加载封面缓存
      _preloadCovers(repo.getLocalSongs());
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> clearIndex() async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      await repo.clearIndex();
      state = AsyncValue.data(repo.getLocalSongs());
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> upsertSong(Song song, {bool forceOverwrite = false}) async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      await repo.upsertSong(song, forceOverwrite: forceOverwrite);
      state = AsyncValue.data(repo.getLocalSongs());
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  /// 删除本地歌曲。返回是否成功移除。
  Future<bool> deleteSong(Song song) async {
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      final ok = await repo.deleteSong(song.id);
      if (ok) {
        state = AsyncValue.data(repo.getLocalSongs());
      }
      return ok;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return false;
    }
  }

  /// 批量删除本地歌曲。返回实际移除的数量。
  Future<int> deleteSongs(List<Song> songs) async {
    if (songs.isEmpty) return 0;
    try {
      final repo = _ref.read(localMusicRepositoryProvider);
      final removed = await repo.deleteSongs(songs.map((s) => s.id));
      if (removed > 0) {
        state = AsyncValue.data(repo.getLocalSongs());
      }
      return removed;
    } catch (e, st) {
      state = AsyncValue.error(e, st);
      return 0;
    }
  }

  void refresh() {
    _init();
  }
}

final localMusicNotifierProvider =
    StateNotifierProvider<LocalMusicNotifier, AsyncValue<List<Song>>>((ref) {
  return LocalMusicNotifier(ref);
});
