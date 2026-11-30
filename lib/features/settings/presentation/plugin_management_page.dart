import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:file_picker/file_picker.dart';
import 'dart:io';

import '../../../../core/l10n/l10n.dart';
import '../../../../core/theme/app_spacing.dart';
import '../../../../core/theme/theme_provider.dart';
import '../application/plugin_providers.dart';
import '../domain/models/plugin_info.dart';
import '../../plugin/domain/v2/v2_models.dart';
import '../../plugin/application/v2/v2_plugin_service.dart';
import '../../plugin/application/plugin_providers.dart' as app;
import '../../plugin/data/v3/v3_artifact_reader.dart';
import '../../plugin/data/v2/plugin_artifact_reader.dart';
import '../../plugin/presentation/plugin_surface_dialog.dart';
import '../../plugin/data/v2/v2_plugin_host.dart';
import '../data/plugin_repository.dart' show PluginUpdateResult;
import 'ceru_market_sheet.dart';
import 'update_dialog.dart';

/// 插件管理页（复刻 CeruMusic v2 的「插件管理 / 能力分配」双标签设计）。
class PluginManagementPage extends ConsumerStatefulWidget {
  /// true：作为「设置 → 插件管理」标签页的内容嵌入，不显示独立 Scaffold/返回键。
  final bool embedded;
  const PluginManagementPage({super.key, this.embedded = false});

  static String pluginErrorMessage(Object error) {
    final text = error.toString().replaceFirst('Exception: ', '');
    if (text.contains('Stack Overflow') || text.contains('stack overflow')) {
      return tr('插件加载失败：插件脚本过大导致 JS 引擎栈溢出，请更换精简版插件');
    }
    return text;
  }

  @override
  ConsumerState<PluginManagementPage> createState() =>
      _PluginManagementPageState();
}

class _PluginManagementPageState extends ConsumerState<PluginManagementPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs;
  final _search = TextEditingController();
  String _filter = 'all';
  StreamSubscription<Map<String, dynamic>>? _noticeSubscription;

  bool _refreshing = false;
  final Queue<_PluginUpdatePrompt> _updatePromptQueue = Queue();
  final Set<String> _queuedUpdatePluginIds = <String>{};
  bool _showingUpdatePrompt = false;

  @override
  void initState() {
    super.initState();
    _tabs = TabController(length: 2, vsync: this);

    final pluginService = ref.read(pluginServiceProvider);
    // 页面打开前到达的更新通知保存在缓冲区里，补进 CeruMusic 风格的队列。
    for (final notice in pluginService.getBufferedUpdateNotices()) {
      _enqueueUpdatePrompt(_PluginUpdatePrompt.fromNotice(notice));
    }
    pluginService.clearAllBufferedUpdateNotices();

    _noticeSubscription = pluginService.updateNoticeStream.listen((notice) {
      if (!mounted) return;
      _enqueueUpdatePrompt(_PluginUpdatePrompt.fromNotice(notice));
    });
  }

  @override
  void dispose() {
    _noticeSubscription?.cancel();
    _tabs.dispose();
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    ref.watch(pluginInitializedProvider);
    ref.watch(v2PluginInitializedProvider);
    final pluginsAsync = ref.watch(pluginsProvider);

    final tabBar = TabBar(
      controller: _tabs,
      indicatorSize: TabBarIndicatorSize.label,
      indicatorColor: colors.primary,
      labelColor: colors.primary,
      unselectedLabelColor: colors.textHint,
      labelStyle: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      labelPadding: const EdgeInsets.symmetric(horizontal: 10),
      tabs: [
        Tab(text: context.tr('插件管理')),
        Tab(text: context.tr('能力分配')),
      ],
    );
    final addButton = FilledButton.icon(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 12),
        minimumSize: const Size(0, 36),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      icon: const Icon(Icons.add, size: 16),
      label: Text(context.tr('添加插件'),
          style: const TextStyle(fontSize: 12)),
      onPressed: () async {
        // 安装兼容环境后 pluginsProvider 会异步重载，直接取 value 可能拿到
        // 旧列表（此时下拉里就没有「洛雪格式」）。打开弹窗时重新读取最新值。
        final latest = await ref.read(pluginsProvider.future).catchError(
          (_) => pluginsAsync.value ?? const <PluginInfo>[],
        );
        if (!context.mounted) return;
        await _showAddPluginDialog(
          colors,
          latest,
          ref.read(pluginServiceProvider).v2,
        );
      },
    );
    final refreshButton = IconButton(
      icon: _refreshing
          ? SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: colors.primary,
              ),
            )
          : Icon(Icons.refresh, color: colors.primary),
      tooltip: context.tr('刷新'),
      onPressed: _refreshing ? null : _handleRefresh,
    );
    final tabView = TabBarView(
      controller: _tabs,
      children: [
        pluginsAsync.when(
          data: (plugins) => _buildInstalledTab(colors, plugins),
          loading: () => const Center(child: CircularProgressIndicator()),
          error: (error, _) => Center(
            child: Text(
              context.tr('加载失败: ${PluginManagementPage.pluginErrorMessage(error)}'),
              style: TextStyle(color: colors.textHint),
            ),
          ),
        ),
        _buildRoutingTab(colors),
      ],
    );

    if (widget.embedded) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.md),
            child: Row(
              children: [
                Expanded(child: tabBar),
                const SizedBox(width: 6),
                addButton,
                refreshButton,
              ],
            ),
          ),
          Expanded(child: tabView),
        ],
      );
    }

    return Scaffold(
      backgroundColor: colors.background,
      appBar: AppBar(
        backgroundColor: colors.background,
        elevation: 0,
        leading: IconButton(
          icon: Icon(Icons.arrow_back, color: colors.textPrimary),
          onPressed: () => context.pop(),
        ),
        title: tabBar,
        actions: [addButton, refreshButton],
      ),
      body: tabView,
    );
  }

  // ---------------------------------------------------------------------------
  // 标签 1：插件管理
  // ---------------------------------------------------------------------------

  Widget _buildInstalledTab(ThemeColors colors, List<PluginInfo> plugins) {
    final v2 = ref.read(pluginServiceProvider).v2;
    final rows = _buildRows(plugins, v2);
    final running = rows.where((r) => r.enabled).length;

    final query = _search.text.trim().toLowerCase();
    final filtered = rows.where((row) {
      if (_filter == 'enabled' && !row.enabled) return false;
      if (_filter == 'disabled' && row.enabled) return false;
      if (query.isEmpty) return true;
      return row.name.toLowerCase().contains(query) ||
          row.author.toLowerCase().contains(query) ||
          row.sources.any((s) => s.name.toLowerCase().contains(query));
    }).toList();

    return Column(
      children: [
        // 状态摘要（标题已放到顶部标签栏，不再重复"插件管理"四字）
        Padding(
          padding: const EdgeInsets.fromLTRB(
              AppSpacing.lg, AppSpacing.md, AppSpacing.lg, AppSpacing.sm),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(
              context.tr('已安装 ${rows.length} 个插件 · $running 个运行中'),
              style: TextStyle(fontSize: 12, color: colors.textHint),
            ),
          ),
        ),
        // 过滤器移到搜索框上方
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
          child: Wrap(
            spacing: 6,
            children: [
              for (final entry in {
                    'all': context.tr('全部 ${rows.length}'),
                    'enabled': context.tr('运行中 $running'),
                    'disabled': context.tr('未使用 ${rows.length - running}'),
                  }.entries)
                ChoiceChip(
                  label: Text(entry.value,
                      style: TextStyle(
                          fontSize: 12,
                          color: _filter == entry.key
                              ? colors.textOnPrimary
                              : colors.textSecondary)),
                  selected: _filter == entry.key,
                  onSelected: (_) => setState(() => _filter = entry.key),
                  showCheckmark: false,
                  selectedColor: colors.primary,
                  backgroundColor: colors.surface,
                  side: BorderSide(color: colors.surfaceVariant),
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
            ],
          ),
        ),
        const SizedBox(height: 10),
        // 搜索框（单一填充式输入，去掉多余的嵌套外框）
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg),
          child: SizedBox(
            height: 40,
            child: TextField(
              controller: _search,
              onChanged: (_) => setState(() {}),
              style: TextStyle(fontSize: 13, color: colors.textPrimary),
              decoration: InputDecoration(
                hintText: context.tr('搜索插件名称、作者或平台'),
                hintStyle: TextStyle(fontSize: 13, color: colors.textHint),
                prefixIcon: Icon(Icons.search, size: 18, color: colors.textHint),
                filled: true,
                fillColor: colors.surfaceVariant,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
          ),
        ),
        const SizedBox(height: 8),
        Expanded(
          child: filtered.isEmpty
              ? _buildEmpty(colors, rows.isEmpty, query.isNotEmpty)
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(
                      AppSpacing.lg, 4, AppSpacing.lg, AppSpacing.lg),
                  itemCount: filtered.length,
                  itemBuilder: (context, index) =>
                      _buildCard(colors, filtered[index], v2),
                ),
        ),
      ],
    );
  }

  Widget _buildEmpty(ThemeColors colors, bool noPlugins, bool filtered) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            filtered ? Icons.search_off : Icons.extension,
            size: 48,
            color: colors.textHint,
          ),
          const SizedBox(height: AppSpacing.md),
          Text(
            filtered
                ? context.tr('没有匹配的插件')
                : context.tr('暂无已安装的插件'),
            style: TextStyle(fontSize: 15, color: colors.textPrimary),
          ),
          const SizedBox(height: AppSpacing.sm),
          Text(
            filtered
                ? context.tr('请调整搜索词或筛选条件')
                : context.tr('点击右上角「添加插件」来安装新插件'),
            style: TextStyle(fontSize: 12, color: colors.textHint),
          ),
          if (filtered)
            TextButton(
              onPressed: () {
                _search.clear();
                setState(() => _filter = 'all');
              },
              child: Text(context.tr('清除筛选')),
            ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 卡片
  // ---------------------------------------------------------------------------

  List<_PluginRow> _buildRows(List<PluginInfo> plugins, V2PluginService v2) {
    final rows = <_PluginRow>[];
    final v3 = ref.read(app.v3PluginServiceProvider);
    for (final plugin in plugins.where((p) => p.isCeruPlugin)) {
      final pluginId = plugin.manifestId ?? plugin.id;
      final errors = plugin.isV3 ? v3.activationErrors : v2.activationErrors;
      rows.add(
        _PluginRow(
          key: pluginId,
          pluginId: pluginId,
          plugin: plugin,
          name: plugin.name,
          version: plugin.version,
          author: plugin.author,
          description: plugin.description,
          sources: plugin.supportedSources,
          enabled: plugin.isEnabled && errors[pluginId] == null,
          error: errors[pluginId],
          runtime: plugin.isV3 ? 'v3' : 'v2',
        ),
      );
      if (plugin.isCompatEnvironment) {
        // Guest 列表按插件运行时取：v2 兼容环境与 v3 兼容环境各自管理。
        final guests = plugin.isV3
            ? v3.listGuests(pluginId)
            : v2.listGuests(pluginId);
        for (final guest in guests) {
          final adapter = plugin.guestAdapters
              .where((a) => a.id == guest.adapterId)
              .firstOrNull;
          rows.add(
            _PluginRow(
              key: '$pluginId:guest:${guest.id}',
              pluginId: pluginId,
              // 必须带上父插件：Guest 的「使用/关闭」「卸载」要按父插件的
              // 运行时（v2 / v3）路由到各自的 GuestStore。以前这里是 null，
              // v3 兼容环境的洛雪音源全部被当成 v2 处理，按钮点了没反应。
              plugin: plugin,
              guest: guest,
              adapter: adapter,
              name: guest.name,
              version: guest.version,
              author: guest.author ?? '',
              description: context.tr('提供歌曲播放地址，搜索、歌单和歌词由兼容环境提供。'),
              sources: guest.providers
                  .map((p) => PluginSource(name: p.name, qualities: p.qualities))
                  .toList(),
              enabled: plugin.isEnabled &&
                  guest.selected &&
                  guest.state == GuestState.ready,
              error: guest.error,
              parentName: plugin.name,
              runtime: plugin.isV3 ? 'v3' : 'v2',
            ),
          );
        }
      }
    }
    // 旧版 v1 插件单独成列；v2/v3 已在上方渲染，这里必须排除，
    // 否则同一个 v3 插件会被画出两张卡片。
    for (final plugin in plugins.where((p) => !p.isCeruPlugin)) {
      rows.add(
        _PluginRow(
          key: plugin.id,
          pluginId: plugin.id,
          plugin: plugin,
          name: plugin.name,
          version: plugin.version,
          author: plugin.author,
          description: plugin.description,
          sources: plugin.supportedSources,
          enabled: plugin.isEnabled,
          isLegacy: true,
        ),
      );
    }
    return rows;
  }

  Widget _buildCard(ThemeColors colors, _PluginRow row, V2PluginService v2) {
    final isV3 = row.runtime == 'v3';
    // Guest 行沿用适配器自己的徽标（如「洛雪插件」），不要因为父插件是 v3
    // 就退化成 v3 标签。
    final badgeLabel = row.isGuest
        ? (row.adapter?.badge?.label ?? row.adapter?.format ?? '子插件')
        : isV3
            ? 'v3'
            : row.isLegacy
                ? '澜音'
                : 'v2';
    final badgeBg = row.isGuest
        ? _parseColor(row.adapter?.badge?.backgroundColor,
            const Color(0xFF64748B))
        : isV3
            ? const Color(0xFF059669)
            : const Color(0xFF2563EB);
    final badgeFg = row.isGuest
        ? _parseColor(row.adapter?.badge?.textColor, Colors.white)
        : Colors.white;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: colors.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: row.enabled
              ? colors.primary.withValues(alpha: 0.35)
              : colors.surfaceVariant,
        ),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wide = constraints.maxWidth >= 640;
          final icon = _buildMark(colors, row);
          final info = _buildInfo(colors, row, badgeLabel, badgeBg, badgeFg);
          final actions = _buildActions(colors, row, v2);
          if (wide) {
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                icon,
                const SizedBox(width: 14),
                Expanded(child: info),
                const SizedBox(width: 12),
                SizedBox(width: 230, child: actions),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  icon,
                  const SizedBox(width: 12),
                  Expanded(child: info),
                ],
              ),
              const SizedBox(height: 10),
              actions,
            ],
          );
        },
      ),
    );
  }

  Widget _buildMark(ThemeColors colors, _PluginRow row) {
    final isAdapter = row.isGuest || (!row.isLegacy && row.plugin?.isCompatEnvironment == true);
    return Container(
      width: 44,
      height: 44,
      decoration: BoxDecoration(
        color: isAdapter
            ? colors.primary.withValues(alpha: 0.12)
            : colors.surfaceVariant,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: colors.surfaceVariant),
      ),
      child: Icon(
        isAdapter ? Icons.extension : Icons.album,
        size: 24,
        color: isAdapter ? colors.primary : colors.textSecondary,
      ),
    );
  }

  Widget _buildInfo(ThemeColors colors, _PluginRow row, String badgeLabel,
      Color badgeBg, Color badgeFg) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 200),
              child: Text(
                row.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: colors.textPrimary),
              ),
            ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: badgeBg,
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(
                badgeLabel,
                style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: badgeFg),
              ),
            ),
            Text('v${row.version}',
                style: TextStyle(fontSize: 11, color: colors.textHint)),
          ],
        ),
        if (row.description.isNotEmpty) ...[
          const SizedBox(height: 4),
          Text(
            row.description,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(fontSize: 12, color: colors.textSecondary, height: 1.5),
          ),
        ],
        const SizedBox(height: 8),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            _statusTag(colors, row),
            if (row.author.isNotEmpty)
              Text(row.author,
                  style: TextStyle(fontSize: 11, color: colors.textHint)),
            if (row.parentName != null)
              Text('${context.tr('依赖')} ${row.parentName}',
                  style: TextStyle(fontSize: 11, color: colors.textHint)),
            ...row.sources.map(
              (source) => Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                decoration: BoxDecoration(
                  color: colors.surfaceVariant,
                  borderRadius: BorderRadius.circular(4),
                ),
                child: Text(source.name,
                    style: TextStyle(fontSize: 10, color: colors.textSecondary)),
              ),
            ),
          ],
        ),
        if (row.error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              decoration: BoxDecoration(
                color: Colors.orange.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(6),
              ),
              child: Text(
                '${context.tr('加载异常')}: ${row.error}',
                style: const TextStyle(fontSize: 11, color: Colors.orange),
              ),
            ),
          ),
      ],
    );
  }

  Widget _statusTag(ThemeColors colors, _PluginRow row) {
    final label = row.error != null
        ? context.tr('加载异常')
        : row.enabled
            ? context.tr('运行中')
            : context.tr('未使用');
    final color = row.error != null
        ? Colors.red
        : row.enabled
            ? const Color(0xFF2BA471)
            : colors.textHint;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(label,
          style: TextStyle(fontSize: 10, fontWeight: FontWeight.w600, color: color)),
    );
  }

  Widget _buildActions(ThemeColors colors, _PluginRow row, V2PluginService v2) {
    // manifest 查询内部有缓存，但每张卡片每次构建只查一次：以前
    // hasWebSettingsSurface 与标题各查一次，激活失败的插件会因此重复读盘解析脚本。
    final showConfig = !row.isLegacy && !row.isGuest;
    final settingsPageTitle =
        showConfig && v2.hasWebSettingsSurface(row.pluginId)
            ? v2.manifestFor(row.pluginId)
                ?.contributes
                .settingsPages
                .firstOrNull
                ?.title
            : null;
    return Wrap(
      spacing: 6,
      runSpacing: 4,
      children: [
        SizedBox(
          height: 30,
          child: OutlinedButton(
            onPressed: () => _toggle(row, v2),
            style: OutlinedButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              side: BorderSide(color: row.enabled ? colors.surfaceVariant : colors.primary),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
            ),
            child: Text(
              row.enabled ? context.tr('关闭') : context.tr('使用'),
              style: TextStyle(
                  fontSize: 12,
                  color: row.enabled ? colors.textSecondary : colors.primary),
            ),
          ),
        ),
        _textAction(colors, context.tr('权限'), Icons.lock_outline,
            () => _showPermissions(colors, row, v2)),
        if (showConfig)
          _textAction(
            colors,
            settingsPageTitle ?? context.tr('配置'),
            Icons.settings_outlined,
            () => _showConfig(colors, row, v2),
          ),
        if (row.isV3 && !row.isGuest)
          _textAction(colors, context.tr('页面'), Icons.open_in_new,
              () => _openV3Surface(row)),
        PopupMenuButton<String>(
          padding: EdgeInsets.zero,
          icon: Icon(Icons.more_horiz, size: 20, color: colors.textHint),
          onSelected: (value) {
            if (value == 'uninstall') _confirmUninstall(colors, row, v2);
            if (value == 'logs') _showLogs(colors, row, v2);
          },
          itemBuilder: (_) => [
            PopupMenuItem(
              value: 'logs',
              child: Text(context.tr('查看日志'),
                  style: TextStyle(fontSize: 13, color: colors.textPrimary)),
            ),
            PopupMenuItem(
              value: 'uninstall',
              child: Text(context.tr('卸载插件'),
                  style: const TextStyle(fontSize: 13, color: Colors.red)),
            ),
          ],
        ),
      ],
    );
  }

  Widget _textAction(ThemeColors colors, String label, IconData icon, VoidCallback onTap) {
    return SizedBox(
      height: 30,
      child: TextButton.icon(
        onPressed: onTap,
        icon: Icon(icon, size: 15),
        label: Text(label, style: const TextStyle(fontSize: 12)),
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 6),
          foregroundColor: colors.textSecondary,
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // 操作
  // ---------------------------------------------------------------------------

  Future<void> _openV3Surface(_PluginRow row) async {
    try {
      final info = await ref
          .read(app.v3PluginServiceProvider)
          .loadWebSurface(row.pluginId);
      if (info == null) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('该插件没有可用的 Web 页面'))),
          );
        }
        return;
      }
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (_) => PluginSurfaceDialog(
          pluginId: row.pluginId,
          surfaceId: 'v3-web',
          title: info['title']?.toString() ?? row.name,
          source: info['source']?.toString() ?? '',
          presentation: info['presentation'] is Map
              ? Map<String, dynamic>.from(info['presentation'])
              : const <String, dynamic>{},
          initialState: info['state'] is Map
              ? Map<String, dynamic>.from(info['state'])
              : const <String, dynamic>{},
          runtime: 3,
        ),
      );
    } catch (error) {
      _error(context, error);
    }
  }

  Future<void> _toggle(_PluginRow row, V2PluginService v2) async {
    try {
      if (row.isGuest) {
        // 兼容环境未启用时 GuestStore 已被销毁，选中操作只能改持久化标志，
        // UI 永远不会变成「运行中」。提前给出可读原因，而不是静默失败。
        if (row.plugin?.isEnabled != true) {
          throw Exception(
            context.tr('请先启用「${row.parentName}」再使用该洛雪音源'),
          );
        }
        // 同一兼容环境内始终只有一个洛雪音源被选中；不同插件互不影响。
        if (row.isV3) {
          await ref
              .read(app.v3PluginServiceProvider)
              .selectGuest(row.pluginId, row.enabled ? null : row.guest!.id);
        } else {
          await v2.selectGuest(row.pluginId, row.enabled ? null : row.guest!.id);
        }
      } else if (row.isV3) {
        await ref
            .read(app.v3PluginServiceProvider)
            .setEnabled(row.pluginId, !row.enabled);
      } else {
        await ref
            .read(pluginServiceProvider)
            .togglePlugin(row.pluginId, !row.enabled);
      }
      _refresh();
    } catch (error) {
      _error(context, error);
    }
  }

  void _refresh() {
    ref.invalidate(pluginsProvider);
    ref.invalidate(pluginInitializedProvider);
    ref.invalidate(v2PluginInitializedProvider);
    if (mounted) setState(() {});
  }

  /// 刷新按钮：重新加载插件脚本（插件可在加载时发起 updateAlert），
  /// 再按 updateUrl 检查远程版本，结果统一交给 CeruMusic 风格的更新弹窗。
  Future<void> _handleRefresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    // 旧缓冲已由 initState 读取，避免下一次加载重复弹出同一条通知。
    ref.read(pluginServiceProvider).clearAllBufferedUpdateNotices();

    _refresh();
    try {
      await ref.read(pluginInitializedProvider.future);
      final plugins = await ref.read(pluginsProvider.future);
      await ref.read(pluginsProvider.notifier).checkForUpdates(plugins);

      final results = ref.read(pluginUpdateResultsProvider).where(
        (result) => result.available,
      );
      for (final result in results) {
        _enqueueUpdatePrompt(_PluginUpdatePrompt.fromResult(result));
      }

      if (mounted &&
          !_showingUpdatePrompt &&
          _updatePromptQueue.isEmpty &&
          results.isEmpty) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(context.tr('未发现插件更新'))),
        );
      }
    } catch (error) {
      if (mounted) _error(context, error);
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  void _enqueueUpdatePrompt(_PluginUpdatePrompt prompt) {
    if (!_queuedUpdatePluginIds.add(prompt.pluginId)) return;
    _updatePromptQueue.add(prompt);
    _showNextUpdatePrompt();
  }

  void _showNextUpdatePrompt() {
    if (_showingUpdatePrompt || _updatePromptQueue.isEmpty || !mounted) return;
    final prompt = _updatePromptQueue.removeFirst();
    _showingUpdatePrompt = true;
    final colors = ref.read(themeColorsProvider);

    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        title: Row(
          children: [
            Icon(Icons.system_update_alt, color: colors.primary, size: 22),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                prompt.title,
                style: TextStyle(
                  color: colors.textPrimary,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                prompt.content,
                style: TextStyle(color: colors.textSecondary, fontSize: 13),
              ),
              if (prompt.versionText.isNotEmpty) ...[
                const SizedBox(height: 10),
                Text(
                  prompt.versionText,
                  style: TextStyle(color: colors.textHint, fontSize: 12),
                ),
              ],
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(ctx.tr('稍后更新'),
                style: TextStyle(color: colors.textHint)),
          ),
          if (prompt.hasUrl)
            FilledButton(
              onPressed: () {
                Navigator.pop(ctx);
                if (context.mounted) {
                  openExternalUrl(context, prompt.url!);
                }
              },
              child: Text(ctx.tr('立即更新')),
            ),
        ],
      ),
    ).whenComplete(() {
      ref.read(pluginServiceProvider).clearBufferedUpdateNotice(prompt.pluginId);
      _queuedUpdatePluginIds.remove(prompt.pluginId);
      _showingUpdatePrompt = false;
      if (mounted) _showNextUpdatePrompt();
    });
  }

  void _error(BuildContext ctx, Object error) {
    showDialog(
      context: ctx,
      builder: (c) => AlertDialog(
        title: Text(c.tr('操作失败')),
        content: Text(PluginManagementPage.pluginErrorMessage(error)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(c.tr('关闭'))),
        ],
      ),
    );
  }

  /// 打开官方 Ceru 音源市场（单平台 v2 音源插件）。
  void _openCeruMarket(BuildContext context) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (_) => const CeruMarketSheet(),
    ).whenComplete(_refresh);
  }

  Future<void> _confirmUninstall(
      ThemeColors colors, _PluginRow row, V2PluginService v2) async {
    final targetIsGuest = row.isGuest;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text(targetIsGuest ? ctx.tr('移除子插件') : ctx.tr('确认卸载')),
        content: Text(
          targetIsGuest
              ? ctx.tr('确定移除"${row.name}"及其授权记录吗？')
              : ctx.tr('确定要卸载插件 "${row.name}" 吗？'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(ctx.tr('取消'))),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: Colors.red),
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(targetIsGuest ? ctx.tr('确认移除') : ctx.tr('确认卸载')),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      if (targetIsGuest) {
        if (row.isV3) {
          await ref
              .read(app.v3PluginServiceProvider)
              .removeGuest(row.pluginId, row.guest!.id);
        } else {
          await v2.removeGuest(row.pluginId, row.guest!.id);
        }
      } else if (row.isV3) {
        await ref.read(app.v3PluginServiceProvider).uninstall(row.pluginId);
      } else {
        await ref.read(pluginServiceProvider).uninstallPlugin(row.pluginId);
      }
      _refresh();
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(context.tr('已卸载'))));
      }
    } catch (error) {
      _error(context, error);
    }
  }

  void _showLogs(ThemeColors colors, _PluginRow row, V2PluginService v2) {
    final message = row.error ??
        (row.isGuest
            ? context.tr('子插件由兼容环境提供能力，日志请在兼容环境卡片中查看。')
            : context.tr('暂无异常日志'));
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: colors.surface,
        title: Text(ctx.tr('${row.name} - 插件日志')),
        content: SizedBox(
          width: double.maxFinite,
          child: Container(
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFF1E1E1E),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Text(message,
                style: const TextStyle(
                    fontFamily: 'monospace', fontSize: 12, color: Colors.white)),
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(ctx.tr('关闭'))),
        ],
      ),
    );
  }

  Future<void> _showPermissions(
      ThemeColors colors, _PluginRow row, V2PluginService v2) async {
    final items = row.isGuest
        ? [
            const _PermissionItem('network.request', 'network.request',
                '允许此子插件请求在线音乐服务并解析播放地址'),
            const _PermissionItem('network.private', 'network.private',
                '允许此子插件访问本机或局域网接口'),
          ]
        : (row.plugin?.permissions ?? const [])
            .map((p) => _PermissionItem(p.key, p.name, p.reason))
            .toList();

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDialog) {
        return AlertDialog(
          backgroundColor: colors.surface,
          title: Text(ctx.tr('${row.name} - 权限管理')),
          content: SizedBox(
            width: double.maxFinite,
            child: items.isEmpty
                ? Text(ctx.tr('该插件没有声明权限'),
                    style: TextStyle(color: colors.textHint))
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: items.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 10),
                    itemBuilder: (context, index) {
                      final item = items[index];
                      final granted = row.isGuest
                          ? true
                          : v2.permissionsFor(row.pluginId)
                              .where((p) => p.key == item.key)
                              .firstOrNull
                              ?.granted ??
                              false;
                      return Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          border: Border.all(color: colors.surfaceVariant),
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(item.name,
                                      style: TextStyle(
                                          fontSize: 13,
                                          fontWeight: FontWeight.w600,
                                          color: colors.textPrimary)),
                                  const SizedBox(height: 4),
                                  Text(item.reason,
                                      style: TextStyle(
                                          fontSize: 12,
                                          color: colors.textSecondary)),
                                ],
                              ),
                            ),
                            Switch(
                              value: granted,
                              onChanged: row.isGuest
                                  ? null
                                  : (value) async {
                                      await v2.setPermission(
                                          row.pluginId, item.key, value);
                                      setDialog(() {});
                                    },
                            ),
                          ],
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('完成'))),
          ],
        );
      }),
    );
  }

  /// v3 插件配置：`provides.accounts` 登录入口 + `manifest.config` 键值编辑。
  Future<void> _showV3Config(ThemeColors colors, _PluginRow row) async {
    final v3 = ref.read(app.v3PluginServiceProvider);
    final pluginId = row.pluginId;
    final accounts = v3.accountDecls(pluginId);
    final merged = <String, dynamic>{
      ...(v3.getConfigSchema(pluginId) ?? const <String, dynamic>{}),
      ...v3.getConfig(pluginId),
    };
    final configControllers = <String, TextEditingController>{
      for (final entry in merged.entries)
        entry.key: TextEditingController(text: entry.value?.toString() ?? ''),
    };
    final accountControllers = <String, TextEditingController>{};
    for (final decl in accounts) {
      final id = decl['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final saved = v3.accountValues(pluginId, id);
      accountControllers[id] = TextEditingController(
        text: saved['card']?.toString() ?? '',
      );
    }
    final newKey = TextEditingController();
    final newValue = TextEditingController();
    String? busyAccount;
    var saving = false;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDialog) {
        void toast(String message) {
          if (!ctx.mounted) return;
          ScaffoldMessenger.of(ctx)
              .showSnackBar(SnackBar(content: Text(message)));
        }

        return AlertDialog(
          backgroundColor: colors.surface,
          title: Text(ctx.tr('${row.name} - 配置')),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (accounts.isNotEmpty) ...[
                    Text(
                      ctx.tr('账号登录'),
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: colors.textPrimary),
                    ),
                    const SizedBox(height: 8),
                    ...accounts.map((decl) {
                      final id = decl['id']?.toString() ?? '';
                      final controller = accountControllers[id];
                      if (id.isEmpty || controller == null) {
                        return const SizedBox.shrink();
                      }
                      final loggedIn = v3.isAccountLoggedIn(pluginId, id);
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    decl['title']?.toString() ?? ctx.tr('密钥'),
                                    style: TextStyle(
                                        fontSize: 13,
                                        color: colors.textPrimary),
                                  ),
                                ),
                                if (loggedIn)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 6, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: colors.primary.withOpacity(0.12),
                                      borderRadius: BorderRadius.circular(4),
                                    ),
                                    child: Text(
                                      ctx.tr('已登录'),
                                      style: TextStyle(
                                          fontSize: 10, color: colors.primary),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 6),
                            TextField(
                              controller: controller,
                              obscureText: true,
                              style: TextStyle(
                                  fontSize: 13, color: colors.textPrimary),
                              decoration: InputDecoration(
                                labelText: ctx.tr('卡密 / 密钥'),
                                hintText: loggedIn
                                    ? ctx.tr('已保存，可输入新值覆盖')
                                    : null,
                                border: const OutlineInputBorder(),
                              ),
                            ),
                            const SizedBox(height: 6),
                            Row(
                              children: [
                                ElevatedButton(
                                  onPressed: busyAccount != null
                                      ? null
                                      : () async {
                                          final card = controller.text.trim();
                                          if (card.isEmpty) {
                                            toast(ctx.tr('请输入卡密'));
                                            return;
                                          }
                                          setDialog(() => busyAccount = id);
                                          try {
                                            await v3.loginAccount(
                                                pluginId, id, {'card': card});
                                            toast(ctx.tr('登录成功'));
                                            setDialog(() {});
                                          } catch (e) {
                                            toast('${ctx.tr('登录失败')}: $e');
                                          } finally {
                                            setDialog(
                                                () => busyAccount = null);
                                          }
                                        },
                                  child: Text(busyAccount == id
                                      ? ctx.tr('验证中...')
                                      : ctx.tr('登录')),
                                ),
                                if (loggedIn) ...[
                                  const SizedBox(width: 8),
                                  TextButton(
                                    onPressed: () async {
                                      await v3.logoutAccount(pluginId, id);
                                      controller.clear();
                                      setDialog(() {});
                                      toast(ctx.tr('已退出登录'));
                                    },
                                    child: Text(ctx.tr('退出登录')),
                                  ),
                                ],
                              ],
                            ),
                          ],
                        ),
                      );
                    }),
                    const Divider(height: 16),
                  ],
                  ...configControllers.entries.map((entry) => Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: TextField(
                          controller: entry.value,
                          style: TextStyle(
                              fontSize: 13, color: colors.textPrimary),
                          decoration: InputDecoration(
                            labelText: entry.key,
                            labelStyle: TextStyle(color: colors.textHint),
                            border: const OutlineInputBorder(),
                          ),
                        ),
                      )),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: newKey,
                          decoration: InputDecoration(
                              labelText: ctx.tr('新键名')),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: newValue,
                          decoration:
                              InputDecoration(labelText: ctx.tr('值')),
                        ),
                      ),
                    ],
                  ),
                  TextButton.icon(
                    onPressed: () {
                      final key = newKey.text.trim();
                      if (key.isEmpty) return;
                      setDialog(() {
                        configControllers[key] =
                            TextEditingController(text: newValue.text);
                        newKey.clear();
                        newValue.clear();
                      });
                    },
                    icon: const Icon(Icons.add, size: 16),
                    label: Text(ctx.tr('添加配置项')),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('取消'))),
            TextButton(
              onPressed: saving
                  ? null
                  : () async {
                      final config = <String, dynamic>{};
                      configControllers.forEach((k, c) => config[k] = c.text);
                      final key = newKey.text.trim();
                      if (key.isNotEmpty) config[key] = newValue.text;
                      setDialog(() => saving = true);
                      try {
                        await v3.setConfig(pluginId, config);
                        if (ctx.mounted) Navigator.pop(ctx);
                        _refresh();
                      } catch (e) {
                        toast('${ctx.tr('保存失败')}: $e');
                      } finally {
                        setDialog(() => saving = false);
                      }
                    },
              child: Text(ctx.tr('保存')),
            ),
          ],
        );
      }),
    );
  }

  Future<void> _showConfig(
      ThemeColors colors, _PluginRow row, V2PluginService v2) async {
    // v3 插件的登录入口来自 provides.accounts（如 Apple Music 卡密），
    // v2 的 config/schema 通路对它无效，单独走 v3 配置对话框。
    if (row.isV3) {
      await _showV3Config(colors, row);
      return;
    }
    // CeruMusic：settingsPages[].view 指向 surface；web 类型由插件自己的
    // WebView 面板承载（例如 B站扫码登录），schema 类型才用下面的原生表单。
    if (v2.hasWebSettingsSurface(row.pluginId)) {
      try {
        await v2.openSettingsSurface(row.pluginId);
      } catch (error) {
        if (context.mounted) _error(context, error);
      }
      return;
    }
    // 用 manifest.config 的静态默认值预填（CeruMusic 的 ctx.config.get() 也是
    // manifest 默认值 + 用户覆盖），这样用户能看到需要填写的键名，
    // 例如付费音源插件的 apiOrigin / serverUrl。
    final manifestConfig =
        v2.manifestFor(row.pluginId)?.config ?? const <String, dynamic>{};
    final current = <String, dynamic>{
      ...manifestConfig,
      ...v2.getConfig(row.pluginId),
    };
    // v2 schema drawer（CeruMusic 的「配置」按钮走的就是它）
    final schema = await v2.getConfigSchema(row.pluginId);
    final root = schema?['root'];
    final schemaChildren = root is Map && root['children'] is List
        ? List<dynamic>.from(root['children'])
        : <dynamic>[];
    final submitAction = root is Map ? root['submitAction']?.toString() : null;
    final schemaControllers = <String, TextEditingController>{};
    for (final child in schemaChildren) {
      if (child is! Map) continue;
      final bind = child['bind']?.toString();
      if (bind == null || bind.isEmpty) continue;
      schemaControllers[bind] = TextEditingController(
        text: current[bind]?.toString() ?? child['default']?.toString() ?? '',
      );
    }
    final controllers = <String, TextEditingController>{};
    current.forEach((key, value) {
      controllers[key] = TextEditingController(text: value?.toString() ?? '');
    });
    final newKey = TextEditingController();
    final newValue = TextEditingController();

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDialog) {
        return AlertDialog(
          backgroundColor: colors.surface,
          title: Text(ctx.tr('${row.name} - 配置')),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (schemaChildren.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Text(
                        root is Map && root['title'] != null
                            ? root['title'].toString()
                            : ctx.tr('插件设置'),
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: colors.textPrimary),
                      ),
                    ),
                  ...schemaChildren.whereType<Map>().map((field) {
                    final bind = field['bind']?.toString() ?? '';
                    final type = field['type']?.toString() ?? 'text-input';
                    if (type == 'text' || type == 'button') {
                      return Padding(
                        padding: const EdgeInsets.only(bottom: 8),
                        child: Text(
                          field['label']?.toString() ?? bind,
                          style:
                              TextStyle(fontSize: 12, color: colors.textHint),
                        ),
                      );
                    }
                    final controller = schemaControllers[bind] ??
                        TextEditingController();
                    final isPassword = type == 'password';
                    return Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: TextField(
                        controller: controller,
                        obscureText: isPassword,
                        style: TextStyle(fontSize: 13, color: colors.textPrimary),
                        decoration: InputDecoration(
                          labelText: field['label']?.toString() ?? bind,
                          hintText: field['placeholder']?.toString(),
                          helperText: field['description']?.toString(),
                          helperStyle: TextStyle(color: colors.textHint),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    );
                  }),
                  if (schemaChildren.isNotEmpty)
                    const Divider(height: 16),
                  ...controllers.entries.map(
                    (entry) => Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: TextField(
                        controller: entry.value,
                        style: TextStyle(fontSize: 13, color: colors.textPrimary),
                        decoration: InputDecoration(
                          labelText: entry.key,
                          labelStyle: TextStyle(color: colors.textHint),
                          border: const OutlineInputBorder(),
                        ),
                      ),
                    ),
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          controller: newKey,
                          style: TextStyle(fontSize: 13, color: colors.textPrimary),
                          decoration: InputDecoration(
                            labelText: ctx.tr('新键名'),
                            labelStyle: TextStyle(color: colors.textHint),
                          ),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: newValue,
                          style: TextStyle(fontSize: 13, color: colors.textPrimary),
                          decoration: InputDecoration(
                            labelText: ctx.tr('值'),
                            labelStyle: TextStyle(color: colors.textHint),
                          ),
                        ),
                      ),
                    ],
                  ),
                  TextButton.icon(
                    onPressed: () {
                      final key = newKey.text.trim();
                      if (key.isEmpty) return;
                      setDialog(() {
                        controllers[key] =
                            TextEditingController(text: newValue.text);
                        newKey.clear();
                        newValue.clear();
                      });
                    },
                    icon: const Icon(Icons.add, size: 16),
                    label: Text(ctx.tr('添加配置项')),
                  ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(ctx.tr('取消'))),
            TextButton(
              onPressed: () async {
                final config = <String, dynamic>{};
                controllers.forEach((key, c) => config[key] = c.text);
                final key = newKey.text.trim();
                if (key.isNotEmpty) config[key] = newValue.text;
                schemaControllers.forEach((k, c) => config[k] = c.text);

                // schema 表单：先调用插件声明的 submitAction 让插件自己校验并保存，
                // 再把同样的键写入宿主配置（ctx.config.get() 会合并它）。
                if (submitAction != null && submitAction.isNotEmpty) {
                  final message = await v2.submitConfigForm(
                    row.pluginId,
                    submitAction,
                    <String, dynamic>{
                      'source': 'settings-form',
                      ...config,
                      if (root is Map && root['submitInput'] is Map)
                        ...Map<String, dynamic>.from(root['submitInput']),
                    },
                  );
                  if (message != null && message.isNotEmpty &&
                      context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(content: Text(message)));
                  }
                }
                await v2.setConfig(row.pluginId, config);
                if (context.mounted) {
                  Navigator.pop(ctx);
                  _refresh();
                }
              },
              child: Text(ctx.tr('保存')),
            ),
          ],
        );
      }),
    );
  }

  // ---------------------------------------------------------------------------
  // 添加插件（复刻桌面端导入对话框）
  // ---------------------------------------------------------------------------

  /// 读取已安装插件声明的 Guest 适配器。
  ///
  /// 旧版本安装的兼容环境可能没有把 `guestAdapters` 写进 PluginInfo，
  /// 且插件激活失败时运行时 host 也不存在；此时静态读取磁盘上的制品清单，
  /// 保证「洛雪格式」仍然可选。
  Future<List<V2GuestAdapter>> _installedGuestAdapters(PluginInfo plugin) async {
    if (plugin.guestAdapters.isNotEmpty) return plugin.guestAdapters;
    final path = plugin.filePath;
    if (path == null) return const [];
    try {
      final file = File(path);
      if (!await file.exists()) return const [];
      final code = await file.readAsString();
      final v3 = V3ArtifactReader.tryRead(code);
      if (v3 != null) return v3.manifest.toGuestAdapters();
      final v2 = PluginArtifactReader.tryRead(code);
      if (v2 != null) return v2.manifest.contributes.guestAdapters;
    } catch (e) {
      print('[PluginManagement] 读取插件清单失败 $path: $e');
    }
    return const [];
  }

  Future<void> _showAddPluginDialog(
      ThemeColors colors, List<PluginInfo> plugins, V2PluginService v2) async {
    // 兼容环境提供的 Guest 格式（洛雪格式等）来自所有已启用的兼容环境插件。
    // 仅看已保存的 PluginInfo 不够：旧版本安装的插件可能没把 guestAdapters
    // 写进列表；运行时 host 的 manifest 才是权威来源。两个来源合并去重。
    final v3 = ref.read(app.v3PluginServiceProvider);
    final compatFormats = <_ImportFormat>[];
    final seenFormats = <String>{};

    void addFormat(String key, String label) {
      if (key.isEmpty || !seenFormats.add(key)) return;
      compatFormats.add(
        _ImportFormat(key, label.isNotEmpty ? label : key.split(':').last),
      );
    }

    for (final p in plugins) {
      // 不再要求 p.isCompatEnvironment：旧安装记录里 guestAdapters 为空，
      // 但制品文件里的清单仍然声明了兼容环境。
      if (!p.isEnabled || !p.isCeruPlugin) continue;
      for (final a in await _installedGuestAdapters(p)) {
        addFormat('${p.manifestId ?? p.id}:${a.id}',
            a.title.isNotEmpty ? a.title : a.format);
      }
    }
    for (final host in v2.hosts) {
      for (final a in host.manifest.contributes.guestAdapters) {
        addFormat('${host.pluginId}:${a.id}',
            a.title.isNotEmpty ? a.title : a.format);
      }
    }
    for (final entry in v3.hosts.entries) {
      for (final a in entry.value.manifest.toGuestAdapters()) {
        addFormat('${entry.key}:${a.id}',
            a.title.isNotEmpty ? a.title : a.format);
      }
    }
    final formats = <_ImportFormat>[
      const _ImportFormat('ceru', '澜音插件'),
      ...compatFormats,
    ];
    var selectedFormat = formats.first.value;
    var online = false;
    final urlController = TextEditingController();

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(builder: (ctx, setDialog) {
        return AlertDialog(
          backgroundColor: colors.surface,
          // 键盘弹出后弹窗高度被压缩：内容必须可滚动，否则 Column 溢出
          // （黄黑条纹）会把输入框画到 actions 上，遮住「官方音源市场」。
          scrollable: true,
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          title: Text(ctx.tr('添加插件')),
          content: SizedBox(
            width: double.maxFinite,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(ctx.tr('插件格式'),
                    style: TextStyle(fontSize: 12, color: colors.textHint)),
                const SizedBox(height: 6),
                DropdownButtonFormField<String>(
                  initialValue: selectedFormat,
                  decoration: const InputDecoration(border: OutlineInputBorder()),
                  items: [
                    ...formats.map(
                      (f) => DropdownMenuItem(
                        value: f.value,
                        child: Text(f.label,
                            style: TextStyle(
                                fontSize: 13, color: colors.textPrimary)),
                      ),
                    ),
                    // 没有已启用的兼容环境时，仍显式列出洛雪格式并说明前置条件，
                    // 避免用户以为该功能不存在。
                    if (compatFormats.isEmpty)
                      DropdownMenuItem<String>(
                        value: '__lx_unavailable',
                        enabled: false,
                        child: Text(
                          ctx.tr('洛雪格式（需兼容环境）'),
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                              fontSize: 12, color: colors.textHint),
                        ),
                      ),
                  ],
                  onChanged: (value) {
                    if (value == null || value == '__lx_unavailable') return;
                    setDialog(() => selectedFormat = value);
                  },
                ),
                const SizedBox(height: 6),
                Text(
                  ctx.tr('支持v2/v3 插件，自动识别运行环境。'),
                  style: TextStyle(fontSize: 11, color: colors.textHint),
                ),
                const SizedBox(height: 16),
                Wrap(
                  children: [
                    ChoiceChip(
                      label: Text(ctx.tr('本地导入')),
                      selected: !online,
                      onSelected: (_) => setDialog(() => online = false),
                      selectedColor: colors.primary,
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: Text(ctx.tr('在线导入')),
                      selected: online,
                      onSelected: (_) => setDialog(() => online = true),
                      selectedColor: colors.primary,
                    ),
                  ],
                ),
                if (online) ...[
                  const SizedBox(height: 12),
                  TextField(
                    controller: urlController,
                    style: TextStyle(fontSize: 13, color: colors.textPrimary),
                    decoration: InputDecoration(
                      hintText: ctx.tr('请输入插件下载地址（HTTP/HTTPS）'),
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ] else
                  Padding(
                    padding: const EdgeInsets.only(top: 12),
                    child: Text(ctx.tr('点击"确定"后选择要导入的插件文件'),
                        style: TextStyle(fontSize: 12, color: colors.textHint)),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () {
                Navigator.pop(ctx, false);
                _openCeruMarket(context);
              },
              child: Text(ctx.tr('官方音源市场')),
            ),
            TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: Text(ctx.tr('返回'))),
            FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(ctx.tr('确定'))),
          ],
        );
      }),
    );
    if (confirmed != true) return;

    try {
      final isGuest = selectedFormat != 'ceru';
      // Guest 导入要路由到兼容环境所属的运行时（v2 / v3 各自管理自己的
      // GuestStore），否则 v3 兼容环境导入的洛雪音源不会生效。
      final guestParts = isGuest ? selectedFormat.split(':') : const <String>[];
      final guestPlugin = guestParts.isEmpty
          ? null
          : plugins
              .where((p) => (p.manifestId ?? p.id) == guestParts.first)
              .firstOrNull;
      final guestIsV3 = guestPlugin?.isV3 ?? false;
      String? code;
      if (online) {
        final url = urlController.text.trim();
        if (!url.startsWith('http://') && !url.startsWith('https://')) {
          throw Exception(context.tr('请输入有效的 HTTP/HTTPS 地址'));
        }
        if (isGuest) {
          if (guestIsV3) {
            await ref
                .read(app.v3PluginServiceProvider)
                .importGuestFromUrl(guestParts[0], guestParts[1], url);
          } else {
            await v2.importGuestFromUrl(guestParts[0], guestParts[1], url);
          }
        } else {
          await ref.read(pluginsProvider.notifier).downloadAndAddPlugin(url, 'cr');
        }
      } else {
        final result = await FilePicker.platform.pickFiles(
          dialogTitle: context.tr('选择插件文件'),
          type: FileType.custom,
          allowedExtensions: const ['js'],
        );
        if (result == null || result.files.isEmpty) return;
        final path = result.files.single.path;
        if (path == null) return;
        code = await File(path).readAsString();
        if (isGuest) {
          if (guestIsV3) {
            await ref
                .read(app.v3PluginServiceProvider)
                .importGuestScript(guestParts[0], guestParts[1], code);
          } else {
            await v2.importGuestScript(guestParts[0], guestParts[1], code);
          }
        } else if (V3ArtifactReader.sniffManifestVersion(code) == 3 ||
            V3ArtifactReader.tryRead(code) != null) {
          // v3 与 v2 使用同一确认流程，嗅探失败时再由静态读取兜底。
          await ref.read(app.v3PluginServiceProvider).install(code: code);
        } else {
          // 文件选择器已经用过一次，这里直接安装选中的源码，避免触发
          // file_picker 的 already_active 错误。
          await v2.install(code: code);
        }
      }
      _refresh();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(context.tr('导入成功'))));
      }
    } catch (error) {
      _error(context, error);
    }
  }

  // ---------------------------------------------------------------------------
  // 标签 2：能力分配
  // ---------------------------------------------------------------------------

  Widget _buildRoutingTab(ThemeColors colors) {
    final v2 = ref.read(pluginServiceProvider).v2;
    final sources = <String>{};
    for (final host in v2.hosts) {
      // 官方 ceru.* 插件的 provider id 是 netease/kugou/... 这类长 id，
      // 归一到平台短 id，避免同一个平台在列表里出现两次。
      sources.addAll(host.supportedSources.map(V2PluginHost.canonicalSourceId));
    }
    if (sources.isEmpty) {
      return Center(
        child: Text(context.tr('启用插件后可查看其功能与界面服务。'),
            style: TextStyle(color: colors.textHint, fontSize: 13)),
      );
    }

    final sourceList = sources.toList()..sort();
    const capabilityLabels = <String, String>{
      'tracks.search': '歌曲搜索',
      'tracks.resolve': '播放解析',
      'tracks.lyrics': '歌词',
      'tracks.artworkHires': '高清封面',
      'playlists.search': '歌单搜索',
      'playlists.list': '歌单浏览',
      'playlists.get': '歌单详情',
      'charts.list': '排行榜',
      'charts.getTracks': '榜单歌曲',
    };

    return ListView.builder(
      padding: const EdgeInsets.all(AppSpacing.lg),
      itemCount: sourceList.length,
      itemBuilder: (context, index) {
        final source = sourceList[index];
        final implementations = v2.providerImplementations(source);
        final selectedOwner = v2.providerOwner(source);
        final ownerExists = implementations.any((h) => h.pluginId == selectedOwner);
        final capabilities = <String>{};
        for (final host in implementations) {
          for (final entry in host.providerMethods.entries) {
            if (V2PluginHost.canonicalSourceId(entry.key) == source) {
              capabilities.addAll(entry.value);
            }
          }
        }
        return Container(
          margin: const EdgeInsets.only(bottom: 10),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: colors.surface,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: colors.surfaceVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.extension, size: 18, color: colors.primary),
                  const SizedBox(width: 8),
                  Text(source,
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: colors.textPrimary)),
                  const SizedBox(width: 8),
                  Text(context.tr('${capabilities.length} 项功能'),
                      style: TextStyle(fontSize: 11, color: colors.textHint)),
                ],
              ),
              if (implementations.length > 1) ...[
                const SizedBox(height: 10),
                Text(context.tr('平台实现'),
                    style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: colors.textSecondary)),
                const SizedBox(height: 4),
                DropdownButtonFormField<String>(
                  initialValue: ownerExists ? selectedOwner! : '__auto__',
                  isExpanded: true,
                  decoration: const InputDecoration(
                    border: OutlineInputBorder(),
                    isDense: true,
                  ),
                  items: [
                    DropdownMenuItem<String>(
                      value: '__auto__',
                      child: Text(context.tr('自动（最近安装的插件）'),
                          style: TextStyle(fontSize: 12, color: colors.textPrimary)),
                    ),
                    ...implementations.map(
                      (h) => DropdownMenuItem<String>(
                        value: h.pluginId,
                        child: Text(h.manifest.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 12, color: colors.textPrimary)),
                      ),
                    ),
                  ],
                  onChanged: (value) async {
                    try {
                      await v2.selectProviderOwner(
                          source, value == '__auto__' ? null : value);
                      _refresh();
                    } catch (error) {
                      if (context.mounted) _error(context, error);
                    }
                  },
                ),
              ],
              const SizedBox(height: 10),
              ...capabilities.map(
                (cap) => Padding(
                  padding: const EdgeInsets.symmetric(vertical: 7),
                  child: Row(
                    children: [
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(capabilityLabels[cap] ?? cap,
                                style: TextStyle(
                                    fontSize: 13, color: colors.textPrimary)),
                            const SizedBox(height: 2),
                            Text(cap,
                                style: TextStyle(
                                    fontSize: 10, color: colors.textHint)),
                          ],
                        ),
                      ),
                      Text(
                        () {
                          final capOwner = v2.capabilityOwner(source, cap);
                          final effectiveOwner =
                              capOwner ?? selectedOwner ?? implementations.first.pluginId;
                          final host = implementations
                              .where((h) => h.pluginId == effectiveOwner)
                              .firstOrNull;
                          return host?.manifest.name ?? context.tr('自动');
                        }(),
                        style:
                            TextStyle(fontSize: 11, color: colors.textSecondary),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 统一的插件更新提示，既可由插件脚本的 `updateAlert` 生成，
/// 也可由设置页按 `updateUrl` 检查远程版本后生成。
class _PluginUpdatePrompt {
  const _PluginUpdatePrompt({
    required this.pluginId,
    required this.title,
    required this.content,
    this.currentVersion,
    this.newVersion,
    this.url,
  });

  factory _PluginUpdatePrompt.fromNotice(Map<String, dynamic> notice) {
    final data = notice['data'] is Map
        ? Map<String, dynamic>.from(notice['data'] as Map)
        : <String, dynamic>{};
    final pluginName = notice['pluginName']?.toString() ?? tr('插件');
    final content = data['content'] ??
        data['log'] ??
        data['message'] ??
        data['updateMsg'] ??
        tr('发现新版本');
    return _PluginUpdatePrompt(
      pluginId: notice['pluginId']?.toString() ??
          notice['pluginName']?.toString() ??
          pluginName,
      title: data['title']?.toString() ?? "$pluginName ${tr('有新版本可用')}",
      content: content.toString(),
      currentVersion: (notice['pluginVersion'] ?? data['currentVersion'])
          ?.toString(),
      newVersion: data['version']?.toString(),
      url: _validUpdateUrl(data['url'] ?? data['updateUrl']),
    );
  }

  factory _PluginUpdatePrompt.fromResult(PluginUpdateResult result) {
    return _PluginUpdatePrompt(
      pluginId: result.plugin.id,
      title: "${result.plugin.name} ${tr('有新版本可用')}",
      content: tr('发现新版本，可前往下载地址获取更新。'),
      currentVersion: result.plugin.version,
      newVersion: result.remoteVersion,
      url: _validUpdateUrl(result.updateUrl),
    );
  }

  final String pluginId;
  final String title;
  final String content;
  final String? currentVersion;
  final String? newVersion;
  final String? url;

  bool get hasUrl => url != null && url!.isNotEmpty;

  String get versionText {
    final current = currentVersion?.trim() ?? '';
    final next = newVersion?.trim() ?? '';
    if (current.isNotEmpty && next.isNotEmpty && current != next) {
      return 'v$current → v$next';
    }
    if (next.isNotEmpty) return 'v$next';
    return '';
  }

  static String? _validUpdateUrl(Object? value) {
    final text = value?.toString().trim() ?? '';
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text);
    if (uri == null ||
        (uri.scheme != 'http' && uri.scheme != 'https') ||
        uri.host.isEmpty) {
      return null;
    }
    return text;
  }
}

class _PluginRow {
  _PluginRow({
    required this.key,
    required this.pluginId,
    this.plugin,
    this.guest,
    this.adapter,
    required this.name,
    required this.version,
    required this.author,
    required this.description,
    required this.sources,
    required this.enabled,
    this.error,
    this.parentName,
    this.isLegacy = false,
    this.runtime = 'v2',
  });

  final String key;
  final String pluginId;
  final PluginInfo? plugin;
  final GuestInfo? guest;
  final V2GuestAdapter? adapter;
  final String name;
  final String version;
  final String author;
  final String description;
  final List<PluginSource> sources;
  final bool enabled;
  final String? error;
  final String? parentName;
  final bool isLegacy;

  /// 插件运行时版本（`v2` / `v3`），仅 Ceru 插件有意义。
  /// Guest（洛雪音源）行继承父兼容环境的运行时，用于把操作路由到正确的服务。
  final String runtime;
  bool get isGuest => guest != null;
  bool get isV3 => runtime == 'v3';
}

class _ImportFormat {
  const _ImportFormat(this.value, this.label);
  final String value;
  final String label;
}

class _PermissionItem {
  const _PermissionItem(this.key, this.name, this.reason);
  final String key;
  final String name;
  final String reason;
}

Color _parseColor(String? hex, Color fallback) {
  if (hex == null) return fallback;
  var value = hex.replaceAll('#', '');
  if (value.length == 6) value = 'FF$value';
  final parsed = int.tryParse(value, radix: 16);
  return parsed == null ? fallback : Color(parsed);
}
