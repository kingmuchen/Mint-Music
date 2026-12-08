import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../../core/constants/app_constants.dart';
import '../domain/models/update_info.dart';

/// 应用内更新失败（下载、镜像回退、文件校验）。
class UpdateDownloadException implements Exception {
  const UpdateDownloadException(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Android 更新安装桥接。
///
/// 对应 MainActivity.kt 的 `com.mintmusic/update` MethodChannel。
class UpdateInstaller {
  UpdateInstaller._();

  static const MethodChannel _channel = MethodChannel('com.mintmusic/update');

  /// 当前设备主 ABI，用于在多个分包中选择正确的 APK。
  static Future<String> primaryAbi() async {
    if (!Platform.isAndroid) return '';
    try {
      return await _channel.invokeMethod<String>('getPrimaryAbi') ?? '';
    } catch (_) {
      return '';
    }
  }

  /// Android 8+ 是否允许当前应用安装未知来源 APK。
  static Future<bool> canInstallUnknownApps() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('canInstallUnknownApps') ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 打开「安装未知应用」系统设置页。
  static Future<bool> openInstallPermissionSettings() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>(
            'openInstallPermissionSettings',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// 用 FileProvider + ACTION_VIEW 拉起系统安装器。
  static Future<bool> installApk(String path) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('installApk', {'path': path}) ??
          false;
    } catch (_) {
      return false;
    }
  }
}

/// 检查应用更新：通过 GitHub Releases API 获取最新版本，并支持应用内下载 APK。
class UpdateService {
  UpdateService({Dio? dio}) : _dio = dio ?? _createDio();

  /// 项目 GitHub 仓库（releases 页面地址与版本检查 API 共用）。
  static const String repo = 'kingmuchen/Mint-Music';

  static const String releasesPageUrl =
      'https://github.com/kingmuchen/Mint-Music/releases';

  /// GitHub 最新版本 API（无需鉴权，返回最新正式 release）。
  static const String _latestReleasePath = '/repos/$repo/releases/latest';

  /// API 也加一条 gh-proxy 兜底，避免 api.github.com 在国内不可达。
  static const List<String> _apiBases = <String>[
    'https://api.github.com',
    'https://gh-proxy.com/https://api.github.com',
  ];

  /// APK 下载镜像。按顺序尝试，最后回退 GitHub 直连。
  static const List<String> _apkMirrorPrefixes = <String>[
    'https://v4.gh-proxy.org/',
    'https://gh-proxy.com/',
    'https://ghfast.top/',
  ];

  static const String _updateDirName = 'mintmusic_update';

  final Dio _dio;

  static Dio _createDio() {
    return Dio(
      BaseOptions(
        connectTimeout: AppConstants.connectTimeout,
        receiveTimeout: AppConstants.receiveTimeout,
        // GitHub API 要求 User-Agent；app 全局 HttpOverrides 会去掉 UA，
        // 这里显式带上。
        headers: {
          'User-Agent': 'MintMusic/${AppConstants.appVersion}',
          'Accept': 'application/vnd.github+json',
        },
      ),
    );
  }

  /// 大文件下载不能沿用检查更新接口的 30 秒接收超时。
  static Dio _createDownloadDio() {
    return Dio(
      BaseOptions(
        connectTimeout: AppConstants.connectTimeout,
        receiveTimeout: const Duration(minutes: 5),
        headers: {'User-Agent': 'MintMusic/${AppConstants.appVersion}'},
        followRedirects: true,
        maxRedirects: 5,
      ),
    );
  }

  /// 拉取最新 release。所有 API 地址均失败或解析失败时返回 null。
  Future<UpdateInfo?> fetchLatestRelease() async {
    Map<dynamic, dynamic>? data;
    for (final base in _apiBases) {
      try {
        final response = await _dio.get<dynamic>('$base$_latestReleasePath');
        if (response.statusCode == 200 && response.data is Map) {
          data = response.data as Map<dynamic, dynamic>;
          break;
        }
      } catch (_) {
        // 静默尝试下一条 API 地址。
      }
    }
    if (data == null) return null;

    final abi = await UpdateInstaller.primaryAbi();
    return _parseRelease(data, abi);
  }

  UpdateInfo? _parseRelease(Map<dynamic, dynamic> data, String abi) {
    final tag = data['tag_name']?.toString();
    final name = data['name']?.toString();
    if (tag == null || tag.isEmpty) return null;

    final htmlUrl = data['html_url']?.toString() ?? releasesPageUrl;

    final apkAssets = <Map<dynamic, dynamic>>[];
    final assets = data['assets'];
    if (assets is List) {
      for (final asset in assets) {
        if (asset is Map &&
            asset['name']?.toString().toLowerCase().endsWith('.apk') == true) {
          apkAssets.add(asset);
        }
      }
    }

    final chosenApk = _pickApkAsset(apkAssets, abi);
    final apkUrl = chosenApk?['browser_download_url']?.toString();

    return UpdateInfo(
      version: tag,
      name: name ?? tag,
      notes: data['body']?.toString(),
      htmlUrl: htmlUrl,
      apkUrl: apkUrl,
      apkName: chosenApk?['name']?.toString(),
      apkSize: _parseSize(chosenApk?['size']),
    );
  }

  /// 优先 ABI 匹配包，其次 universal 包，最后才取第一个 APK。
  static Map<dynamic, dynamic>? _pickApkAsset(
    List<Map<dynamic, dynamic>> assets,
    String abi,
  ) {
    if (assets.isEmpty) return null;
    final abiLower = abi.toLowerCase();
    Map<dynamic, dynamic>? byAbi;
    Map<dynamic, dynamic>? universal;

    for (final asset in assets) {
      final fileName = asset['name']?.toString().toLowerCase() ?? '';
      if (abiLower.isNotEmpty && fileName.contains(abiLower)) {
        byAbi ??= asset;
      }
      if (fileName.contains('universal')) {
        universal ??= asset;
      }
    }
    return byAbi ?? universal ?? assets.first;
  }

  static int? _parseSize(dynamic value) {
    if (value is num) return value.toInt();
    return int.tryParse(value?.toString() ?? '');
  }

  /// 镜像优先下载 APK，失败后依次尝试其他镜像和 GitHub 直连。
  ///
  /// 返回下载后的本地文件路径。进度回调中 total 为 -1 表示服务端未给出长度。
  static Future<String> downloadApk(
    UpdateInfo info, {
    required void Function(int received, int total) onProgress,
    CancelToken? cancelToken,
  }) async {
    final apkUrl = info.apkUrl;
    if (apkUrl == null || apkUrl.isEmpty) {
      throw const UpdateDownloadException('当前版本没有 APK 附件，请改用浏览器下载。');
    }

    final tempDir = await getTemporaryDirectory();
    final updateDir = Directory(p.join(tempDir.path, _updateDirName));
    await updateDir.create(recursive: true);

    var fileName = info.apkName ?? Uri.parse(apkUrl).pathSegments.last;
    if (fileName.isEmpty) fileName = 'mintmusic-update.apk';
    if (!fileName.toLowerCase().endsWith('.apk')) fileName = '$fileName.apk';
    final savePath = p.join(updateDir.path, _safeFileName(fileName));

    Object? lastError;
    for (final url in _apkDownloadUrls(apkUrl)) {
      try {
        await _downloadOnce(
          url,
          savePath,
          onProgress: onProgress,
          cancelToken: cancelToken,
        );
        await _validateApk(File(savePath), info.apkSize);
        return savePath;
      } on DioException catch (e) {
        if (cancelToken?.isCancelled ?? false) rethrow;
        lastError = e.error ?? e.message;
      } catch (e) {
        if (cancelToken?.isCancelled ?? false) rethrow;
        lastError = e;
      }
      await _deleteIfExists(savePath);
    }

    throw UpdateDownloadException('下载 APK 失败：$lastError');
  }

  static List<String> _apkDownloadUrls(String original) {
    final urls = <String>[];
    final seen = <String>{};
    for (final prefix in _apkMirrorPrefixes) {
      final url = '$prefix$original';
      if (seen.add(url)) urls.add(url);
    }
    if (seen.add(original)) urls.add(original);
    return urls;
  }

  static Future<void> _downloadOnce(
    String url,
    String savePath, {
    required void Function(int received, int total) onProgress,
    CancelToken? cancelToken,
  }) async {
    await _deleteIfExists(savePath);
    await _createDownloadDio().download(
      url,
      savePath,
      cancelToken: cancelToken,
      onReceiveProgress: (received, total) {
        onProgress(received, total > 0 ? total : -1);
      },
    );
  }

  /// 代理有时会用 200 返回 HTML 错误页，这里校验 APK 的 ZIP 头与文件大小。
  static Future<void> _validateApk(File file, int? expectedSize) async {
    if (!await file.exists()) {
      throw const UpdateDownloadException('下载文件不存在。');
    }
    final size = await file.length();
    if (size <= 0) {
      throw const UpdateDownloadException('下载文件为空。');
    }
    if (expectedSize != null &&
        expectedSize > 0 &&
        (size - expectedSize).abs() > expectedSize * 0.02) {
      throw UpdateDownloadException('下载文件大小异常（$size / $expectedSize 字节）。');
    }

    final handle = file.openSync();
    try {
      final header = handle.readSync(4);
      if (header.length < 4 || header[0] != 0x50 || header[1] != 0x4b) {
        throw const UpdateDownloadException('下载内容不是有效 APK。');
      }
    } finally {
      handle.closeSync();
    }
  }

  static String _safeFileName(String name) {
    final cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_');
    return cleaned.isEmpty ? 'mintmusic-update.apk' : cleaned;
  }

  static Future<void> _deleteIfExists(String path) async {
    final file = File(path);
    if (!await file.exists()) return;
    try {
      await file.delete();
    } catch (_) {
      // 删除失败不影响下一次覆盖下载。
    }
  }

  /// 判断远端版本是否比当前版本更新（逐段数字比较，参考 CeruMusic 实现）。
  static bool isNewerVersion(String remoteVersion, String currentVersion) {
    List<int> parseVersion(String version) {
      return version
          .replaceFirst(RegExp('^v'), '')
          .split('.')
          .map((item) => int.tryParse(item) ?? 0)
          .toList();
    }

    final remote = parseVersion(remoteVersion);
    final current = parseVersion(currentVersion);

    for (
      int i = 0;
      i < (remote.length > current.length ? remote.length : current.length);
      i++
    ) {
      final r = i < remote.length ? remote[i] : 0;
      final c = i < current.length ? current[i] : 0;
      if (r > c) return true;
      if (r < c) return false;
    }
    return false;
  }
}
