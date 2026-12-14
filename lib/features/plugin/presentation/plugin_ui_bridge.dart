import 'dart:async';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../../library/application/playlist_providers.dart';
import '../application/plugin_providers.dart';
import '../application/v2/v2_plugin_service.dart';
import '../application/v2/v2_song_adapter.dart';
import '../domain/v2/v2_models.dart';
import 'plugin_surface_dialog.dart';

class PluginProgressEntry {
  final String title;
  String message;

  PluginProgressEntry(this.title) : message = '';
}

class PluginProgressState {
  final Map<String, PluginProgressEntry> entries;

  const PluginProgressState(this.entries);
}

class PluginProgressNotifier extends StateNotifier<PluginProgressState> {
  PluginProgressNotifier() : super(const PluginProgressState({}));

  String create(String title, bool cancellable) {
    final id = 'progress-${DateTime.now().microsecondsSinceEpoch}-${state.entries.length}';
    state = PluginProgressState({
      ...state.entries,
      id: PluginProgressEntry(title),
    });
    return id;
  }

  void update(String id, String message) {
    final entry = state.entries[id];
    if (entry == null) return;
    entry.message = message;
    state = PluginProgressState(Map<String, PluginProgressEntry>.from(state.entries));
  }

  void close(String id) {
    if (!state.entries.containsKey(id)) return;
    final next = Map<String, PluginProgressEntry>.from(state.entries)..remove(id);
    state = PluginProgressState(next);
  }
}

final pluginProgressProvider =
    StateNotifierProvider<PluginProgressNotifier, PluginProgressState>(
  (ref) => PluginProgressNotifier(),
);

class _ImporterInput {
  final V2PlaylistImporter importer;
  final String value;

  const _ImporterInput(this.importer, this.value);
}

/// v2 插件 UI 能力桥：在 AppShell 中挂载一次，负责处理
/// `files.pick` / `ui.openView` / `ui.progress.*` / `library.playlists.import`
/// 等需要 Flutter 界面参与宿主调用。
class PluginUiBridge extends ConsumerStatefulWidget {
  const PluginUiBridge({super.key});

  @override
  ConsumerState<PluginUiBridge> createState() => _PluginUiBridgeState();
}

class _PluginUiBridgeState extends ConsumerState<PluginUiBridge> {
  StreamSubscription<Map<String, dynamic>>? _noticeSub;
  StreamSubscription<V2UiRequest>? _requestSub;
  final Map<String, BuildContext> _surfaceContexts = {};
  final Map<String, BuildContext> _progressContexts = {};

  @override
  void initState() {
    super.initState();
    final service = ref.read(v2PluginServiceProvider);
    service.permissionRequester = _requestPermission;
    service.libraryImportHandler = _importTracks;
    _noticeSub = service.noticeStream.listen(_showNotice);
    _requestSub = service.uiRequestStream.listen(_handleUiRequest);
    ref.read(v3PluginServiceProvider).playlistImportRequestHandler =
        _openV3HostImporter;
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncTheme());
  }

  @override
  void dispose() {
    _noticeSub?.cancel();
    _requestSub?.cancel();
    final service = ref.read(v2PluginServiceProvider);
    service.permissionRequester = null;
    service.libraryImportHandler = null;
    ref.read(v3PluginServiceProvider).playlistImportRequestHandler = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    ref.listen(themeModeProvider, (_, _) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _syncTheme());
    });
    return const SizedBox.shrink();
  }

  void _syncTheme() {
    if (!mounted) return;
    final isDark = Theme.of(context).brightness == Brightness.dark;
    ref.read(v2PluginServiceProvider).setTheme(isDark ? 'dark' : 'light');
  }

  void _showNotice(Map<String, dynamic> notice) {
    if (!mounted) return;
    final message = notice['message']?.toString() ?? '';
    if (message.isEmpty) return;
    final colors = ref.read(themeColorsProvider);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(message),
        backgroundColor: colors.textPrimary,
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 3),
      ),
    );
  }

  Future<bool> _requestPermission(
    String pluginId,
    String key,
    String reason,
  ) async {
    if (!mounted) return false;
    final service = ref.read(v2PluginServiceProvider);
    final pluginName = service.manifestFor(pluginId)?.name ?? pluginId;
    final colors = ref.read(themeColorsProvider);
    final granted = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text('插件权限请求', style: TextStyle(color: colors.textPrimary)),
        content: Text(
          '$pluginName 请求「$key」权限：\n$reason',
          style: TextStyle(color: colors.textSecondary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text('拒绝', style: TextStyle(color: colors.textHint)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text('允许', style: TextStyle(color: colors.primary)),
          ),
        ],
      ),
    );
    return granted ?? false;
  }

  Future<void> _handleUiRequest(V2UiRequest request) async {
    final service = ref.read(v2PluginServiceProvider);
    switch (request.method) {
      case 'files.pick':
        await _pickFiles(service, request);
        break;
      case 'ui.openView':
        await _openSurface(service, request);
        break;
      case 'ui.closeView':
        _closeSurface(service, request);
        break;
      case 'ui.progress.create':
        _createProgress(service, request);
        break;
      case 'ui.progress.update':
        ref.read(pluginProgressProvider.notifier).update(
              request.data['id']?.toString() ?? '',
              request.data['message']?.toString() ?? '',
            );
        service.respondUiRequest(request.id, {'ok': true});
        break;
      case 'ui.progress.close':
        _closeProgress(service, request);
        break;
      case 'ui.dialogs.confirm':
        final confirmed = await _showConfirm(request.data);
        service.respondUiRequest(request.id, confirmed);
        break;
      case 'ui.dialogs.pickPlaylist':
        final target = await _pickPlaylist(
          request.data['suggestedName']?.toString(),
        );
        service.respondUiRequest(request.id, target);
        break;
      case 'ui.playlistImport.open':
        // 该调用通常发生在插件 action 内部；先回执，避免宿主再次进入 JS 引擎
        // 时与尚未返回的 action 互相等待。
        service.respondUiRequest(request.id, {'ok': true});
        unawaited(_openHostImporter(service, request));
        break;
      default:
        service.respondUiRequest(request.id, {
          'error': {
            'code': 'UI_UNSUPPORTED',
            'message': '宿主界面不支持: ${request.method}'
          }
        });
    }
  }

  Future<bool> _showConfirm(Map<String, dynamic> data) async {
    if (!mounted) return false;
    final colors = ref.read(themeColorsProvider);
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            backgroundColor: colors.surface,
            title: Text(data['title']?.toString() ?? '请确认',
                style: TextStyle(color: colors.textPrimary)),
            content: Text(data['message']?.toString() ?? '',
                style: TextStyle(color: colors.textSecondary)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(data['cancelText']?.toString() ?? '取消',
                    style: TextStyle(color: colors.textHint)),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(data['confirmText']?.toString() ?? '确定',
                    style: TextStyle(color: colors.primary)),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _pickFiles(
    V2PluginService service,
    V2UiRequest request,
  ) async {
    try {
      final extensions = (request.data['extensions'] as List?)
          ?.map((e) => e.toString().replaceFirst(RegExp(r'^\.'), ''))
          .toList();
      // 不使用扩展名过滤：部分桌面平台会把 .lxmc 等自定义扩展名挡在
      // 文件对话框之外。改为展示全部文件，选完后再按插件声明的扩展名校验。
      final result = await FilePicker.platform.pickFiles(
        type: FileType.any,
        allowMultiple: request.data['multiple'] == true,
        dialogTitle: request.data['title']?.toString(),
        allowCompression: false,
      );
      final accepted = extensions == null || extensions.isEmpty
          ? null
          : {...extensions, 'json', 'lxmc'};
      final files = (result?.files ?? const <PlatformFile>[])
          .where(
            (file) =>
                accepted == null ||
                accepted.contains(
                  file.extension?.toLowerCase() ??
                      file.name.split('.').last.toLowerCase(),
                ),
          )
          .toList();
      if (accepted != null && files.isEmpty) {
        service.respondUiRequest(request.id, {
          'error': {
            'code': 'INVALID_EXTENSION',
            'message': '请选择 ${accepted.join(' / ')} 格式的文件'
          }
        });
        return;
      }
      final handles = <Map<String, dynamic>>[];
      for (final file in files) {
        if (file.path == null) continue;
        handles.add({
          'kind': 'file',
          'id': service.registerPickedFile(file.path!, name: file.name),
          'name': file.name,
          'size': file.size,
        });
      }
      service.respondUiRequest(request.id, handles);
    } catch (e) {
      service.respondUiRequest(request.id, {
        'error': {'code': 'PICK_FAILED', 'message': e.toString()}
      });
    }
  }

  Future<void> _openSurface(
    V2PluginService service,
    V2UiRequest request,
  ) async {
    final surfaceId = request.data['surfaceId']?.toString() ?? '';
    final key = '${request.pluginId}:$surfaceId';
    if (_surfaceContexts.containsKey(key)) {
      service.respondUiRequest(request.id, {'ok': true});
      return;
    }
    // 先回执再加载面板：loadSurface 会再次进入插件 JS 引擎，
    // 不能让仍在等待 hostCall 结果的 plugin action 卡住。
    service.respondUiRequest(request.id, {'ok': true});
    final info = await service.loadSurface(request.pluginId, surfaceId);
    if (!mounted) return;
    if (info == null) {
      _showNotice({
        'message': '插件面板不可用，请确认插件已启用且提供了该界面',
        'level': 'error',
      });
      return;
    }
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) {
        _surfaceContexts[key] = ctx;
        return PluginSurfaceDialog(
          pluginId: request.pluginId,
          surfaceId: surfaceId,
          title: info['title']?.toString() ?? '插件',
          source: info['source']?.toString() ?? '',
          presentation: info['presentation'] is Map
              ? Map<String, dynamic>.from(info['presentation'])
              : const <String, dynamic>{},
          initialState: info['state'] is Map
              ? Map<String, dynamic>.from(info['state'])
              : const <String, dynamic>{},
        );
      },
    ).whenComplete(() {
      _surfaceContexts.remove(key);
      final closeAction = info['closeAction']?.toString() ?? '';
      if (closeAction.isNotEmpty) {
        unawaited(
          service.invokeSurfaceAction(
            request.pluginId,
            closeAction,
            const <String, dynamic>{},
          ),
        );
      }
    });
  }

  void _closeSurface(V2PluginService service, V2UiRequest request) {
    final surfaceId = request.data['surfaceId']?.toString() ?? '';
    final key = '${request.pluginId}:$surfaceId';
    final ctx = _surfaceContexts[key];
    if (ctx != null && ctx.mounted) Navigator.of(ctx).pop();
    service.respondUiRequest(request.id, {'ok': true});
  }

  void _createProgress(V2PluginService service, V2UiRequest request) {
    final title = request.data['title']?.toString() ?? '正在处理';
    final id = ref
        .read(pluginProgressProvider.notifier)
        .create(title, request.data['cancellable'] == true);
    service.respondUiRequest(request.id, {'id': id});
    if (!mounted) return;
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        _progressContexts[id] = ctx;
        return _PluginProgressDialog(id: id);
      },
    ).whenComplete(() {
      _progressContexts.remove(id);
      ref.read(pluginProgressProvider.notifier).close(id);
    });
  }

  void _closeProgress(V2PluginService service, V2UiRequest request) {
    final id = request.data['id']?.toString() ?? '';
    final ctx = _progressContexts[id];
    if (ctx != null && ctx.mounted) Navigator.of(ctx).pop();
    service.respondUiRequest(request.id, {'ok': true});
  }

  Widget _buildImporterChip(
    ThemeColors colors,
    V2PlaylistImporter importer,
    String selectedId,
    VoidCallback onTap,
  ) {
    final isSelected = importer.id == selectedId;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: isSelected ? colors.primary : colors.surfaceVariant,
          borderRadius: BorderRadius.circular(AppRadius.full),
          border: Border.all(
            color: isSelected ? colors.primary : colors.divider,
          ),
        ),
        child: Text(
          importer.title,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w500,
            color: isSelected ? colors.textOnPrimary : colors.textSecondary,
          ),
        ),
      ),
    );
  }

  /// 与「从网络歌单」一致的卡片布局：平台 Chip + 链接输入 + 底部操作按钮。
  Future<_ImporterInput?> _showPluginImporterDialog({
    required List<V2PlaylistImporter> importers,
    required String title,
    required String initialValue,
  }) async {
    if (!mounted) return null;
    final colors = ref.read(themeColorsProvider);
    var selectedId = importers.first.id;
    final controller = TextEditingController(text: initialValue);
    return showDialog<_ImporterInput>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final selected = importers
                  .where((importer) => importer.id == selectedId)
                  .firstOrNull ??
              importers.first;
          return Dialog(
            backgroundColor: colors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
            ),
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.lg),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    Text(
                      '选择导入平台',
                      style: TextStyle(
                        fontSize: 13,
                        color: colors.textSecondary,
                      ),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    Wrap(
                      spacing: AppSpacing.sm,
                      runSpacing: AppSpacing.sm,
                      children: [
                        for (final importer in importers)
                          _buildImporterChip(
                            colors,
                            importer,
                            selectedId,
                            () => setState(() => selectedId = importer.id),
                          ),
                      ],
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    Text(
                      selected.description ??
                          '请输入${selected.title}歌单链接或歌单ID，系统将自动识别格式并导入歌单中的所有歌曲到本地歌单。',
                      style: TextStyle(fontSize: 12, color: colors.textHint),
                    ),
                    const SizedBox(height: AppSpacing.sm),
                    TextField(
                      controller: controller,
                      autofocus: true,
                      decoration: InputDecoration(
                        hintText: selected.placeholder ?? '请输入歌单链接或ID',
                        hintStyle: TextStyle(
                          color: colors.textHint,
                          fontSize: 12,
                        ),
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
                      style:
                          TextStyle(color: colors.textPrimary, fontSize: 13),
                    ),
                    const SizedBox(height: AppSpacing.lg),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      children: [
                        GestureDetector(
                          onTap: () => Navigator.pop(ctx),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 8,
                            ),
                            child: Text(
                              '取消',
                              style: TextStyle(
                                color: colors.textSecondary,
                                fontSize: 14,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(width: AppSpacing.sm),
                        TextButton(
                          onPressed: () {
                            final value = controller.text.trim();
                            if (value.isEmpty) {
                              _showNotice({
                                'message': '请输入有效的歌单链接',
                                'level': 'error',
                              });
                              return;
                            }
                            Navigator.pop(
                              ctx,
                              _ImporterInput(selected, value),
                            );
                          },
                          child: Text(
                            '开始导入',
                            style: TextStyle(color: colors.primary),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _openHostImporter(
    V2PluginService service,
    V2UiRequest request,
  ) async {
    if (!mounted) return;
    await _runHostImporter(
      data: request.data,
      importers: service.playlistImportersFor(request.pluginId),
      invoke: (importerId, input) => service.invokePlaylistImporter(
        request.pluginId,
        importerId,
        input,
      ),
    );
  }

  /// v3 插件 `ctx.ui.playlistImport.open()` 的入口（由 V3PluginService 回调）。
  Future<void> _openV3HostImporter(
    String pluginId,
    Map<String, dynamic> data,
  ) async {
    if (!mounted) return;
    final service = ref.read(v3PluginServiceProvider);
    await _runHostImporter(
      data: data,
      importers: service.playlistImportersFor(pluginId),
      invoke: (importerId, input) => service.invokePlaylistImporter(
        pluginId,
        importerId,
        input,
      ),
    );
  }

  Future<void> _runHostImporter({
    required Map<String, dynamic> data,
    required List<V2PlaylistImporter> importers,
    required Future<Map<String, dynamic>> Function(
      String importerId,
      Map<String, dynamic> input,
    ) invoke,
  }) async {
    if (!mounted) return;
    if (importers.isEmpty) {
      _showNotice({
        'message': '插件未声明可用的歌单导入来源',
        'level': 'error',
      });
      return;
    }
    final requestedId = data['importerId']?.toString();
    final matched = importers
        .where((importer) => importer.id == requestedId)
        .firstOrNull;
    final input = await _showPluginImporterDialog(
      importers: matched != null ? [matched] : importers,
      title: data['title']?.toString() ?? '导入平台歌单',
      initialValue: data['initialValue']?.toString() ??
          matched?.initialValue ??
          '',
    );
    if (input == null) return;
    final importerId = input.importer.id;
    final value = input.value;
    try {
      final items = <dynamic>[];
      String? cursor;
      String? pageName;
      for (var page = 0; page < 100; page++) {
        final result = await invoke(importerId, <String, dynamic>{
          'value': value,
          'limit': 300,
          'cursor': ?cursor,
        });
        final pageItems = result['items'] as List? ?? const <dynamic>[];
        items.addAll(pageItems);
        pageName ??= result['name']?.toString();
        final next = result['nextCursor']?.toString();
        if (next == null || next.isEmpty || next == cursor) break;
        cursor = next;
      }
      final songs = V2SongAdapter.parseSearchPage(
        jsonEncode({'items': items}),
        'local',
      );
      if (songs.isEmpty) throw const FormatException('该导入器没有返回可导入的歌曲');
      final target = await _pickPlaylist(pageName ?? '插件导入歌单');
      if (target == null) return;
      final repo = ref.read(playlistRepositoryProvider);
      var added = 0;
      for (final song in songs) {
        if (await repo.addSongToPlaylist(target['id'].toString(), song)) added++;
      }
      ref.invalidate(playlistsProvider);
      _showNotice({
        'message': '已导入 $added 首歌曲，跳过 ${songs.length - added} 首',
        'level': 'info',
      });
    } catch (e) {
      _showNotice({
        'message': '歌单导入失败：$e',
        'level': 'error',
      });
    }
  }

  Future<Map<String, dynamic>?> _pickPlaylist(String? suggestedName) async {
    if (!mounted) return null;
    final playlists = ref.read(playlistsProvider).valueOrNull ?? const [];
    final colors = ref.read(themeColorsProvider);
    final choice = await showDialog<String>(
      context: context,
      builder: (ctx) => SimpleDialog(
        backgroundColor: colors.surface,
        title: Text('选择目标歌单', style: TextStyle(color: colors.textPrimary)),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(ctx, '__new__'),
            child: Text('新建歌单', style: TextStyle(color: colors.textPrimary)),
          ),
          ...playlists.map(
            (p) => SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, p.id),
              child: Text('${p.name}（${p.songs.length} 首）',
                  style: TextStyle(color: colors.textPrimary)),
            ),
          ),
        ],
      ),
    );
    if (choice == null) return null;
    if (choice != '__new__') {
      final playlist = playlists.where((p) => p.id == choice).firstOrNull;
      if (playlist == null) return null;
      return {
        'id': playlist.id,
        'name': playlist.name,
        'location': 'local',
        'writable': true,
      };
    }
    final name = await _showNewPlaylistDialog(suggestedName);
    if (name == null || name.trim().isEmpty) return null;
    final created = await ref
        .read(playlistRepositoryProvider)
        .createPlaylist(name.trim());
    ref.invalidate(playlistsProvider);
    return {
      'id': created.id,
      'name': created.name,
      'location': 'local',
      'writable': true,
    };
  }

  Future<String?> _showNewPlaylistDialog(String? suggestedName) async {
    final controller = TextEditingController(text: suggestedName ?? '导入歌单');
    final colors = ref.read(themeColorsProvider);
    return showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text('新建歌单', style: TextStyle(color: colors.textPrimary)),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(labelText: '歌单名'),
          style: TextStyle(color: colors.textPrimary),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text('取消', style: TextStyle(color: colors.textHint)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: Text('确定', style: TextStyle(color: colors.primary)),
          ),
        ],
      ),
    );
  }

  Future<Map<String, dynamic>?> _importTracks(
    String pluginId,
    Map<String, dynamic> data,
  ) async {
    final rawItems = data['items'];
    if (rawItems is! List || rawItems.isEmpty) {
      return {'cancelled': false, 'added': 0, 'skipped': 0};
    }
    final items = rawItems
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
    final fallbackSource = data['source']?.toString() ?? 'wy';
    final songs = V2SongAdapter.parseSearchPage(
      jsonEncode({'items': items}),
      fallbackSource,
    );
    if (songs.isEmpty) {
      throw const FormatException('插件返回的歌曲数据无法识别');
    }
    Map<String, dynamic>? target;
    if (data['target'] is Map) {
      target = Map<String, dynamic>.from(data['target']);
    } else {
      target = await _pickPlaylist(data['suggestedName']?.toString());
    }
    if (target == null) {
      return {'cancelled': true, 'added': 0, 'skipped': 0};
    }
    final playlistId = target['id']?.toString();
    if (playlistId == null || playlistId.isEmpty) {
      throw const FormatException('目标歌单无效');
    }
    final repo = ref.read(playlistRepositoryProvider);
    var added = 0;
    for (final song in songs) {
      if (await repo.addSongToPlaylist(playlistId, song)) added++;
    }
    ref.invalidate(playlistsProvider);
    return {
      'cancelled': false,
      'target': target,
      'added': added,
      'skipped': songs.length - added,
    };
  }
}

class _PluginProgressDialog extends ConsumerWidget {
  final String id;

  const _PluginProgressDialog({required this.id});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final entry = ref.watch(pluginProgressProvider).entries[id];
    final colors = ref.watch(themeColorsProvider);
    return AlertDialog(
      backgroundColor: colors.surface,
      title: Text(entry?.title ?? '正在处理',
          style: TextStyle(color: colors.textPrimary)),
      content: SizedBox(
        width: 280,
        child: Row(
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            const SizedBox(width: AppSpacing.md),
            Expanded(
              child: Text(entry?.message ?? '',
                  style: TextStyle(color: colors.textSecondary, fontSize: 13)),
            ),
          ],
        ),
      ),
    );
  }
}
