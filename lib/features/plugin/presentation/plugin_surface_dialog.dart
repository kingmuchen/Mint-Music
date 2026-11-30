import 'dart:convert';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/theme/app_spacing.dart';
import '../../../core/theme/theme_provider.dart';
import '../application/plugin_providers.dart';

/// 插件 `kind: web` surface 的承载窗口。
///
/// 对齐 CeruMusic 的 `PluginWebSurface.vue`：iframe/srcdoc + `postMessage` 桥。
/// 这里用 `InAppWebView` 加载由插件 `exports.surfaces[entry]` 拼装的 HTML，
/// 页面只能通过一个JS handler回到宿主，且 action 必须在运行时注册过。
class PluginSurfaceDialog extends ConsumerStatefulWidget {
  final String pluginId;
  final String surfaceId;
  final String title;
  final String source;
  final Map<String, dynamic> presentation;
  final Map<String, dynamic> initialState;

  /// 插件运行时版本：2 为 v2 surface，3 为 v3 `defineSurface` 视图。
  final int runtime;

  const PluginSurfaceDialog({
    super.key,
    required this.pluginId,
    required this.surfaceId,
    required this.title,
    required this.source,
    required this.presentation,
    required this.initialState,
    this.runtime = 2,
  });

  @override
  ConsumerState<PluginSurfaceDialog> createState() =>
      _PluginSurfaceDialogState();
}

class _PluginSurfaceDialogState extends ConsumerState<PluginSurfaceDialog> {
  InAppWebViewController? _controller;
  StreamSubscription<Map<String, dynamic>>? _eventSub;
  Map<String, dynamic> _pendingState = const <String, dynamic>{};

  @override
  void initState() {
    super.initState();
    _pendingState = widget.initialState;
    _eventSub = ref
        .read(v2PluginServiceProvider)
        .uiEventStream
        .listen(_handleUiEvent);
  }

  @override
  void dispose() {
    _eventSub?.cancel();
    super.dispose();
  }

  void _handleUiEvent(Map<String, dynamic> event) {
    if (event['type'] != 'surface.state') return;
    if (event['pluginId'] != widget.pluginId) return;
    if (event['surfaceId'] != widget.surfaceId) return;
    final state = event['state'] is Map
        ? Map<String, dynamic>.from(event['state'])
        : <String, dynamic>{};
    _pendingState = state;
    _controller?.evaluateJavascript(
      source: 'window.__mintSurfaceState(${jsonEncode(state)});',
    );
  }

  String _jsLiteral(String text) =>
      jsonEncode(text).replaceAll('</', '<\\/');

  String _escapeJson(String encoded) => encoded.replaceAll('</', '<\\/');

  String _buildHtml() {
    final source = widget.source.replaceAll('</script>', '<\\/script>');
    return r'''<!doctype html>
<html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head>
<body><div id="surface-root"></div>
<script>
(function () {
  var pending = {};
  var listeners = [];
  var seq = 0;
  function hostCall(type, data) {
    return new Promise(function (resolve, reject) {
      var id = 'rpc-' + (++seq);
      pending[id] = { resolve: resolve, reject: reject };
      window.flutter_inappwebview.callHandler('MintPluginSurface', JSON.stringify({
        pluginId: __PLUGIN_ID__, surfaceId: __SURFACE_ID__, type: type,
        id: id, data: data || {}
      }));
    });
  }
  window.__mintSurfaceState = function (state) {
    for (var i = 0; i < listeners.length; i++) {
      try { listeners[i](state); } catch (e) {}
    }
  };
  window.__mintSurfaceRpcResult = function (id, value) {
    var entry = pending[id];
    if (!entry) return;
    delete pending[id];
    entry.resolve(value);
  };
  window.__mintSurfaceRpcError = function (id, message) {
    var entry = pending[id];
    if (!entry) return;
    delete pending[id];
    entry.reject(new Error(message || '插件调用失败'));
  };
  var ctx = {
    root: document.getElementById('surface-root'),
    invoke: function (action, input) {
      return hostCall('invoke', { action: String(action || ''), input: input || {} });
    },
    subscribe: function (handler) {
      if (typeof handler !== 'function') return function () {};
      listeners.push(handler);
      handler(window.__mintInitialState || {});
      return function () {
        var i = listeners.indexOf(handler);
        if (i >= 0) listeners.splice(i, 1);
      };
    },
    close: function () { return hostCall('close', {}); },
    utils: {}, icons: {}, assets: {}, host: {}
  };
  window.__mintInitialState = __INITIAL_STATE__;
  var surface = __SURFACE_SOURCE__;
  if (typeof surface !== 'function') throw new Error('插件面板入口无效');
  Promise.resolve(surface(ctx)).catch(function (error) {
    ctx.root.textContent = '插件面板加载失败：' + (error && error.message ? error.message : error);
  });
})();
</script></body></html>'''
        .replaceAll('__PLUGIN_ID__', _jsLiteral(widget.pluginId))
        .replaceAll('__SURFACE_ID__', _jsLiteral(widget.surfaceId))
        .replaceAll('__INITIAL_STATE__', _escapeJson(jsonEncode(_pendingState)))
        .replaceAll('__SURFACE_SOURCE__', source);
  }

  Future<void> _handleChannel(List<dynamic> args) async {
    if (args.isEmpty) return;
    final data = jsonDecode(args.first.toString()) as Map<String, dynamic>;
    final type = data['type']?.toString() ?? '';
    final id = jsonEncode(data['id']?.toString() ?? '');
    if (type == 'close') {
      if (mounted && Navigator.of(context).canPop()) Navigator.of(context).pop();
      return;
    }
    if (type != 'invoke') return;
    final action = data['data']?['action']?.toString() ?? '';
    final input = data['data']?['input'] is Map
        ? Map<String, dynamic>.from(data['data']['input'])
        : <String, dynamic>{};
    try {
      final result = widget.runtime == 3
          ? await ref.read(v3PluginServiceProvider).invokeAction(
                widget.pluginId,
                action,
                input,
              )
          : await ref
              .read(v2PluginServiceProvider)
              .invokeSurfaceAction(widget.pluginId, action, input);
      await _controller?.evaluateJavascript(
        source: 'window.__mintSurfaceRpcResult($id, ${jsonEncode(result)});',
      );
    } catch (e) {
      await _controller?.evaluateJavascript(
        source: 'window.__mintSurfaceRpcError($id, ${jsonEncode(e.toString())});',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final colors = ref.watch(themeColorsProvider);
    final screenWidth = MediaQuery.of(context).size.width;
    final screenHeight = MediaQuery.of(context).size.height;
    final requested = (widget.presentation['size'] as num?)?.toDouble() ?? 560;
    final maxWidth = screenWidth - 24;
    final width = requested.clamp(300.0, maxWidth > 300 ? maxWidth : 300.0);
    final height = (screenHeight * 0.78).clamp(360.0, 720.0);
    return Dialog(
      backgroundColor: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
      ),
      child: SizedBox(
        width: width,
        height: height,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.lg,
                AppSpacing.md,
                AppSpacing.sm,
                AppSpacing.md,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Text(
                      widget.title,
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                        color: colors.textPrimary,
                      ),
                    ),
                  ),
                  InkWell(
                    onTap: () => Navigator.of(context).pop(),
                    child: Icon(Icons.close, size: 20, color: colors.textHint),
                  ),
                ],
              ),
            ),
            Expanded(
              child: InAppWebView(
                initialSettings: InAppWebViewSettings(
                  javaScriptEnabled: true,
                  transparentBackground: true,
                  supportZoom: false,
                  mediaPlaybackRequiresUserGesture: false,
                ),
                initialData: InAppWebViewInitialData(
                  data: _buildHtml(),
                  mimeType: 'text/html',
                  encoding: 'utf8',
                  baseUrl: WebUri('https://mint-plugin.local/'),
                ),
                onWebViewCreated: (controller) {
                  _controller = controller;
                  controller.addJavaScriptHandler(
                    handlerName: 'MintPluginSurface',
                    callback: _handleChannel,
                  );
                },
                onLoadStop: (controller, url) {
                  _controller = controller;
                  controller.evaluateJavascript(
                    source:
                        'window.__mintSurfaceState(${jsonEncode(_pendingState)});',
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
