import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/l10n/l10n.dart';
import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../../../core/utils/responsive_layout.dart';
import '../../../shared/widgets/music_cover_image.dart';
import '../application/playlist_providers.dart';
import '../../player/application/playback_controller.dart';
import '../../plugin/application/plugin_providers.dart';
import '../../plugin/application/v2/v2_plugin_service.dart';
import '../domain/models/playlist.dart' as local_playlist;
import '../../discover/domain/models/playlist.dart' as discover_playlist;
import '../utils/cerumusic_playlist_importer.dart';

class LibraryPage extends ConsumerWidget {
  const LibraryPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final colors = ref.watch(themeColorsProvider);
    final playlistsAsync = ref.watch(playlistsProvider);
    final pluginSections = ref.watch(v2PlaylistSectionsProvider);

    return Scaffold(
      backgroundColor: colors.background,
      body: SafeArea(
        bottom: false,
        child: Column(
          children: [
            _buildHeader(context, colors),
            _buildActionButtons(context, colors, ref),
            const SizedBox(height: AppSpacing.md),
            Expanded(
              child: playlistsAsync.when(
                data: (playlists) => CustomScrollView(
                  slivers: [
                    // 本地歌单在上，插件账号歌单/收藏夹作为补充区块排在下方。
                    if (playlists.isEmpty)
                      SliverToBoxAdapter(
                        child: SizedBox(
                          height: 200,
                          child: _buildEmptyState(context, colors),
                        ),
                      )
                    else
                      SliverPadding(
                        padding: EdgeInsets.fromLTRB(
                          ResponsiveLayout.horizontalPadding(context),
                          0,
                          ResponsiveLayout.horizontalPadding(context),
                          pluginSections.isEmpty
                              ? AppSpacing.miniPlayerHeight + AppSpacing.lg
                              : AppSpacing.md,
                        ),
                        sliver: _buildPlaylistGridSliver(
                          context,
                          colors,
                          playlists,
                          ref,
                        ),
                      ),
                    if (pluginSections.isNotEmpty)
                      SliverToBoxAdapter(
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(
                            ResponsiveLayout.horizontalPadding(context),
                            0,
                            ResponsiveLayout.horizontalPadding(context),
                            AppSpacing.miniPlayerHeight + AppSpacing.lg,
                          ),
                          child: _buildPluginSections(
                            context,
                            colors,
                            pluginSections,
                          ),
                        ),
                      ),
                  ],
                ),
                loading: () => const Center(child: CircularProgressIndicator()),
                error: (e, _) => Center(
                  child: Text(context.tr('加载失败'), style: TextStyle(color: colors.textHint)),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildHeader(BuildContext context, ThemeColors colors) {
    final isTablet = ResponsiveLayout.isTablet(context);
    return Padding(
      padding: EdgeInsets.symmetric(
        horizontal: ResponsiveLayout.horizontalPadding(context),
        vertical: AppSpacing.md,
      ),
      child: Row(
        children: [
          Text(
            context.tr('我的歌单'),
            style: TextStyle(
              fontSize: isTablet ? 26 : 22,
              fontWeight: FontWeight.bold,
              color: colors.textPrimary,
            ),
          ),
          const Spacer(),
          GestureDetector(
            onTap: () => context.push('/recently-played'),
            child: Icon(Icons.history, size: isTablet ? 26 : 22, color: colors.textSecondary),
          ),
        ],
      ),
    );
  }

  Widget _buildActionButtons(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
  ) {
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: ResponsiveLayout.horizontalPadding(context)),
      child: Row(
        children: [
          GestureDetector(
            onTap: () => _showCreateDialog(context, colors, ref),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.sm,
              ),
              decoration: BoxDecoration(
                color: colors.primary,
                borderRadius: BorderRadius.circular(AppRadius.full),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.add, size: 16, color: colors.textOnPrimary),
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    context.tr('新建歌单'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: colors.textOnPrimary,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: AppSpacing.md),
          GestureDetector(
            onTap: () => _showImportDialog(context, colors, ref),
            child: Container(
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.lg,
                vertical: AppSpacing.sm,
              ),
              decoration: BoxDecoration(
                border: Border.all(color: colors.textHint),
                borderRadius: BorderRadius.circular(AppRadius.full),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.file_download,
                    size: 16,
                    color: colors.textSecondary,
                  ),
                  const SizedBox(width: AppSpacing.xs),
                  Text(
                    context.tr('导入'),
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: colors.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// CeruMusic `contributes.playlistSections`：插件在「我的歌单」页贡献的区块。
  Widget _buildPluginSections(
    BuildContext context,
    ThemeColors colors,
    List<V2PlaylistSectionEntry> sections,
  ) {
    // 外层 SliverPadding 已经加了 horizontalPadding，这里不能再加一层，
    // 否则插件区块左右各多缩进 16，卡片无法与原生歌单两端对齐。
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final section in sections) ...[
          PluginPlaylistSection(section: section),
          const SizedBox(height: AppSpacing.xs),
        ],
      ],
    );
  }

  Widget _buildEmptyState(BuildContext context, ThemeColors colors) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            Icons.library_music,
            size: 64,
            color: colors.textHint.withValues(alpha: 0.3),
          ),
          const SizedBox(height: AppSpacing.md),
          Text(context.tr('还没有歌单'), style: TextStyle(fontSize: 16, color: colors.textHint)),
          const SizedBox(height: AppSpacing.sm),
          Text(
            context.tr('点击上方"新建歌单"开始创建'),
            style: TextStyle(
              fontSize: 13,
              color: colors.textHint.withValues(alpha: 0.6),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlaylistGridSliver(
    BuildContext context,
    ThemeColors colors,
    List<local_playlist.Playlist> playlists,
    WidgetRef ref,
  ) {
    final isTablet = ResponsiveLayout.isTablet(context);
    final crossAxisCount = ResponsiveLayout.gridCrossAxisCount(context);
    final spacing = ResponsiveLayout.gridSpacing(context);

    return SliverGrid(
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: crossAxisCount,
        childAspectRatio: isTablet ? 0.85 : 0.8,
        crossAxisSpacing: spacing,
        mainAxisSpacing: spacing,
      ),
      delegate: SliverChildBuilderDelegate(
        (context, index) =>
            _buildPlaylistCard(context, colors, playlists[index], index, ref),
        childCount: playlists.length,
        addAutomaticKeepAlives: false,
        addRepaintBoundaries: true,
      ),
    );
  }

  Widget _buildPlaylistCard(
    BuildContext context,
    ThemeColors colors,
    local_playlist.Playlist playlist,
    int index,
    WidgetRef ref,
  ) {
    return GestureDetector(
      onTap: () => context.push('/library/playlist/${playlist.id}'),
      child: Container(
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        clipBehavior: Clip.antiAlias,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(
                    color: colors.surfaceVariant,
                    child: _buildPlaylistCover(colors, playlist),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.all(AppSpacing.sm),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    playlist.name,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: colors.textPrimary,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  const SizedBox(height: 2),
                  Text(
                    context.tr('${playlist.songCount}首歌曲'),
                    style: TextStyle(fontSize: 11, color: colors.textHint),
                  ),
                  const SizedBox(height: AppSpacing.sm),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      _PlaylistAction(
                        icon: Icons.play_arrow,
                        label: context.tr('播放'),
                        color: colors.primary,
                        onTap: () {
                          if (playlist.songs.isNotEmpty) {
                            ref
                                .read(playbackControllerProvider.notifier)
                                .setQueue(playlist.songs, startIndex: 0);
                          }
                        },
                      ),
                      _PlaylistAction(
                        icon: Icons.edit,
                        label: context.tr('编辑'),
                        color: colors.textHint,
                        onTap: () =>
                            _showEditDialog(context, colors, ref, playlist),
                      ),
                      _PlaylistAction(
                        icon: Icons.delete,
                        label: context.tr('删除'),
                        color: colors.textHint,
                        onTap: () =>
                            _confirmDelete(context, colors, ref, playlist),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPlaylistCover(
    ThemeColors colors,
    local_playlist.Playlist playlist,
  ) {
    // 优先使用歌单自己的封面
    if (playlist.coverImgUrl.isNotEmpty) {
      return SizedBox.expand(
        child: MusicCoverImage(
          key: ValueKey(playlist.coverImgUrl),
          url: playlist.coverImgUrl,
          fit: BoxFit.cover,
          errorWidget: Center(
            child: Icon(Icons.music_note, size: 40, color: colors.textHint),
          ),
        ),
      );
    }

    // 没有歌单封面则使用第一首歌的封面
    final firstSong = playlist.songs.isNotEmpty ? playlist.songs.first : null;
    if (firstSong == null) {
      return Center(
        child: Icon(Icons.music_note, size: 40, color: colors.textHint),
      );
    }

    if (firstSong.mediaStoreId != null) {
      return SizedBox.expand(
        child: MusicCoverImage(
          key: ValueKey('lib_cover_${firstSong.id}'),
          songId: firstSong.id,
          mediaStoreId: firstSong.mediaStoreId,
          fit: BoxFit.cover,
          errorWidget: Center(
            child: Icon(Icons.music_note, size: 40, color: colors.textHint),
          ),
        ),
      );
    }

    if (firstSong.coverUrl != null && firstSong.coverUrl!.isNotEmpty) {
      return SizedBox.expand(
        child: MusicCoverImage(
          url: firstSong.coverUrl,
          fit: BoxFit.cover,
          errorWidget: Center(
            child: Icon(Icons.music_note, size: 40, color: colors.textHint),
          ),
        ),
      );
    }

    return Center(
      child: Icon(Icons.music_note, size: 40, color: colors.textHint),
    );
  }

  void _showCreateDialog(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
  ) {
    final controller = TextEditingController();
    final descController = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text(context.tr('新建歌单'), style: TextStyle(color: colors.textPrimary)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                hintText: context.tr('歌单名称'),
                hintStyle: TextStyle(color: colors.textHint),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.divider),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.primary),
                ),
              ),
              style: TextStyle(color: colors.textPrimary),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: descController,
              decoration: InputDecoration(
                hintText: context.tr('歌单描述（可选）'),
                hintStyle: TextStyle(color: colors.textHint),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.divider),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.primary),
                ),
              ),
              style: TextStyle(color: colors.textPrimary),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(context.tr('取消'), style: TextStyle(color: colors.textHint)),
          ),
          TextButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                ref
                    .read(playlistsProvider.notifier)
                    .createPlaylist(
                      name,
                      description: descController.text.trim(),
                    );
                Navigator.pop(ctx);
              }
            },
            child: Text(context.tr('创建'), style: TextStyle(color: colors.primary)),
          ),
        ],
      ),
    );
  }

  void _showEditDialog(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
    local_playlist.Playlist playlist,
  ) {
    final controller = TextEditingController(text: playlist.name);
    final descController = TextEditingController(text: playlist.description);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text(context.tr('编辑歌单'), style: TextStyle(color: colors.textPrimary)),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: controller,
              autofocus: true,
              decoration: InputDecoration(
                hintText: context.tr('歌单名称'),
                hintStyle: TextStyle(color: colors.textHint),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.divider),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.primary),
                ),
              ),
              style: TextStyle(color: colors.textPrimary),
            ),
            const SizedBox(height: AppSpacing.sm),
            TextField(
              controller: descController,
              decoration: InputDecoration(
                hintText: context.tr('歌单描述（可选）'),
                hintStyle: TextStyle(color: colors.textHint),
                enabledBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.divider),
                ),
                focusedBorder: UnderlineInputBorder(
                  borderSide: BorderSide(color: colors.primary),
                ),
              ),
              style: TextStyle(color: colors.textPrimary),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(context.tr('取消'), style: TextStyle(color: colors.textHint)),
          ),
          TextButton(
            onPressed: () {
              final name = controller.text.trim();
              if (name.isNotEmpty) {
                ref
                    .read(playlistsProvider.notifier)
                    .updatePlaylist(
                      playlist.copyWith(
                        name: name,
                        description: descController.text.trim(),
                      ),
                    );
                Navigator.pop(ctx);
              }
            },
            child: Text(context.tr('保存'), style: TextStyle(color: colors.primary)),
          ),
        ],
      ),
    );
  }

  void _confirmDelete(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
    local_playlist.Playlist playlist,
  ) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text(context.tr('删除歌单'), style: TextStyle(color: colors.textPrimary)),
        content: Text(
          context.tr('确定要删除"${playlist.name}"吗？此操作不可撤销。'),
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(context.tr('取消'), style: TextStyle(color: colors.textHint)),
          ),
          TextButton(
            onPressed: () {
              ref.read(playlistsProvider.notifier).deletePlaylist(playlist.id);
              Navigator.pop(ctx);
            },
            child: Text(context.tr('删除'), style: TextStyle(color: colors.error)),
          ),
        ],
      ),
    );
  }

  void _showImportDialog(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
  ) {
    final pluginMenus = [
      ...ref.read(v2PluginServiceProvider).playlistImportMenus,
      ...ref.read(v3PluginServiceProvider).playlistImportMenus,
    ];
    final maxHeight = MediaQuery.of(context).size.height * 0.8;
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: 480, maxHeight: maxHeight),
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.lg),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
              Text(
                context.tr('选择导入方式'),
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: colors.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.lg),
              _buildImportOption(
                colors,
                Icons.queue_music,
                context.tr('从当前播放列表'),
                context.tr('将当前播放列表保存为歌单'),
                onTap: () {
                  Navigator.pop(ctx);
                  _importFromCurrentPlaylist(context, colors, ref);
                },
              ),
              const SizedBox(height: AppSpacing.sm),
              _buildImportOption(
                colors,
                Icons.folder_open,
                context.tr('从本地歌单文件'),
                context.tr('导入 .cmpl/.cpl/.json 歌单文件'),
                onTap: () {
                  Navigator.pop(ctx);
                  _importFromLocalFile(context, colors, ref);
                },
              ),
              for (final menu in pluginMenus) ...[
                const SizedBox(height: AppSpacing.sm),
                _buildImportOption(
                  colors,
                  _pluginImportIcon(menu.icon),
                  menu.title,
                  menu.description ?? context.tr('由插件提供的导入方式'),
                  subtitle: menu.pluginName,
                  onTap: () {
                    Navigator.pop(ctx);
                    _openPluginImport(context, colors, ref, menu);
                  },
                ),
              ],
              const SizedBox(height: AppSpacing.lg),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: () => Navigator.pop(ctx),
                  child: Text(context.tr('取消'), style: TextStyle(color: colors.textHint)),
                ),
              ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  IconData _pluginImportIcon(Map<String, dynamic>? icon) {
    final name = icon?['name']?.toString();
    switch (name) {
      case 'file_download':
      case 'import':
        return Icons.file_download;
      case 'folder_open':
        return Icons.folder_open;
      case 'cloud':
        return Icons.cloud_download;
      default:
        return Icons.extension;
    }
  }

  Future<void> _openPluginImport(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
    V2PlaylistImportMenu menu,
  ) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final v3 = ref.read(v3PluginServiceProvider);
      if (v3.hosts.containsKey(menu.pluginId)) {
        await v3.invokePlaylistImportMenu(menu.pluginId, menu.id);
      } else {
        await ref
            .read(v2PluginServiceProvider)
            .invokePlaylistImportMenu(menu.pluginId, menu.id);
      }
    } catch (e) {
      if (!context.mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: Text(e.toString().replaceFirst('StateError: ', '')),
          backgroundColor: colors.error,
        ),
      );
    }
  }

  Widget _buildImportOption(
    ThemeColors colors,
    IconData icon,
    String title,
    String description, {
    String? subtitle,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: Container(
        padding: const EdgeInsets.all(AppSpacing.md),
        decoration: BoxDecoration(
          border: Border.all(color: colors.divider),
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        child: Row(
          children: [
            Container(
              width: 40,
              height: 40,
              decoration: BoxDecoration(
                color: colors.primary.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(AppRadius.sm),
              ),
              child: Icon(icon, size: 20, color: colors.primary),
            ),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Flexible(
                        child: Text(
                          title,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: colors.textPrimary,
                          ),
                        ),
                      ),
                      if (subtitle != null) ...[
                        const SizedBox(width: AppSpacing.xs),
                        Flexible(
                          fit: FlexFit.loose,
                          child: Container(
                            constraints: const BoxConstraints(maxWidth: 110),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 2,
                            ),
                            decoration: BoxDecoration(
                              color: colors.warning.withValues(alpha: 0.15),
                              borderRadius: BorderRadius.circular(AppRadius.xs),
                            ),
                            child: Text(
                              subtitle,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 10,
                                color: colors.warning,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    description,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 12, color: colors.textHint),
                  ),
                ],
              ),
            ),
            Icon(Icons.chevron_right, size: 20, color: colors.textHint),
          ],
        ),
      ),
    );
  }

  void _importFromCurrentPlaylist(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
  ) {
    final playbackState = ref.read(playbackControllerProvider);
    final queue = playbackState.queue;

    if (queue.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            context.tr('当前播放列表为空'),
            style: TextStyle(color: colors.textOnPrimary),
          ),
          backgroundColor: colors.warning,
        ),
      );
      return;
    }

    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.lg),
        ),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.lg),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                context.tr('从播放列表导入'),
                style: TextStyle(
                  fontSize: 18,
                  fontWeight: FontWeight.w600,
                  color: colors.textPrimary,
                ),
              ),
              const SizedBox(height: AppSpacing.sm),
              Text(
                context.tr('共 ${queue.length} 首歌曲'),
                style: TextStyle(fontSize: 13, color: colors.textHint),
              ),
              const SizedBox(height: AppSpacing.md),
              TextField(
                controller: controller,
                autofocus: true,
                decoration: InputDecoration(
                  hintText: context.tr('输入歌单名称'),
                  hintStyle: TextStyle(color: colors.textHint),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    borderSide: BorderSide(color: colors.divider),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    borderSide: BorderSide(color: colors.divider),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    borderSide: BorderSide(color: colors.primary),
                  ),
                ),
                style: TextStyle(color: colors.textPrimary),
              ),
              const SizedBox(height: AppSpacing.lg),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: [
                  TextButton(
                    onPressed: () => Navigator.pop(ctx),
                    child: Text(context.tr('取消'), style: TextStyle(color: colors.textHint)),
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  TextButton(
                    onPressed: () {
                      final name = controller.text.trim();
                      if (name.isEmpty) return;
                      Navigator.pop(ctx);

                      final localPlaylist = local_playlist.Playlist(
                        id: DateTime.now().millisecondsSinceEpoch.toString(),
                        name: name,
                        description: '从播放列表导入，共 ${queue.length} 首歌曲',
                        source: 'local',
                        createTime: DateTime.now(),
                        updateTime: DateTime.now(),
                        songs: queue,
                      );

                      ref
                          .read(playlistsProvider.notifier)
                          .updatePlaylist(localPlaylist);

                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            context.tr('成功从播放列表导入 ${queue.length} 首歌曲'),
                            style: TextStyle(color: colors.textOnPrimary),
                          ),
                          backgroundColor: colors.primary,
                        ),
                      );
                    },
                    child: Text(context.tr('导入'), style: TextStyle(color: colors.primary)),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _importFromLocalFile(
    BuildContext context,
    ThemeColors colors,
    WidgetRef ref,
  ) async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowCompression: false,
      );

      if (result == null || result.files.isEmpty) {
        return;
      }

      final file = result.files.first;

      if (file.path == null) {
        return;
      }

      final ext = file.path!.split('.').last.toLowerCase();

      List<Map<String, dynamic>> playlistData;

      if (ext == 'cmpl' || ext == 'cpl') {
        playlistData = await CeruMusicPlaylistImporter.importFromFileAsync(
          file.path!,
        );

        if (!CeruMusicPlaylistImporter.validateImportedPlaylist(playlistData)) {
          throw Exception('歌单数据格式不正确或缺少必要字段');
        }
      } else {
        final fileBytes = await File(file.path!).readAsBytes();
        final content = utf8.decode(fileBytes);
        playlistData = _parseJsonPlaylist(content);
      }

      final songs = _convertCeruMusicPlaylistToSongs(playlistData);

      if (songs.isEmpty) {
        throw Exception('歌单中没有有效的歌曲');
      }

      final playlistName = '导入歌单 ${DateTime.now().toString().substring(0, 10)}';

      await ref
          .read(playlistsProvider.notifier)
          .createPlaylistWithSongs(playlistName, songs);

      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('导入成功！共导入 ${songs.length} 首歌曲'),
              style: TextStyle(color: colors.textOnPrimary),
            ),
            backgroundColor: colors.primary,
          ),
        );
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              context.tr('导入失败：${e.toString()}'),
              style: TextStyle(color: colors.textOnPrimary),
            ),
            backgroundColor: colors.error,
          ),
        );
      }
    }
  }

  List<Map<String, dynamic>> _parseJsonPlaylist(String jsonText) {
    try {
      final data = jsonDecode(jsonText);
      if (data is List) {
        return data.cast<Map<String, dynamic>>();
      } else if (data is Map) {
        if (data.containsKey('songs')) {
          return (data['songs'] as List).cast<Map<String, dynamic>>();
        }
        return [data.cast<String, dynamic>()];
      }
      throw Exception('JSON 格式不正确');
    } catch (e) {
      throw Exception('解析 JSON 失败: $e');
    }
  }

  List<Map<String, dynamic>> _convertCeruMusicPlaylistToSongs(
    List<Map<String, dynamic>> ceruMusicPlaylist,
  ) {
    return ceruMusicPlaylist.map((item) {
      final source = item['source']?.toString() ?? '';
      final songmid = item['songmid']?.toString() ?? '';
      final hash = item['hash']?.toString() ?? '';

      final effectiveId = hash.isNotEmpty
          ? '${source}_$hash'
          : (source.isNotEmpty && songmid.isNotEmpty
                ? '${source}_$songmid'
                : songmid);

      return {
        'id': effectiveId,
        'title': item['name']?.toString() ?? '未知歌曲',
        'artist': item['singer']?.toString() ?? '未知歌手',
        'album': item['albumName']?.toString() ?? '未知专辑',
        'duration': _parseDuration(item['interval']?.toString() ?? '0:00'),
        'coverUrl': item['img']?.toString() ?? '',
        'source': source,
        'sourceUrl': '',
        'lrc': item['lrc']?.toString() ?? '',
        'hash': hash.isNotEmpty ? hash : null,
      };
    }).toList();
  }

  int _parseDuration(String interval) {
    if (interval.isEmpty) return 0;

    try {
      final parts = interval.split(':');
      if (parts.length == 2) {
        final minutes = int.tryParse(parts[0]) ?? 0;
        final seconds = int.tryParse(parts[1]) ?? 0;
        return minutes * 60 + seconds;
      }
      return 0;
    } catch (_) {
      return 0;
    }
  }


}

class _PlaylistAction extends StatelessWidget {
  final IconData icon;
  final String label;
  final Color color;
  final VoidCallback onTap;

  const _PlaylistAction({
    required this.icon,
    required this.label,
    required this.color,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    return     GestureDetector(
      onTap: onTap,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: color),
          const SizedBox(width: 2),
          Text(label, style: TextStyle(fontSize: 11, color: color)),
        ],
      ),
    );
  }
}

/// 插件通过 `contributes.playlistSections` 挂载在「我的歌单」的个人内容区块。
/// 数据来自 native surface 的 render action（NativeView），与 CeruMusic 的
/// `PluginNativeSurface` 行为一致：未登录时展示插件返回的登录按钮。
class PluginPlaylistSection extends ConsumerStatefulWidget {
  final V2PlaylistSectionEntry section;

  const PluginPlaylistSection({super.key, required this.section});

  @override
  ConsumerState<PluginPlaylistSection> createState() =>
      _PluginPlaylistSectionState();
}

class _PluginPlaylistSectionState extends ConsumerState<PluginPlaylistSection> {
  StreamSubscription<Map<String, dynamic>>? _sub;
  bool _collapsed = false;

  @override
  void initState() {
    super.initState();
    // 插件保存/删除 Cookie、更新 surface state 后刷新区块（扫码登录即时生效）。
    _sub = ref.read(v2PluginServiceProvider).uiEventStream.listen((event) {
      if (event['type'] != 'plugin.changed') return;
      if (event['pluginId'] != widget.section.pluginId) return;
      if (!mounted) return;
      ref.invalidate(v2PlaylistSectionViewProvider(widget.section.key));
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _runAction(Map<String, dynamic> action) async {
    final actionId = action['action']?.toString() ?? '';
    if (actionId.isEmpty) return;
    final input = action['input'] is Map
        ? Map<String, dynamic>.from(action['input'])
        : <String, dynamic>{};
    try {
      await ref.read(v2PluginServiceProvider).invokeSurfaceAction(
            widget.section.pluginId,
            actionId,
            input,
          );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${action['label'] ?? '操作'}失败: $e')),
        );
      }
    }
    if (mounted) {
      ref.invalidate(v2PlaylistSectionViewProvider(widget.section.key));
    }
  }

  Future<void> _openAccountPanel() async {
    try {
      await ref
          .read(v2PluginServiceProvider)
          .openSettingsSurface(widget.section.pluginId);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('打开插件账号面板失败: $e')),
        );
      }
    }
    if (mounted) {
      ref.invalidate(v2PlaylistSectionViewProvider(widget.section.key));
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    final viewAsync = ref.watch(v2PlaylistSectionViewProvider(widget.section.key));

    return Container(
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      // 水平方向不加 padding：卡片列表要直接使用外层 SliverPadding 的
      // 内容宽度，才能与原生歌单 Grid 的左右两端对齐。
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => setState(() => _collapsed = !_collapsed),
            child: Row(
              children: [
                Icon(Icons.cloud_queue, size: 14, color: colors.primary),
                const SizedBox(width: AppSpacing.xs),
                Expanded(
                  child: Text(
                    widget.section.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: colors.textPrimary,
                    ),
                  ),
                ),
                Text(
                  widget.section.pluginName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 10, color: colors.textHint),
                ),
                Icon(
                  _collapsed ? Icons.expand_more : Icons.expand_less,
                  size: 16,
                  color: colors.textHint,
                ),
              ],
            ),
          ),
          if (!_collapsed) ...[
            const SizedBox(height: 2),
            viewAsync.when(
              data: (view) => _buildView(context, colors, view),
              loading: () => const Padding(
                padding: EdgeInsets.symmetric(vertical: AppSpacing.xs),
                child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
              ),
              error: (error, _) => _buildError(context, colors, error),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildView(
    BuildContext context,
    ThemeColors colors,
    Map<String, dynamic> view,
  ) {
    // 与 _buildPlaylistGridSliver 使用同一套列宽计算，保证两端对齐。
    final cardWidth = ResponsiveLayout.gridItemWidth(context);
    final description = view['description']?.toString() ?? '';
    final actions = (view['actions'] as List?)
            ?.whereType<Map>()
            .map((e) => Map<String, dynamic>.from(e))
            .where((e) => (e['action']?.toString() ?? '').isNotEmpty)
            .toList() ??
        const <Map<String, dynamic>>[];
    final items = ((view['sections'] as List?) ?? const [])
        .whereType<Map>()
        .expand((section) {
      final list = section['items'];
      return list is List
          ? list.whereType<Map>().map((e) => Map<String, dynamic>.from(e))
          : <Map<String, dynamic>>[];
    })
        .where((item) {
      final ref = item['ref'];
      return ref is Map && ref['kind']?.toString() == 'playlist';
    })
        .toList();

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (description.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Text(
              description,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 11, color: colors.textSecondary),
            ),
          ),
        if (actions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xs),
            child: Wrap(
              spacing: AppSpacing.sm,
              children: actions.map((action) {
                final label = action['label']?.toString() ?? '操作';
                return InkWell(
                  onTap: () => _runAction(action),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.sm,
                      vertical: 3,
                    ),
                    decoration: BoxDecoration(
                      border: Border.all(color: colors.primary),
                      borderRadius: BorderRadius.circular(AppRadius.full),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(fontSize: 11, color: colors.primary),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
        if (items.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
            child: Text(
              '暂无内容',
              style: TextStyle(fontSize: 11, color: colors.textHint),
            ),
          )
        else
          // 用与原生歌单相同的列宽/间距排布，卡片左右两端对齐；
          // 同时去掉原先固定 96px 高度（恰好等于卡片内容高度，字体缩放
          // 或图片加载后就会 BOTTOM OVERFLOWED BY 2.0 PIXELS）。
          Wrap(
            spacing: ResponsiveLayout.gridSpacing(context),
            runSpacing: ResponsiveLayout.gridSpacing(context),
            children: items
                .map(
                  (item) => SizedBox(
                    width: cardWidth,
                    child: _buildItemCard(context, colors, item, cardWidth),
                  ),
                )
                .toList(),
          ),
      ],
    );
  }

  Widget _buildItemCard(
    BuildContext context,
    ThemeColors colors,
    Map<String, dynamic> item,
    double width,
  ) {
    final refMap = item['ref'] is Map
        ? Map<String, dynamic>.from(item['ref'] as Map)
        : <String, dynamic>{};
    final info = item['playlist'] is Map
        ? Map<String, dynamic>.from(item['playlist'] as Map)
        : <String, dynamic>{};
    final meta = item['metadata'] is Map
        ? Map<String, dynamic>.from(item['metadata'] as Map)
        : <String, dynamic>{};
    final providerId = refMap['providerId']?.toString() ?? '';
    final rawId = refMap['id']?.toString() ?? '';
    final routeId = rawId.isEmpty
        ? ''
        : (providerId.isEmpty ? rawId : '${providerId}_$rawId');
    final title = item['title']?.toString() ??
        item['name']?.toString() ??
        info['name']?.toString() ??
        '未命名歌单';
    final cover = info['artworkUrl']?.toString() ??
        info['coverImgUrl']?.toString() ??
        meta['artworkUrl']?.toString();
    final subtitle = item['subtitle']?.toString() ??
        info['author']?.toString() ??
        info['description']?.toString() ??
        '';
    final count = (info['trackCount'] as num?)?.toInt() ?? 0;

    return GestureDetector(
      onTap: routeId.isEmpty
          ? null
          : () => context.push(
                '/playlist/${Uri.encodeComponent(routeId)}',
                extra: <String, dynamic>{'pluginId': widget.section.pluginId},
              ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          ClipRRect(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            child: SizedBox(
              width: width,
              // 与原生卡片封面比例接近（utter cover 约占总高的 60%）。
              height: width * 0.75,
              child: MusicCoverImage(
                url: cover,
                width: width,
                height: width * 0.75,
                fit: BoxFit.cover,
                placeholder: Container(
                  color: colors.surfaceVariant,
                  child: Icon(Icons.music_note, size: width * 0.25, color: colors.textHint),
                ),
              ),
            ),
          ),
          const SizedBox(height: AppSpacing.xs),
          Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 13,
              height: 1.2,
              color: colors.textPrimary,
            ),
          ),
          Text(
            subtitle.isNotEmpty ? subtitle : (count > 0 ? '$count 首歌曲' : ''),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 11,
              height: 1.2,
              color: colors.textHint,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildError(BuildContext context, ThemeColors colors, Object error) {
    final message = error.toString().replaceFirst('Exception: ', '');
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            message.length > 80 ? message.substring(0, 80) : message,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 11, color: colors.textHint),
          ),
          const SizedBox(height: AppSpacing.xs),
          InkWell(
            onTap: _openAccountPanel,
            child: Text(
              '打开插件账号面板',
              style: TextStyle(fontSize: 12, color: colors.primary),
            ),
          ),
        ],
      ),
    );
  }
}
