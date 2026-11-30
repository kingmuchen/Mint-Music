import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/data/v2/v2_plugin_host.dart';

/// 真机冒烟测试：激活真实的「洛雪兼容环境 1.2.3」v2 制品。
///
/// 需要真实 App 运行环境（Windows 需 quickjs_c_bridge.dll，Android 需 JNI
/// .so）。flutter test 的纯 Dart 环境无法加载原生库，因此默认跳过；
/// 接入真机后把 skip 改为 false 即可验证 activate 链路。
void main() {
  testWidgets('activate real 洛雪兼容环境 1.2.3 artifact', (tester) async {
    final file = File(r'C:\Users\wujuntao\Downloads\洛雪兼容环境1.2.3 (1).js');
    if (!file.existsSync()) return;

    final hostCalls = <String>[];
    final host = await V2PluginHost.load(
      code: file.readAsStringSync(),
      pluginId: 'ceru.lx-environment',
      onHostCall: (method, data) async {
        hostCalls.add(method);
        return null;
      },
      onRegister: (kind, id, extra) {
        // ignore: avoid_print
        print('[test] register $kind:$id ${extra['methods'] ?? ''}');
      },
    );

    expect(host.isActivated, isTrue);
    expect(host.manifest.version, '1.2.3');
    expect(host.supportedSources, contains('wy'));
    expect(host.supportsProvider('wy', 'tracks.resolve'), isTrue);
    host.dispose();
  }, skip: true, timeout: const Timeout(Duration(minutes: 3)));
}
