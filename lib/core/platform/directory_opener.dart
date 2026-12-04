import 'dart:io';

import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// 在系统文件管理器中打开目录。
///
/// Android 走原生 MethodChannel（FileProvider + ACTION_VIEW）；
/// 桌面端用系统命令；均失败时返回 false，由调用方给用户明确反馈。
class DirectoryOpener {
  static const _channel = MethodChannel('com.mintmusic/directory');

  static Future<bool> open(String path) async {
    if (path.isEmpty) return false;

    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final opened =
            await _channel.invokeMethod<bool>('open', {'path': path});
        if (opened == true) return true;
      } on MissingPluginException {
        // 原生端未实现（例如 iOS / 测试环境），继续尝试回退方案。
      } catch (_) {}

      // iOS 上 file:// 通常可以唤起文件应用；Android N+ 会因 file:// 受限而失败。
      try {
        return await launchUrl(
          Uri.file(path),
          mode: LaunchMode.externalApplication,
        );
      } catch (_) {
        return false;
      }
    }

    // Windows / macOS / Linux
    try {
      final command = Platform.isWindows
          ? 'explorer'
          : Platform.isMacOS
              ? 'open'
              : 'xdg-open';
      final result = await Process.run(command, [path]);
      return result.exitCode == 0;
    } catch (_) {
      return false;
    }
  }
}
