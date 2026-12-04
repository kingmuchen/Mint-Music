import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../domain/models/backup_data.dart';
import 'backup_merge.dart';
import 'playlist_repository.dart';
import 'recently_played_repository.dart';

class BackupResult {
  final int playlistCount;
  final int historyCount;

  const BackupResult({
    required this.playlistCount,
    required this.historyCount,
  });
}

/// 备份/恢复服务：把「我的歌单（含我的收藏）+ 播放历史」导出为一个 JSON 文件，
/// 并支持合并或覆盖两种恢复方式。
class BackupService {
  final PlaylistRepository _playlistRepo;
  final RecentlyPlayedRepository _historyRepo;

  BackupService({
    PlaylistRepository? playlists,
    RecentlyPlayedRepository? history,
  })  : _playlistRepo = playlists ?? PlaylistRepository(),
        _historyRepo = history ?? RecentlyPlayedRepository();

  Future<BackupData> collect() async {
    final playlists = await _playlistRepo.loadPlaylists();
    final history = await _historyRepo.loadHistory();
    return BackupData(
      version: BackupData.currentVersion,
      exportedAt: DateTime.now().toIso8601String(),
      playlists: playlists,
      history: history,
    );
  }

  /// 生成备份文件并返回它。
  /// [directory] 为用户自定义的备份目录；为空时回退到应用文档目录。
  Future<File> exportToFile({String? directory}) async {
    final data = await collect();
    final targetPath = (directory != null && directory.isNotEmpty)
        ? directory
        : (await getApplicationDocumentsDirectory()).path;
    final targetDir = Directory(targetPath);
    if (!await targetDir.exists()) {
      await targetDir.create(recursive: true);
    }
    final now = DateTime.now();
    String pad(int v) => v.toString().padLeft(2, '0');
    final stamp = '${now.year}${pad(now.month)}${pad(now.day)}_'
        '${pad(now.hour)}${pad(now.minute)}${pad(now.second)}';
    final file = File('$targetPath/mintmusic_backup_$stamp.json');
    await file.writeAsString(data.toJsonString());
    return file;
  }

  Future<BackupData> readFile(String path) async {
    final file = File(path);
    if (!await file.exists()) {
      throw const FormatException('备份文件不存在');
    }
    return BackupData.fromJsonString(await file.readAsString());
  }

  /// [overwrite] 为 true 时用备份内容整体替换现有数据；否则按 id 合并去重。
  Future<BackupResult> restore(
    BackupData backup, {
    required bool overwrite,
  }) async {
    final currentPlaylists = await _playlistRepo.loadPlaylists();
    final currentHistory = await _historyRepo.loadHistory();

    final playlists = mergeBackupPlaylists(
      overwrite ? const [] : currentPlaylists,
      backup.playlists,
    );
    final history = mergeBackupHistory(
      overwrite ? const [] : currentHistory,
      backup.history,
    );

    await _playlistRepo.savePlaylists(playlists);
    await _historyRepo.saveHistory(history);

    return BackupResult(
      playlistCount: playlists.length,
      historyCount: history.length,
    );
  }
}
