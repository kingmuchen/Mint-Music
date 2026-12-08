import 'dart:io';
import 'package:permission_handler/permission_handler.dart';
import 'media_scanner.dart';

/// 检查是否真的能写入指定路径。
///
/// 用「在目标目录创建临时文件」做能力探测，而不是只看权限状态：
/// - Android 10 及以下配合 `requestLegacyExternalStorage="true"`，
///   拿到 WRITE_EXTERNAL_STORAGE 后公共目录就可写，不该再引导用户去开全盘权限；
/// - Android 11+ 分区存储下只有 MANAGE_EXTERNAL_STORAGE 能写公共目录，
///   探测会失败，调用方再决定是否申请。
Future<bool> hasWriteAccess(String path) async {
  if (!isPublicDirectory(path)) return true;
  if (!Platform.isAndroid) return true;

  try {
    final probe = await File(path).parent.createTemp('.mintmusic_write_');
    await probe.delete();
    return true;
  } catch (_) {
    return false;
  }
}

/// 确保能写入 [path]，返回最终是否具备写权限。
///
/// 不会主动跳系统设置：调用方拿到 false 后可以给出自己的说明和跳转入口。
/// Android 10 及以下先走普通存储权限（配合 legacy 标志），
/// Android 11+ 才申请 MANAGE_EXTERNAL_STORAGE。
Future<bool> ensureWriteAccess(String path) async {
  if (await hasWriteAccess(path)) return true;

  try {
    final legacy = await Permission.storage.request();
    if (legacy.isGranted && await hasWriteAccess(path)) return true;
  } catch (_) {
    // Android 13+ 不再提供该权限，继续走 MANAGE_EXTERNAL_STORAGE。
  }

  final granted = await requestManageStorage(openSettingsOnDenied: false);
  if (!granted) return false;
  return hasWriteAccess(path);
}

/// 请求 MANAGE_EXTERNAL_STORAGE 权限，返回是否已获得。
///
/// [openSettingsOnDenied] 为 false 时只弹系统授权页，不主动二次跳转设置，
/// 便于调用方给出自己的说明和「去开启」按钮。
Future<bool> requestManageStorage({
  bool openSettingsOnDenied = true,
}) async {
  if (!Platform.isAndroid) return true;

  final status = await Permission.manageExternalStorage.request();
  if (status.isGranted) return true;

  if (openSettingsOnDenied && status.isDenied) {
    await openManageStorageSettings();
    final newStatus = await Permission.manageExternalStorage.status;
    return newStatus.isGranted;
  }

  return false;
}

/// 是否是公共存储目录（非 app 私有目录）
bool isPublicDirectory(String path) {
  return !path.contains('/Android/data/');
}
