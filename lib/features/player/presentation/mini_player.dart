import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../core/utils/responsive_layout.dart';
import '../../../shared/widgets/music_cover_image.dart';
import '../application/playback_controller.dart';
import '../domain/models/song.dart';
import 'widgets/play_queue_sheet.dart';

class MiniPlayer extends ConsumerWidget {
  const MiniPlayer({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = ref.watch(themeColorsProvider);
    ref.watch(currentSongIdentityProvider);
    final song = ref.read(playbackControllerProvider).currentSong;
    final isPlaying = ref.watch(
      playbackControllerProvider.select((s) => s.isPlaying),
    );
    // 与全屏播放页保持一致：加载中也显示转圈，避免「迷你=暂停、全屏=转圈」的状态不一致。
    final isLoading = ref.watch(
      playbackControllerProvider.select((s) => s.isLoading),
    );
    final controller = ref.read(playbackControllerProvider.notifier);
    if (song == null) return const SizedBox.shrink();

    // 迷你播放器是固定 56px 的紧凑布局，系统大字体/大显示设置会把两行
    // 文字撑高导致 RenderFlex 溢出（底部出现红/黄条纹与红色报错）。
    // 限制文本缩放上限，保证任意字体设置下布局都不会被撑破。
    final isTablet = ResponsiveLayout.isTablet(context);
    final height = isTablet ? 64.0 : 56.0;
    final artSize = isTablet ? 52.0 : 44.0;
    final artRadius = artSize / 2;
    final titleFontSize = isTablet ? 14.0 : 13.0;
    final subtitleFontSize = isTablet ? 12.0 : 11.0;
    final iconSize = isTablet ? 22.0 : 20.0;
    final playIconSize = isTablet ? 26.0 : 24.0;

    return MediaQuery.withClampedTextScaling(
      maxScaleFactor: 1.2,
      child: GestureDetector(
        onTap: () => context.push('/player/full'),
        child: Container(
          height: height,
          margin: EdgeInsets.symmetric(horizontal: isTablet ? 12 : AppSpacing.sm),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(height / 2),
            boxShadow: [
              BoxShadow(
                color: colors.shadow,
                blurRadius: 8,
                offset: const Offset(0, 2),
              ),
            ],
          ),
          // 裁成胶囊形，让顶边进度条的两端顺着圆角收口（CeruMusic 同款贴顶细线）。
          child: ClipRRect(
            borderRadius: BorderRadius.circular(height / 2),
            child: Stack(
              children: [
                Positioned.fill(
                  child: Row(
                    children: [
                      const SizedBox(width: AppSpacing.xs),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(artRadius),
                        child: Container(
                          width: artSize,
                          height: artSize,
                          decoration: BoxDecoration(color: colors.surfaceVariant),
                          child: _buildCover(colors, song, artSize),
                        ),
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Column(
                          mainAxisAlignment: MainAxisAlignment.center,
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              song.title,
                              style: TextStyle(
                                fontSize: titleFontSize,
                                fontWeight: FontWeight.w500,
                                color: colors.textPrimary,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            const SizedBox(height: 1),
                            Text(
                              song.artist,
                              style: TextStyle(
                                fontSize: subtitleFontSize,
                                color: colors.textHint,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ],
                        ),
                      ),
                      // 控制按钮紧凑靠右：间距略小于默认 IconButton 视觉边距，
                      // 上一首 / 播放暂停 / 下一首 / 播放队列四个按钮排成一组。
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        constraints: const BoxConstraints(minWidth: 32),
                        icon: Icon(
                          Icons.skip_previous,
                          size: iconSize,
                          color: colors.textSecondary,
                        ),
                        onPressed: () => controller.previous(),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        constraints: const BoxConstraints(minWidth: 32),
                        icon: isLoading
                            ? SizedBox(
                                width: iconSize,
                                height: iconSize,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: colors.textPrimary,
                                ),
                              )
                            : Icon(
                                isPlaying ? Icons.pause : Icons.play_arrow,
                                size: playIconSize,
                                color: colors.textPrimary,
                              ),
                        // 遵循 CeruMusic/Sollin-Music：加载期间禁用按钮，
                        // 避免用户在 URL 获取 / 换源过程中连点导致状态错乱。
                        onPressed: isLoading
                            ? null
                            : () => controller.togglePlayPause(),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        constraints: const BoxConstraints(minWidth: 32),
                        icon: Icon(
                          Icons.skip_next,
                          size: iconSize,
                          color: colors.textSecondary,
                        ),
                        onPressed: () => controller.next(),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.only(left: 4, right: 8),
                        constraints: const BoxConstraints(minWidth: 32),
                        icon: Icon(
                          Icons.queue_music,
                          size: iconSize,
                          color: colors.textSecondary,
                        ),
                        // 与全屏播放页相同的播放队列面板，点击直接弹出，无需跳转
                        onPressed: () {
                          showPlayQueueSheet(
                            context,
                            playbackState: ref.read(playbackControllerProvider),
                            controller: controller,
                          );
                        },
                      ),
                    ],
                  ),
                ),
                // 顶边进度条放在最上层，优先接收顶部区域的点击/拖动。
                const Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: _MiniProgressBar(),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildCover(ThemeColors colors, Song song, double artSize) {
    // 优先使用 coverUrl（精准匹配后的在线封面），再回退到设备本地封面
    if (song.coverUrl != null && song.coverUrl!.isNotEmpty) {
      return MusicCoverImage(
        key: ValueKey('mp_cover_img_${song.id}'),
        url: song.coverUrl,
        fit: BoxFit.cover,
        errorWidget: Icon(Icons.music_note, size: 20, color: colors.primary),
      );
    }
    if (song.mediaStoreId != null) {
      return MusicCoverImage(
        key: ValueKey('mp_cover_img_${song.id}'),
        songId: song.id,
        mediaStoreId: song.mediaStoreId,
        fit: BoxFit.cover,
        errorWidget: Icon(Icons.music_note, size: 20, color: colors.primary),
      );
    }
    return Icon(Icons.music_note, size: 20, color: colors.primary);
  }
}

/// 迷你播放器顶边的细进度条（CeruMusic 风格）。
///
/// - 视觉上是贴在胶囊上沿的 3px 细线，两端由外层 ClipRRect 顺胶囊圆角收口；
/// - 轨道用主题进度色的低透明度，已播放段用同色由浅到深的渐变；
/// - 点击跳转进度，拖动时才显示 8px 圆点，松手才真正 seek（避免拖动中频繁 seek）；
/// - 自己订阅 progress/duration，进度刷新只重建本组件，不牵动封面与按钮。
class _MiniProgressBar extends ConsumerStatefulWidget {
  const _MiniProgressBar();

  @override
  ConsumerState<_MiniProgressBar> createState() => _MiniProgressBarState();
}

class _MiniProgressBarState extends ConsumerState<_MiniProgressBar> {
  static const double _lineHeight = 3;
  static const double _hitHeight = 14;
  static const double _thumbSize = 8;

  bool _isDragging = false;
  double? _dragProgress;

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    final progress = ref.watch(
      playbackControllerProvider.select((s) => s.progress),
    );
    final duration = ref.watch(
      playbackControllerProvider.select((s) => s.duration),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final barWidth = constraints.maxWidth;
        final displayProgress = (_dragProgress ?? progress).clamp(0.0, 1.0);
        final seekEnabled = duration > Duration.zero;

        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTapUp: seekEnabled
              ? (details) => _seekTo(details.localPosition.dx / barWidth)
              : null,
          onPanStart: seekEnabled ? (_) => _beginDrag() : null,
          onPanUpdate: seekEnabled
              ? (details) => _updateDrag(details.localPosition.dx / barWidth)
              : null,
          onPanEnd: seekEnabled ? (_) => _endDrag() : null,
          onPanCancel: seekEnabled ? _endDrag : null,
          child: SizedBox(
            width: barWidth,
            height: _hitHeight,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                // 轨道
                Positioned(
                  top: 0,
                  left: 0,
                  right: 0,
                  child: Container(
                    height: _lineHeight,
                    decoration: BoxDecoration(
                      color: colors.miniPlayerProgress.withValues(alpha: 0.15),
                      borderRadius: BorderRadius.circular(_lineHeight / 2),
                    ),
                  ),
                ),
                // 已播放
                Positioned(
                  top: 0,
                  left: 0,
                  child: Container(
                    width: barWidth * displayProgress,
                    height: _lineHeight,
                    decoration: BoxDecoration(
                      gradient: LinearGradient(
                        colors: [
                          colors.miniPlayerProgress.withValues(alpha: 0.55),
                          colors.miniPlayerProgress,
                        ],
                        stops: const [0.0, 0.8],
                      ),
                      borderRadius: BorderRadius.circular(_lineHeight / 2),
                    ),
                  ),
                ),
                // 拖动滑块（仅拖动时显示）
                if (_isDragging)
                  Positioned(
                    top: 0,
                    left: (barWidth * displayProgress - _thumbSize / 2)
                        .clamp(0.0, barWidth - _thumbSize),
                    child: Container(
                      width: _thumbSize,
                      height: _thumbSize,
                      decoration: BoxDecoration(
                        color: colors.miniPlayerProgress,
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(
                            color: colors.shadow,
                            blurRadius: 4,
                            offset: const Offset(0, 1),
                          ),
                        ],
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }

  void _beginDrag() => setState(() => _isDragging = true);

  void _updateDrag(double ratio) {
    setState(() => _dragProgress = ratio.clamp(0.0, 1.0));
  }

  void _endDrag() {
    final target = _dragProgress;
    setState(() {
      _isDragging = false;
      _dragProgress = null;
    });
    if (target != null) _seekTo(target);
  }

  void _seekTo(double ratio) {
    final duration = ref.read(playbackControllerProvider).duration;
    if (duration == Duration.zero) return;
    final clamped = ratio.clamp(0.0, 1.0);
    ref.read(playbackControllerProvider.notifier).seek(
          Duration(milliseconds: (clamped * duration.inMilliseconds).round()),
        );
  }
}
