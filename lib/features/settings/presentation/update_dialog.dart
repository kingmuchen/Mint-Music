import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/constants/app_constants.dart';
import '../../../core/l10n/l10n.dart';
import '../../../core/theme/theme_provider.dart';
import '../data/update_service.dart';
import '../domain/models/update_info.dart';

/// 打开系统浏览器访问指定链接。
Future<void> openExternalUrl(BuildContext context, String url) async {
  final uri = Uri.parse(url);
  final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(context.tr('无法打开链接: $url')),
        backgroundColor: Colors.red,
      ),
    );
  }
}

enum _UpdatePhase { idle, downloading, downloaded, permissionRequired }

/// 弹出「发现新版本」升级提示框。
///
/// 支持应用内下载安装、进度展示，以及浏览器下载兜底。
Future<void> showUpdateDialog(BuildContext context, UpdateInfo info) async {
  await showDialog<void>(
    context: context,
    builder: (_) => _UpdateDialog(info: info, parentContext: context),
  );
}

class _UpdateDialog extends ConsumerStatefulWidget {
  const _UpdateDialog({required this.info, required this.parentContext});

  final UpdateInfo info;
  final BuildContext parentContext;

  @override
  ConsumerState<_UpdateDialog> createState() => _UpdateDialogState();
}

class _UpdateDialogState extends ConsumerState<_UpdateDialog>
    with WidgetsBindingObserver {
  _UpdatePhase _phase = _UpdatePhase.idle;
  int _received = 0;
  int _total = 0;
  String? _error;
  String? _downloadedPath;
  CancelToken? _cancelToken;
  DateTime _lastProgressPaint = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _cancelToken?.cancel();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // 从「安装未知应用」设置页返回后自动继续安装。
    if (state == AppLifecycleState.resumed &&
        _phase == _UpdatePhase.permissionRequired) {
      _installDownloaded();
    }
  }

  Future<void> _startInAppUpdate() async {
    if (widget.info.apkUrl == null || widget.info.apkUrl!.isEmpty) {
      _openInBrowser();
      return;
    }

    _cancelToken?.cancel();
    final token = CancelToken();
    _cancelToken = token;
    if (!mounted) return;
    setState(() {
      _phase = _UpdatePhase.downloading;
      _received = 0;
      _total = 0;
      _error = null;
    });

    try {
      final path = await UpdateService.downloadApk(
        widget.info,
        cancelToken: token,
        onProgress: (received, total) {
          final now = DateTime.now();
          if (received != total &&
              now.difference(_lastProgressPaint).inMilliseconds < 100) {
            return;
          }
          _lastProgressPaint = now;
          if (!mounted) return;
          setState(() {
            _received = received;
            _total = total;
          });
        },
      );
      if (!mounted) return;
      setState(() {
        _phase = _UpdatePhase.downloaded;
        _downloadedPath = path;
      });
      await _installDownloaded();
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) {
        if (mounted) setState(() => _phase = _UpdatePhase.idle);
        return;
      }
      if (mounted) {
        setState(() {
          _phase = _UpdatePhase.idle;
          _error = e.message ?? context.tr('下载失败，请稍后重试。');
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _phase = _UpdatePhase.idle;
          _error = e.toString();
        });
      }
    }
  }

  Future<void> _installDownloaded() async {
    final path = _downloadedPath;
    if (path == null) return;

    final allowed = await UpdateInstaller.canInstallUnknownApps();
    if (!mounted) return;
    if (!allowed) {
      setState(() => _phase = _UpdatePhase.permissionRequired);
      return;
    }

    final started = await UpdateInstaller.installApk(path);
    if (!mounted) return;
    if (started) {
      Navigator.of(context).maybePop();
    } else {
      setState(() {
        _phase = _UpdatePhase.downloaded;
        _error = context.tr('无法拉起系统安装器，请改用浏览器下载。');
      });
    }
  }

  Future<void> _requestInstallPermission() async {
    final opened = await UpdateInstaller.openInstallPermissionSettings();
    if (!opened && mounted) {
      setState(() {
        _error = context.tr('无法打开安装权限设置，请手动允许安装未知应用。');
      });
    }
  }

  void _cancelDownload() {
    _cancelToken?.cancel();
    if (mounted) setState(() => _phase = _UpdatePhase.idle);
  }

  void _openInBrowser() {
    _cancelToken?.cancel();
    final parent = widget.parentContext;
    if (!parent.mounted) return;
    Navigator.of(parent).pop();
    openExternalUrl(parent, widget.info.apkUrl ?? widget.info.htmlUrl);
  }

  void _later() {
    _cancelToken?.cancel();
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    final downloading = _phase == _UpdatePhase.downloading;

    return AlertDialog(
      backgroundColor: colors.surface,
      title: Row(
        children: [
          Icon(Icons.system_update_alt, color: colors.primary, size: 26),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              context.tr('发现新版本 v${widget.info.cleanVersion}'),
              style: TextStyle(
                color: colors.textPrimary,
                fontSize: 17,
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
              context.tr('当前版本：v${AppConstants.appVersion}'),
              style: TextStyle(color: colors.textHint, fontSize: 12),
            ),
            const SizedBox(height: 10),
            Text(
              (widget.info.notes?.isNotEmpty ?? false)
                  ? widget.info.notes!
                  : context.tr('请前往下载页面获取最新版本。'),
              style: TextStyle(
                color: colors.textSecondary,
                fontSize: 13,
                height: 1.5,
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(
                _error!,
                style: TextStyle(color: colors.error, fontSize: 12),
              ),
            ],
            if (downloading) ...[
              const SizedBox(height: 16),
              _buildProgress(colors),
            ],
            if (_phase == _UpdatePhase.downloaded) ...[
              const SizedBox(height: 12),
              Text(
                context.tr('下载完成，正在打开系统安装器…'),
                style: TextStyle(color: colors.textHint, fontSize: 12),
              ),
            ],
            if (_phase == _UpdatePhase.permissionRequired) ...[
              const SizedBox(height: 12),
              Text(
                context.tr('请允许本应用安装未知应用，然后返回这里继续安装。'),
                style: TextStyle(color: colors.textHint, fontSize: 12),
              ),
            ],
          ],
        ),
      ),
      actions: _buildActions(colors),
    );
  }

  Widget _buildProgress(ThemeColors colors) {
    final value = _total > 0
        ? (_received / _total).clamp(0.0, 1.0).toDouble()
        : null;
    final detail = _total > 0
        ? context.tr(
            '已下载 ${_formatBytes(_received)} / ${_formatBytes(_total)}'
            '（${((value ?? 0) * 100).toStringAsFixed(0)}%）',
          )
        : context.tr('已下载 ${_formatBytes(_received)}');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        LinearProgressIndicator(
          value: value,
          backgroundColor: colors.surface.withValues(alpha: 0.6),
          color: colors.primary,
          minHeight: 6,
        ),
        const SizedBox(height: 8),
        Text(detail, style: TextStyle(color: colors.textHint, fontSize: 12)),
      ],
    );
  }

  List<Widget> _buildActions(ThemeColors colors) {
    final later = TextButton(
      onPressed: _later,
      child: Text(context.tr('稍后'), style: TextStyle(color: colors.textHint)),
    );
    final browser = TextButton(
      onPressed: _openInBrowser,
      child: Text(
        context.tr('浏览器下载'),
        style: TextStyle(color: colors.textHint),
      ),
    );

    switch (_phase) {
      case _UpdatePhase.downloading:
        return [
          TextButton(
            onPressed: _cancelDownload,
            child: Text(
              context.tr('取消'),
              style: TextStyle(color: colors.textHint),
            ),
          ),
          browser,
        ];
      case _UpdatePhase.downloaded:
        return [
          later,
          browser,
          TextButton(
            onPressed: _installDownloaded,
            child: Text(
              context.tr('重试安装'),
              style: TextStyle(color: colors.primary),
            ),
          ),
        ];
      case _UpdatePhase.permissionRequired:
        return [
          later,
          browser,
          TextButton(
            onPressed: _requestInstallPermission,
            child: Text(
              context.tr('去授权'),
              style: TextStyle(
                color: colors.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ];
      case _UpdatePhase.idle:
        return [
          later,
          browser,
          TextButton(
            onPressed: _startInAppUpdate,
            child: Text(
              context.tr('应用内更新'),
              style: TextStyle(
                color: colors.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ];
    }
  }
}

String _formatBytes(int bytes) {
  if (bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  var value = bytes.toDouble();
  var index = 0;
  while (value >= 1024 && index < units.length - 1) {
    value /= 1024;
    index++;
  }
  return '${value.toStringAsFixed(index == 0 ? 0 : 1)} ${units[index]}';
}
