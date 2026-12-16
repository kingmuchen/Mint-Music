import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../shared/widgets/music_cover_image.dart';
import '../../../shared/widgets/song_action_sheet.dart';
import '../../../shared/widgets/song_list_item.dart';
import '../../player/application/playback_controller.dart';
import '../../player/domain/models/song.dart';
import '../application/search_providers.dart';

/// 歌手详情页。
///
/// 从歌曲三点菜单的「查看歌手」进入，集中展示同一歌手的歌曲，
/// 方便继续收听，操作路径与官方 App 一致。
class MusicDetailPage extends ConsumerStatefulWidget {
  const MusicDetailPage({
    super.key,
    required this.name,
    required this.kind,
    required this.source,
    this.coverUrl,
  });

  /// 歌手名或专辑名。
  final String name;

  /// `'artist'` 或 `'album'`。
  final String kind;

  /// 歌曲所属音源；`'local'` 表示本地歌曲。
  final String source;

  /// 从当前歌曲带过来的封面（专辑详情优先使用）。
  final String? coverUrl;

  bool get isArtist => kind == 'artist';

  @override
  ConsumerState<MusicDetailPage> createState() => _MusicDetailPageState();
}

class _MusicDetailPageState extends ConsumerState<MusicDetailPage> {
  String get _providerKey => '${widget.kind}|${widget.source}|${widget.name}';

  void _playAll(List<Song> songs) {
    if (songs.isEmpty) return;
    ref.read(playbackControllerProvider.notifier).setQueue(songs);
  }

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    final songsAsync = ref.watch(musicDetailSongsProvider(_providerKey));
    final currentSong = ref.watch(
      playbackControllerProvider.select((s) => s.currentSong),
    );

    return Scaffold(
      backgroundColor: colors.background,
      body: SafeArea(
        child: Column(
          children: [
            _buildHeader(context, colors),
            Expanded(
              child: songsAsync.when(
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (_, _) => Center(
                  child: Text(
                    context.tr('加载失败'),
                    style: TextStyle(color: colors.textHint),
                  ),
                ),
                data: (songs) {
                  if (songs.isEmpty) {
                    return Center(
                      child: Text(
                        context.tr('暂无歌曲'),
                        style: TextStyle(color: colors.textHint),
                      ),
                    );
                  }
                  return ListView.builder(
                    padding: EdgeInsets.only(
                      top: AppSpacing.sm,
                      bottom: AppSpacing.miniPlayerHeight + AppSpacing.lg,
                    ),
                    itemCount: songs.length,
                    itemExtent: SongListItem.itemExtent,
                    addAutomaticKeepAlives: false,
                    itemBuilder: (context, index) {
                      final song = songs[index];
                      return SongListItem(
                        song: song,
                        index: index,
                        isPlaying: currentSong?.id == song.id,
                        onPlayTap: () => ref
                            .read(playbackControllerProvider.notifier)
                            .setQueue(songs, startIndex: index),
                        onMenuTap: () => SongActionSheet.show(
                          context,
                          song: song,
                          playlistSongs: songs,
                        ),
                      );
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context, ThemeColors colors) {
    final label = widget.isArtist ? context.tr('歌手') : context.tr('专辑');
    final art = widget.isArtist
        ? _buildArtistAvatar(colors)
        : MusicCoverImage(
            url: widget.coverUrl,
            width: 96,
            height: 96,
            fit: BoxFit.cover,
            errorWidget: _buildPlaceholder(colors, Icons.album, 96),
          );

    return Container(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.lg,
        AppSpacing.md,
        AppSpacing.lg,
        AppSpacing.lg,
      ),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [colors.primary.withValues(alpha: 0.15), colors.background],
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
        ),
      ),
      child: Column(
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: GestureDetector(
              onTap: () => context.pop(),
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.xs),
                child: Icon(
                  Icons.arrow_back,
                  size: 24,
                  color: colors.textPrimary,
                ),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.lg),
          Row(
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(AppRadius.lg),
                child: art,
              ),
              const SizedBox(width: AppSpacing.lg),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      label,
                      style: TextStyle(fontSize: 12, color: colors.textHint),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      widget.name,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                        color: colors.textPrimary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: AppSpacing.lg),
          Consumer(
            builder: (context, ref, _) {
              final songsAsync = ref.watch(
                musicDetailSongsProvider(_providerKey),
              );
              final count = songsAsync.maybeWhen(
                data: (songs) => songs.length,
                orElse: () => 0,
              );
              return SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => songsAsync.whenData(_playAll),
                  icon: const Icon(Icons.play_arrow),
                  label: Text(
                    '${context.tr('播放全部')}${count > 0 ? ' ($count)' : ''}',
                  ),
                ),
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _buildArtistAvatar(ThemeColors colors) {
    return Container(
      width: 96,
      height: 96,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            colors.primary.withValues(alpha: 0.5),
            colors.surfaceVariant,
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Icon(Icons.person, size: 48, color: colors.textHint),
    );
  }

  Widget _buildPlaceholder(
    ThemeColors colors,
    IconData icon,
    double size,
  ) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [
            colors.primary.withValues(alpha: 0.4),
            colors.surfaceVariant,
          ],
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
      ),
      child: Icon(icon, size: size / 2, color: colors.textHint),
    );
  }
}
