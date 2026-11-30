import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/application/v2/v2_plugin_service.dart';

void main() {
  test('ctx.guests.list 协议返回裸数组而不是包装对象', () async {
    final service = V2PluginService();
    final result = await service.handleHostCall(
      'ceru.lx-environment',
      'guests.list',
      const <String, dynamic>{},
    );
    // 兼容环境内部会调用 guests.find(...)，必须是数组。
    expect(result, isA<List>());
    service.dispose();
  });
}
