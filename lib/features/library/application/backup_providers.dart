import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../data/backup_service.dart';
import 'playlist_providers.dart';
import 'recently_played_providers.dart';

final backupServiceProvider = Provider<BackupService>((ref) {
  return BackupService(
    playlists: ref.read(playlistRepositoryProvider),
    history: ref.read(recentlyPlayedRepositoryProvider),
  );
});
