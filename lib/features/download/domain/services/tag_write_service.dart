import 'dart:io';
import 'dart:typed_data';
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../../../player/domain/models/song.dart';
import '../../../player/domain/services/lyric_parser.dart';

class TagWriteService {
  static const _channel = MethodChannel('com.mintmusic/tag_writer');

  Future<void> processSongFiles(
    String songPath,
    Song songInfo, {
    required bool basicInfo,
    required bool cover,
    required bool lyrics,
    required bool downloadLyrics,
    required String lyricFormat,
  }) async {
    final file = File(songPath);
    if (!await file.exists()) return;
    if (!_isAudioFile(songPath)) return;

    debugPrint(
      '[TagWriteService] processSongFiles: path=$songPath, basicInfo=$basicInfo, cover=$cover, lyrics=$lyrics, downloadLyrics=$downloadLyrics, lyricFormat=$lyricFormat',
    );

    final baseName = _baseNameWithoutExt(songPath);
    final dirName = file.parent.path;
    String? coverPath;
    Uint8List? coverBytes;

    try {
      if (cover && songInfo.coverUrl != null && songInfo.coverUrl!.isNotEmpty) {
        try {
          final coverRes = await Dio().get<List<int>>(
            songInfo.coverUrl!,
            options: Options(
              responseType: ResponseType.bytes,
              receiveTimeout: const Duration(seconds: 8),
            ),
          );
          final rawBytes = coverRes.data;
          if (rawBytes != null && rawBytes.isNotEmpty) {
            coverBytes = Uint8List.fromList(rawBytes);
            final coverExt = _resolveCoverExt(
              songInfo.coverUrl!,
              coverRes.headers.value('content-type'),
            );
            coverPath = '$dirName${Platform.pathSeparator}$baseName$coverExt';
            await File(coverPath).writeAsBytes(coverBytes!);
            debugPrint(
              '[TagWriteService] 封面已下载: $coverPath (${coverBytes!.length} bytes)',
            );
          }
        } catch (e) {
          debugPrint('[TagWriteService] 下载封面失败: $e');
          coverPath = null;
          coverBytes = null;
        }
      }

      // 对齐 CeruMusic：先按目标格式导出一份歌词文本，内嵌标签与旁车
      // 文件共用同一份内容，避免两份歌词一个逐字、一个普通。
      String? lyricText;
      if ((lyrics || downloadLyrics) &&
          songInfo.lrc != null &&
          songInfo.lrc!.isNotEmpty) {
        lyricText = lyricFormat == 'word-by-word'
            ? _convertLrcFormat(songInfo.lrc!)
            : _convertToStandardLrc(songInfo.lrc!);
        if (lyricText.isEmpty) lyricText = null;
      }

      if (downloadLyrics && lyricText != null) {
        try {
          final lrcPath = '$dirName${Platform.pathSeparator}$baseName.lrc';
          await File(lrcPath).writeAsString(lyricText);
          debugPrint('[TagWriteService] 歌词文件已保存: $lrcPath');
        } catch (e) {
          debugPrint('[TagWriteService] 单独下载歌词文件失败: $e');
        }
      }

      final String? lrcToEmbed = lyrics ? lyricText : null;

      // 对齐 CeruMusic: basic info 始终写入（title, artist, album, albumArtist）
      final useBasicInfo = basicInfo;
      final useArtwork = cover && coverBytes != null;

      final titleStr = useBasicInfo
          ? (songInfo.title.isNotEmpty ? songInfo.title : '未知曲目')
          : null;
      final artistStr = useBasicInfo
          ? (songInfo.artist.isNotEmpty ? songInfo.artist : '未知艺术家')
          : null;
      final albumStr = useBasicInfo
          ? (songInfo.album.isNotEmpty ? songInfo.album : '未知专辑')
          : null;
      final albumArtistStr = useBasicInfo
          ? (songInfo.artist.isNotEmpty ? songInfo.artist : '未知艺术家')
          : null;

      if (useArtwork) {
        debugPrint(
          '[TagWriteService] 写入标签+封面: title=$titleStr, artist=$artistStr, album=$albumStr, hasLyrics=${lrcToEmbed != null}, artworkSize=${coverBytes?.length}',
        );
        await writeTagsAndArtwork(
          songPath,
          title: titleStr,
          artist: artistStr,
          album: albumStr,
          albumArtist: albumArtistStr,
          lyrics: lrcToEmbed,
          artwork: coverBytes!,
        );
      } else if (useBasicInfo || lrcToEmbed != null) {
        debugPrint(
          '[TagWriteService] 写入标签: title=$titleStr, artist=$artistStr, album=$albumStr, hasLyrics=${lrcToEmbed != null}',
        );
        await writeTags(
          songPath,
          title: titleStr,
          artist: artistStr,
          album: albumStr,
          albumArtist: albumArtistStr,
          lyrics: lrcToEmbed,
        );
      } else {
        debugPrint('[TagWriteService] 无需写入标签');
      }
    } catch (e) {
      debugPrint('[TagWriteService] 写入音乐元信息或LRC文件失败: $e');
    } finally {
      if (coverPath != null) {
        final coverFile = File(coverPath);
        if (await coverFile.exists()) {
          await coverFile.delete().catchError((_) {});
          debugPrint('[TagWriteService] 临时封面文件已删除: $coverPath');
        }
      }
    }
  }

  /// 原生写入器（jaudiotagger）能可靠处理的扩展名。
  /// WAV 会被原生侧直接跳过，APE / DSD / DFF / DSF 支持不完整，均不在此列。
  static bool isSupportedFormat(String filePath) {
    final dot = filePath.lastIndexOf('.');
    if (dot < 0) return false;
    return const {'.mp3', '.flac', '.m4a', '.aac', '.ogg', '.wma'}
        .contains(filePath.substring(dot).toLowerCase());
  }

  /// 供「编辑标签」页调用：把表单内容直接写进音频文件。
  ///
  /// - 传 `null` 表示不修改该字段；传空字符串表示清空该字段。
  /// - [artworkPath] 是用户从本地选中的图片；[artworkUrl] 是在线匹配得到的网络封面。
  ///   二者只会取一个，优先本地图片。
  Future<void> writeLocalTags(
    String filePath, {
    String? title,
    String? artist,
    String? album,
    String? albumArtist,
    String? year,
    String? genre,
    String? lyrics,
    String? artworkPath,
    String? artworkUrl,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      throw FileSystemException('音频文件不存在', filePath);
    }

    Uint8List? artwork;
    if (artworkPath != null && artworkPath.isNotEmpty) {
      final image = File(artworkPath);
      if (await image.exists()) {
        final bytes = await image.readAsBytes();
        if (bytes.isNotEmpty) artwork = bytes;
      }
    } else if (artworkUrl != null &&
        artworkUrl.isNotEmpty &&
        artworkUrl.startsWith('http')) {
      try {
        final response = await Dio().get<List<int>>(
          artworkUrl,
          options: Options(
            responseType: ResponseType.bytes,
            receiveTimeout: const Duration(seconds: 8),
          ),
        );
        final bytes = response.data;
        if (bytes != null && bytes.isNotEmpty) {
          artwork = Uint8List.fromList(bytes);
        }
      } catch (e) {
        debugPrint('[TagWriteService] 下载在线封面失败: $e');
      }
    }

    if (artwork != null) {
      await writeTagsAndArtwork(
        filePath,
        title: title,
        artist: artist,
        album: album,
        albumArtist: albumArtist,
        lyrics: lyrics,
        year: year,
        genre: genre,
        artwork: artwork,
      );
    } else {
      await writeTags(
        filePath,
        title: title,
        artist: artist,
        album: album,
        albumArtist: albumArtist,
        lyrics: lyrics,
        year: year,
        genre: genre,
      );
    }
  }

  Future<void> writeTags(
    String filePath, {
    String? title,
    String? artist,
    String? album,
    String? albumArtist,
    String? lyrics,
    String? year,
    String? genre,
  }) async {
    try {
      final args = <String, dynamic>{
        'filePath': filePath,
        if (title != null) 'title': title,
        if (artist != null) 'artist': artist,
        if (album != null) 'album': album,
        if (albumArtist != null) 'albumArtist': albumArtist,
        if (lyrics != null) 'lyrics': lyrics,
        if (year != null) 'year': year,
        if (genre != null) 'genre': genre,
      };
      debugPrint('[TagWriteService] writeTags args: $args');
      await _channel.invokeMethod<bool>('writeTags', args);
      debugPrint('[TagWriteService] writeTags 成功');
    } on PlatformException catch (e) {
      debugPrint(
        '[TagWriteService] writeTags PlatformException: ${e.code} - ${e.message}',
      );
      rethrow;
    }
  }

  Future<void> writeArtwork(String filePath, Uint8List artwork) async {
    try {
      debugPrint(
        '[TagWriteService] writeArtwork: path=$filePath, size=${artwork.length}',
      );
      await _channel.invokeMethod<bool>('writeArtwork', {
        'filePath': filePath,
        'artwork': artwork,
      });
      debugPrint('[TagWriteService] writeArtwork 成功');
    } on PlatformException catch (e) {
      debugPrint(
        '[TagWriteService] writeArtwork PlatformException: ${e.code} - ${e.message}',
      );
      rethrow;
    }
  }

  Future<void> writeTagsAndArtwork(
    String filePath, {
    String? title,
    String? artist,
    String? album,
    String? albumArtist,
    String? lyrics,
    String? year,
    String? genre,
    Uint8List? artwork,
  }) async {
    try {
      final args = <String, dynamic>{
        'filePath': filePath,
        if (title != null) 'title': title,
        if (artist != null) 'artist': artist,
        if (album != null) 'album': album,
        if (albumArtist != null) 'albumArtist': albumArtist,
        if (lyrics != null) 'lyrics': lyrics,
        if (year != null) 'year': year,
        if (genre != null) 'genre': genre,
        if (artwork != null) 'artwork': artwork,
      };
      debugPrint(
        '[TagWriteService] writeTagsAndArtwork args: filePath=$filePath, title=$title, artist=$artist, album=$album, albumArtist=$albumArtist, year=$year, genre=$genre, hasLyrics=${lyrics != null}, hasArtwork=${artwork != null}',
      );
      await _channel.invokeMethod<bool>('writeTagsAndArtwork', args);
      debugPrint('[TagWriteService] writeTagsAndArtwork 成功');
    } on PlatformException catch (e) {
      debugPrint(
        '[TagWriteService] writeTagsAndArtwork PlatformException: ${e.code} - ${e.message}',
      );
      rethrow;
    }
  }

  bool _isAudioFile(String filePath) {
    final ext = filePath.substring(filePath.lastIndexOf('.')).toLowerCase();
    return [
      '.mp3',
      '.flac',
      '.wav',
      '.aac',
      '.m4a',
      '.ogg',
      '.wma',
    ].contains(ext);
  }

  String _baseNameWithoutExt(String filePath) {
    final lastSep = filePath.lastIndexOf(Platform.pathSeparator);
    final lastDot = filePath.lastIndexOf('.');
    if (lastDot <= lastSep) return filePath.substring(lastSep + 1);
    return filePath.substring(lastSep + 1, lastDot);
  }

  String _resolveCoverExt(String imgUrl, String? contentType) {
    final validExts = {'.jpg', '.jpeg', '.png', '.webp', '.bmp'};
    String? urlExt;
    try {
      final uri = Uri.parse(imgUrl);
      final pathname = uri.path;
      final i = pathname.lastIndexOf('.');
      if (i != -1) {
        urlExt = pathname.substring(i).toLowerCase();
      }
    } catch (_) {}

    if (urlExt != null && validExts.contains(urlExt)) {
      return urlExt == '.jpeg' ? '.jpg' : urlExt;
    }

    if (contentType != null) {
      if (contentType.contains('image/png')) return '.png';
      if (contentType.contains('image/webp')) return '.webp';
      if (contentType.contains('image/jpeg') ||
          contentType.contains('image/jpg'))
        return '.jpg';
      if (contentType.contains('image/bmp')) return '.bmp';
    }

    return '.jpg';
  }

  /// 逐字歌词格式转换（对齐 CeruMusic 的统一导出链路）：
  /// - 先用与在线播放相同的 [parseLyricAuto] 识别 QRC / YRC / KRC / LRCx /
  ///   MRC / TTML / v2 CrLyric JSON 等格式；
  /// - 只要解析结果含词级时间轴，就导出为增强 LRC（逐字 LRC），
  ///   这样下载后从标签或旁车文件读回仍能逐字显示；
  /// - 没有词级时间轴时才降级为标准 LRC。
  String _convertLrcFormat(String lrc) {
    if (lrc.isEmpty) return '';

    // 已经是增强 LRC：原样保留，避免重复解析丢失翻译等附加信息。
    if (isEnhancedLrcFormat(lrc)) return lrc;

    final parsed = parseLyricAuto(lrc);
    if (parsed.any((line) => line.isYrc)) {
      final exported = exportEnhancedLrc(parsed);
      if (exported.isNotEmpty) return exported;
    }

    // 老版本内置源可能返回正则能识别但统一解析器未覆盖的方言。
    final legacy = _convertWordByWordToEnhancedLrc(lrc);
    if (legacy.isNotEmpty) return legacy;

    return _convertToStandardLrc(lrc);
  }

  /// 将 YRC/QRC/KRC 格式转换为增强 LRC 格式
  /// YRC 格式: [lineMs,lineDur]text(wordMs,dur,0)text(wordMs,dur,0)text
  /// QRC 格式: [lineMs,lineDur](wordMs,dur,0)text(wordMs,dur,0)text
  /// KRC 格式: [lineMs,lineDur]<wordMs,dur,0>text<wordMs,dur,0>text
  /// 输出: [mm:ss.ms]<mm:ss.ms>text
  String _convertWordByWordToEnhancedLrc(String lrc) {
    if (lrc.isEmpty) return '';

    final lines = <String>[];
    // 匹配行头 [lineMs,lineDur]
    final lineRegExp = RegExp(r'^\[(\d+),(\d+)\](.*)$');
    // 匹配 YRC/QRC 词标签 (wordMs,dur,0) 或 KRC 标签 <wordMs,dur,0>
    final wordRegExp = RegExp(r'[(<](\d+),(\d+)(?:,\d+)?[)>]');

    for (final rawLine in lrc.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;

      final lineMatch = lineRegExp.firstMatch(line);
      if (lineMatch == null) continue;

      final lineStartMs = int.parse(lineMatch.group(1)!);
      final content = lineMatch.group(3)!;

      // 提取所有词标签的位置
      final tagMatches = wordRegExp.allMatches(content).toList();
      if (tagMatches.isEmpty) continue;

      // 构建词列表：(绝对开始时间, 词文本)
      final words = <MapEntry<int, String>>[];

      // 处理第一个标签之前的文本（QRC格式的第一个字在第一个标签之前）
      if (tagMatches.first.start > 0) {
        final firstWordText = content
            .substring(0, tagMatches.first.start)
            .trim();
        if (firstWordText.isNotEmpty) {
          // 使用行开始时间作为第一个字的时间
          words.add(MapEntry(lineStartMs, firstWordText));
        }
      }

      for (int i = 0; i < tagMatches.length; i++) {
        final tagMatch = tagMatches[i];
        final absStartMs = int.parse(tagMatch.group(1)!);

        // 词文本在当前标签之后，下一个标签之前
        final textStart = tagMatch.end;
        final textEnd = i + 1 < tagMatches.length
            ? tagMatches[i + 1].start
            : content.length;
        final wordText = content.substring(textStart, textEnd).trim();

        if (wordText.isNotEmpty) {
          words.add(MapEntry(absStartMs, wordText));
        }
      }

      if (words.isEmpty) continue;

      // 构建增强 LRC 行: [mm:ss.ms]<mm:ss.ms>text
      final buffer = StringBuffer();
      buffer.write(_formatLrcTimestamp(lineStartMs));
      for (final entry in words) {
        // <mm:ss.ms>text
        final ms = entry.key;
        final mm = (ms ~/ 60000).toString().padLeft(2, '0');
        final ss = ((ms % 60000) ~/ 1000).toString().padLeft(2, '0');
        final xxx = (ms % 1000).toString().padLeft(3, '0');
        buffer.write('<$mm:$ss.$xxx>');
        buffer.write(entry.value);
      }
      lines.add(buffer.toString());
    }

    return lines.join('\n');
  }

  String _convertToStandardLrc(String lrc) {
    if (lrc.isEmpty) return '';

    final lines = parseLyricAuto(lrc);
    if (lines.isNotEmpty) {
      final buffer = StringBuffer();
      for (final line in lines) {
        final text = line.plainText.trim();
        if (text.isEmpty) continue;
        buffer.writeln('${_formatLrcTimestamp(line.startTimeMs)}$text');
      }
      final converted = buffer.toString().trim();
      if (converted.isNotEmpty) return converted;
    }

    return _cleanRawLrc(lrc);
  }

  String _formatLrcTimestamp(int ms) {
    final mm = (ms ~/ 60000).toString().padLeft(2, '0');
    final ss = ((ms % 60000) ~/ 1000).toString().padLeft(2, '0');
    final xxx = (ms % 1000).toString().padLeft(3, '0');
    return '[$mm:$ss.$xxx]';
  }

  /// 解析失败时的兜底清洗：保留行首时间戳，剥离所有词级标记，
  /// 避免普通播放器把标签当歌词文本显示。
  String _cleanRawLrc(String lrc) {
    final buffer = StringBuffer();
    final lineRegExp = RegExp(r'^\[(\d{1,2}):(\d{2})[.:](\d{1,3})\](.*)$');
    for (final rawLine in lrc.split('\n')) {
      final line = rawLine.trim();
      if (line.isEmpty) continue;
      final m = lineRegExp.firstMatch(line);
      if (m == null) continue;
      final head = line.substring(0, m.group(0)!.indexOf(']') + 1);
      final text = m
          .group(4)!
          .replaceAll(RegExp(r'[(（]\d+[,，]\d+(?:[,，]\d+)?[)）]'), '')
          .replaceAll(RegExp(r'<\d+(?:,\d+)+>'), '')
          .replaceAll(
            RegExp(r'[\[\［]\d{1,2}:\d{1,2}(?:[.:]\d{1,3})?[\]\］]'),
            '',
          )
          .trim();
      if (text.isEmpty) continue;
      buffer.writeln('$head$text');
    }
    return buffer.toString().trim();
  }
}
