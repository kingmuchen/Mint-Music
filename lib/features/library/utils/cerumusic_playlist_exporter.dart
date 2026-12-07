import '../../player/domain/models/song.dart';

/// 把 MintMusic 的 Song 转成 CeruMusic 可识别的 SongList 项。
///
/// 关键兼容点：CeruMusic 的缓存 key 是 `hash ?? songmid`（见其
/// `src/common/musicItem.ts` 的 `songCacheKey`），空字符串也会被视为有效 id。
/// 因此未知 hash 必须直接省略，不能写 `''`，否则整份歌单的所有歌曲
/// 会共用同一个缓存 key，表现为「点哪首都播同一首歌」。
class CeruMusicPlaylistExporter {
  static List<Map<String, dynamic>> buildSongs(List<Song> songs) =>
      songs.map(buildSong).toList();

  static Map<String, dynamic> buildSong(Song song) {
    final source = song.source ?? 'local';
    final lx = song.lx ?? const <String, dynamic>{};

    String clean(dynamic value) {
      final text = value?.toString() ?? '';
      final prefix = '${source}_';
      return text.startsWith(prefix) ? text.substring(prefix.length) : text;
    }

    final lxSongmid = clean(lx['songmid']);
    final lxHash = clean(lx['hash']);
    final rawId = lxSongmid.isNotEmpty
        ? lxSongmid
        : lxHash.isNotEmpty
            ? lxHash
            : clean(song.id);
    final isKugou = source == 'kg';

    final songmid = isKugou ? '' : (lxSongmid.isNotEmpty ? lxSongmid : rawId);
    final hash = isKugou
        ? rawId
        : lxHash.isNotEmpty
            ? lxHash
            : (song.hash != null && song.hash!.isNotEmpty
                ? clean(song.hash)
                : null);

    final types = lx['types'] is List
        ? List<dynamic>.from(lx['types'] as List)
        : <dynamic>[
            if (song.sourceQuality != null && song.sourceQuality!.isNotEmpty)
              song.sourceQuality!,
          ];

    return <String, dynamic>{
      'songmid': songmid,
      'name': song.title,
      'singer': song.artist,
      'albumName': song.album,
      'albumId': lx['albumId'] ?? '',
      'source': source,
      'interval': song.duration > 0 ? song.displayDuration : '0:00',
      'img': song.coverUrl ?? '',
      'lrc': song.lrc,
      // 未知 hash 直接不写，避免 CeruMusic 把 '' 当成有效 id。
      if (hash != null && hash.isNotEmpty) 'hash': hash,
      'types': types,
      '_types': lx['_types'] is Map
          ? Map<String, dynamic>.from(lx['_types'] as Map)
          : <String, dynamic>{},
      'typeUrl': lx['typeUrl'] is Map
          ? Map<String, dynamic>.from(lx['typeUrl'] as Map)
          : <String, dynamic>{},
      'url': lx['url'] ?? '',
      if (lx['songId'] != null) 'songId': lx['songId'],
      if (lx['copyrightId'] != null) 'copyrightId': lx['copyrightId'],
      if (song.pluginResource != null) 'pluginResource': song.pluginResource,
    };
  }
}
