import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'app/app.dart';
import 'core/performance/quality_budget.dart';
import 'core/services/audio_service_init.dart';
import 'features/settings/application/plugin_providers.dart';
import 'features/settings/application/settings_providers.dart';
import 'shared/services/amll_toggle_service.dart';
import 'features/player/presentation/widgets/amll_lyric_player.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Image cache budgets are applied by App.build() from QualitySettings so
  // they can be re-applied when the frame budget monitor degrades the tier.
  HttpOverrides.global = _NeteaseImageHttpOverrides();

  print('>>> main: 开始初始化音频服务...');

  try {
    await initAudioService().timeout(const Duration(seconds: 10));
    print('>>> main: 音频服务初始化成功');
  } catch (e, stack) {
    print('>>> main: 音频服务初始化失败: $e');
    print('>>> main: 堆栈: $stack');
  }

  print('>>> main: 设置初始化...');

  final container = ProviderContainer();
  try {
    await container
        .read(settingsInitProvider.future)
        .timeout(const Duration(seconds: 5));
    print('>>> main: 设置初始化成功');
  } catch (e, stack) {
    print('>>> main: 设置初始化失败: $e');
    print('>>> main: 堆栈: $stack');
  }

  // 初始化 AMLL 开关
  await AmllToggleService().loadFromPrefs();
  print('>>> main: AMLL toggle loaded: ${AmllToggleService().enabled}');

  // Route preload is an idle-time optimization controlled by settings. It
  // only prepares the cached AMLL document; no WebView or audio resource is
  // created until the lyric route is actually shown.
  if (container.read(routePreloadEnabledProvider)) {
    // Only prebuild the small HTML document. The font base64 (≈2.3MB after
    // the WOFF2 conversion) is loaded lazily when the lyric page is opened.
    unawaited(AmllLyricPlayerState.prewarm());
  }

  print('>>> main: 启动应用...');
  runApp(UncontrolledProviderScope(container: container, child: const App()));

  // One-way visual budget degradation on sustained frame drops. AMLL lyrics
  // are deliberately outside this budget and stay enabled.
  container.read(frameBudgetMonitorProvider).start();

  // 预热插件列表：首次进入「设置 → 插件管理」时才读列表会先渲染一圈加载动画，
  // 数据到达后整页再重建一次，表现为「点一下卡一下」。这里在首帧之后（错开启动
  // 帧）把列表读进内存，插件管理页首次打开即可直接出列表。只是 SharedPreferences
  // 读取与 JSON 解析，开销很小。
  WidgetsBinding.instance.addPostFrameCallback((_) {
    Future<void>.delayed(const Duration(milliseconds: 300), () {
      container.read(pluginsProvider);
    });
  });
}

class _NeteaseImageHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    return super.createHttpClient(context)..userAgent = null;
  }
}
