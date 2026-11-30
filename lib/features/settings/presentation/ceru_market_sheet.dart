import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/theme_provider.dart';
import '../application/plugin_providers.dart';
import '../data/ceru_market.dart';
import '../../plugin/data/v3/v3_artifact_reader.dart';

/// 官方 Ceru 音源市场面板。
///
/// 官方仓库维护着按平台拆分的 v2 音源插件（网易云 / 酷狗 / 酷我 / QQ /
/// 咪咕 / 汽水 等），与「一个插件聚合所有平台」的兼容环境相比，单平台插件
/// 的接口更新更勤、失效更少。这里提供一键安装入口。
class CeruMarketSheet extends ConsumerStatefulWidget {
  const CeruMarketSheet({super.key});

  @override
  ConsumerState<CeruMarketSheet> createState() => _CeruMarketSheetState();
}

class _CeruMarketSheetState extends ConsumerState<CeruMarketSheet> {
  final _market = CeruMarketService();
  late Future<List<CeruMarketEntry>> _future;
  final Set<String> _installing = {};
  String? _error;

  @override
  void initState() {
    super.initState();
    _future = _market.fetchCatalog();
  }

  void _reload() {
    setState(() {
      _future = _market.fetchCatalog();
      _error = null;
    });
  }

  Future<void> _install(CeruMarketEntry entry) async {
    setState(() => _installing.add(entry.id));
    try {
      final code = await _market.downloadPlugin(entry);
      if (!mounted) return;
      // 记住具体文件的下载地址，刷新时才能按版本检查更新。
      final updateUrl = CeruMarketService.repositoryUrls(
        'ceru-plugins/${entry.file}',
      ).first;
      // 市场制品按清单版本自动分流，不再假定一定是 v2。
      final isV3 = V3ArtifactReader.sniffManifestVersion(code) == 3 ||
          V3ArtifactReader.tryRead(code) != null;
      if (isV3) {
        await ref.read(v3PluginServiceProvider).install(
              code: code,
              sourceUrl: updateUrl,
            );
      } else {
        await ref.read(v2PluginServiceProvider).install(
              code: code,
              sourceUrl: updateUrl,
            );
      }
      if (!mounted) return;
      setState(() => _installing.remove(entry.id));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('已安装 ${entry.name}')),
      );
      Navigator.of(context).maybePop();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _installing.remove(entry.id);
        _error = e.toString();
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('安装失败：$e')),
      );
    }
  }
  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      maxChildSize: 0.95,
      builder: (context, scrollController) => Container(
        decoration: BoxDecoration(
          color: colors.surface,
          borderRadius: const BorderRadius.vertical(top: Radius.circular(16)),
        ),
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 8, 4),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      '官方音源市场',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: _reload,
                    icon: Icon(Icons.refresh, color: colors.textSecondary),
                    tooltip: '重新加载',
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: Text(
                '来自 CeruMusic 官方插件仓库（hebijunge/musicfree-plugins）。'
                '官方单平台音源比聚合兼容环境更新更勤、失效更少。',
                style: TextStyle(fontSize: 12, color: colors.textHint),
              ),
            ),
            const SizedBox(height: 8),
            if (_error != null)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Text(
                  _error!,
                  style: TextStyle(fontSize: 12, color: colors.error),
                ),
              ),
            Expanded(
              child: FutureBuilder<List<CeruMarketEntry>>(
                future: _future,
                builder: (context, snapshot) {
                  if (snapshot.connectionState == ConnectionState.waiting) {
                    return const Center(child: CircularProgressIndicator());
                  }
                  if (snapshot.hasError) {
                    return Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '目录加载失败',
                            style: TextStyle(
                              fontSize: 13,
                              color: colors.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 8),
                          TextButton(
                            onPressed: _reload,
                            child: const Text('重试'),
                          ),
                        ],
                      ),
                    );
                  }
                  final entries = snapshot.data ?? const <CeruMarketEntry>[];
                  if (entries.isEmpty) {
                    return Center(
                      child: Text(
                        '官方目录为空',
                        style:
                            TextStyle(fontSize: 13, color: colors.textSecondary),
                      ),
                    );
                  }
                  return ListView.separated(
                    controller: scrollController,
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
                    itemCount: entries.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (context, index) {
                      final entry = entries[index];
                      final busy = _installing.contains(entry.id);
                      return Container(
                        padding: const EdgeInsets.all(12),
                        decoration: BoxDecoration(
                          color: colors.surfaceVariant,
                          borderRadius: BorderRadius.circular(10),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    '${entry.name}  ${entry.version}',
                                    style: TextStyle(
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      color: colors.textPrimary,
                                    ),
                                  ),
                                ),
                                FilledButton.tonal(
                                  onPressed: busy ? null : () => _install(entry),
                                  child: busy
                                      ? const SizedBox(
                                          width: 14,
                                          height: 14,
                                          child: CircularProgressIndicator(
                                            strokeWidth: 2,
                                          ),
                                        )
                                      : const Text('安装'),
                                ),
                              ],
                            ),
                            if (entry.description.isNotEmpty) ...[
                              const SizedBox(height: 6),
                              Text(
                                entry.description,
                                style:
                                    TextStyle(fontSize: 12, color: colors.textHint),
                              ),
                            ],
                            if (entry.author.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                '作者：${entry.author}',
                                style:
                                    TextStyle(fontSize: 11, color: colors.textHint),
                              ),
                            ],
                          ],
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
}