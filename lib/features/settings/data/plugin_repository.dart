import 'dart:convert';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../../plugin/data/v2/plugin_artifact_reader.dart';
import '../../plugin/data/v3/v3_artifact_reader.dart';
import '../domain/models/plugin_info.dart';
import 'ceru_market.dart';

/// 顶层函数供 `compute` 使用（实例方法里的闭包会带上 PluginRepository/Dio）。
List<dynamic> _decodePluginListJson(String raw) =>
    jsonDecode(raw) as List<dynamic>;

String _encodePluginListJson(List<Map<String, dynamic>> plugins) =>
    jsonEncode(plugins);

class PluginRepository {
  static const _key = 'installed_plugins';
  final Dio _dio = Dio();

  Future<List<PluginInfo>> loadPlugins() async {
    final prefs = await SharedPreferences.getInstance();
    final data = prefs.getString(_key);
    if (data == null) return [];
    final list = await compute(_decodePluginListJson, data);
    return list
        .map((e) => PluginInfo.fromJson(e as Map<String, dynamic>))
        .toList();
  }

  Future<void> savePlugins(List<PluginInfo> plugins) async {
    final prefs = await SharedPreferences.getInstance();
    final pluginMaps = plugins.map((p) => p.toJson()).toList();
    final data = await compute(_encodePluginListJson, pluginMaps);
    await prefs.setString(_key, data);
  }

  Future<String> _getPluginsDir() async {
    final appDir = await getApplicationDocumentsDirectory();
    final pluginsDir = Directory('${appDir.path}/plugins');
    if (!await pluginsDir.exists()) {
      await pluginsDir.create(recursive: true);
    }
    return pluginsDir.path;
  }

  Future<PluginInfo> selectAndAddPlugin(String type) async {
    final result = await FilePicker.platform.pickFiles(
      dialogTitle: '请选择你的 ${type == 'lx' ? '洛雪' : '澜音'} js插件',
      type: FileType.custom,
      allowedExtensions: ['js'],
    );

    if (result == null || result.files.isEmpty) {
      throw Exception('未选择文件');
    }

    final filePath = result.files.single.path;
    if (filePath == null) {
      throw Exception('无法获取文件路径');
    }

    final file = File(filePath);
    final fileName = file.uri.pathSegments.last;
    String pluginCode = await file.readAsString();

    _validatePluginCode(pluginCode, type);

    return await addPlugin(pluginCode, fileName, type);
  }

  Future<PluginInfo> downloadAndAddPlugin(String url, String type) async {
    final response = await _dio.get(
      url,
      options: Options(
        responseType: ResponseType.plain,
        headers: {'User-Agent': 'MintMusic/1.0'},
        receiveTimeout: const Duration(seconds: 30),
      ),
    );

    if (response.statusCode != 200) {
      throw Exception('下载失败: HTTP ${response.statusCode}');
    }

    String pluginCode = response.data.toString();
    if (pluginCode.trim().isEmpty) {
      throw Exception('下载的文件内容为空');
    }

    _validatePluginCode(pluginCode, type);

    final fileName = 'downloaded_${DateTime.now().millisecondsSinceEpoch}.js';
    return await addPlugin(pluginCode, fileName, type);
  }

  void _validatePluginCode(String code, String type) {
    if (type == 'cr') {
      if (!code.toLowerCase().contains('cerumusic')) {
        throw Exception('澜音插件格式校验失败：代码中未找到cerumusic关键字');
      }
    } else if (type == 'lx') {
      if (!code.toLowerCase().contains('lx')) {
        throw Exception('洛雪插件格式校验失败：代码中未找到lx关键字');
      }
    }
  }

  Future<PluginInfo> addPlugin(
    String pluginCode,
    String pluginName,
    String type,
  ) async {
    final pluginInfo = _parsePluginInfo(pluginCode);

    if (pluginInfo['name'] == null ||
        pluginInfo['version'] == null ||
        pluginInfo['author'] == null) {
      throw Exception('插件信息不完整，必须包含名称、版本和作者信息');
    }

    final plugins = await loadPlugins();
    final duplicate = plugins.where(
      (p) => p.name == pluginInfo['name'] && p.version == pluginInfo['version'],
    );
    if (duplicate.isNotEmpty) {
      throw Exception(
        '插件 "${pluginInfo['name']} v${pluginInfo['version']}" 已存在，不能重复添加',
      );
    }

    final pluginId = DateTime.now().millisecondsSinceEpoch.toRadixString(16);
    final safeName = (pluginName).replaceAll(RegExp(r'[^\w\d-]'), '_');
    final pluginsDir = await _getPluginsDir();
    final destPath = '$pluginsDir/${pluginId}_$safeName';
    final destFile = File(destPath);
    await destFile.writeAsString(pluginCode);

    final sources = _parseSupportedSources(pluginCode);

    final plugin = PluginInfo(
      id: pluginId,
      name: pluginInfo['name'] as String,
      version: pluginInfo['version'] as String,
      author: pluginInfo['author'] as String,
      description: pluginInfo['description'] ?? '',
      type: type,
      installTime: DateTime.now(),
      supportedSources: sources,
      filePath: destPath,
      isEnabled: plugins.isEmpty,
    );

    plugins.add(plugin);
    await savePlugins(plugins);
    return plugin;
  }

  Map<String, String?> _parsePluginInfo(String code) {
    final nameMatch = RegExp(
      "name\\s*:\\s*['\"]([^'\"]+)['\"]",
    ).firstMatch(code);
    final versionMatch = RegExp(
      "version\\s*:\\s*['\"]([^'\"]+)['\"]",
    ).firstMatch(code);
    final authorMatch = RegExp(
      "author\\s*:\\s*['\"]([^'\"]+)['\"]",
    ).firstMatch(code);
    final descMatch = RegExp(
      "description\\s*:\\s*['\"]([^'\"]+)['\"]",
    ).firstMatch(code);

    return {
      'name': nameMatch?.group(1),
      'version': versionMatch?.group(1),
      'author': authorMatch?.group(1),
      'description': descMatch?.group(1),
    };
  }

  List<PluginSource> _parseSupportedSources(String code) {
    final sources = <PluginSource>[];
    final sourceMatch = RegExp(
      "sources\\s*:\\s*\\[([\\s\\S]*?)\\]",
      multiLine: true,
    ).firstMatch(code);
    if (sourceMatch != null) {
      final sourcesBlock = sourceMatch.group(1)!;
      final sourceEntries = RegExp(
        "\\{[\\s\\S]*?name\\s*:\\s*['\"]([^'\"]+)['\"][\\s\\S]*?qualities\\s*:\\s*\\[([^\\]]*)\\]",
      ).allMatches(sourcesBlock);
      for (final entry in sourceEntries) {
        final name = entry.group(1)!;
        final qualitiesStr = entry.group(2)!;
        final qualities = RegExp(
          "['\"]([^'\"]+)['\"]",
        ).allMatches(qualitiesStr).map((m) => m.group(1)!).toList();
        sources.add(PluginSource(name: name, qualities: qualities));
      }
    }
    return sources;
  }

  Future<void> uninstallPlugin(String id) async {
    final plugins = await loadPlugins();
    final plugin = plugins.where((p) => p.id == id).firstOrNull;
    if (plugin?.filePath != null) {
      final file = File(plugin!.filePath!);
      if (await file.exists()) {
        await file.delete();
      }
    }
    plugins.removeWhere((p) => p.id == id);
    await savePlugins(plugins);
  }

  Future<void> togglePlugin(String id, bool isEnabled) async {
    final plugins = await loadPlugins();
    final index = plugins.indexWhere((p) => p.id == id);
    if (index != -1) {
      if (isEnabled) {
        final updatedPlugins = plugins
            .map((plugin) => plugin.copyWith(isEnabled: plugin.id == id))
            .toList();
        await savePlugins(updatedPlugins);
      } else {
        plugins[index] = plugins[index].copyWith(isEnabled: false);
        await savePlugins(plugins);
      }
    }
  }

  Future<void> updatePlugin(PluginInfo plugin) async {
    final plugins = await loadPlugins();
    final index = plugins.indexWhere((p) => p.id == plugin.id);
    if (index != -1) {
      plugins[index] = plugin;
      await savePlugins(plugins);
    }
  }

  /// Normalize a URL that may be a GitHub/Gitee blob page URL to a raw
  /// content URL, so that the response contains JS code instead of HTML.
  String _normalizeUpdateUrl(String url) {
    // GitHub blob → raw
    final githubBlobPattern = RegExp(
      r'^https?://github\.com/([^/]+/[^/]+)/blob/([^?#]+)',
    );
    final githubMatch = githubBlobPattern.firstMatch(url);
    if (githubMatch != null) {
      final repoPath = githubMatch.group(1);
      final branchAndPath = githubMatch.group(2);
      return 'https://raw.githubusercontent.com/$repoPath/$branchAndPath';
    }

    // GitHub repo page → try fetching latest release JS
    // e.g. https://github.com/owner/repo → look for a .js file in repo
    final githubRepoPattern = RegExp(
      r'^https?://github\.com/([^/]+/[^/]+)/?$'
    );
    final repoMatch = githubRepoPattern.firstMatch(url);
    if (repoMatch != null) {
      // Can't reliably determine the JS file path from just the repo URL.
      // Return as-is and let the caller handle the failure gracefully.
    }

    return url;
  }

  /// 老版本从 Ceru 市场安装时保存的是仓库首页，无法确定具体 JS 文件；
  /// 这里用官方目录反查文件名，回退到可直接下载的 raw 地址。
  bool _isCeruRepositoryRootUrl(String url) {
    const roots = [
      'https://github.com/hebijunge/musicfree-plugins',
      'https://hebijunge.github.io/musicfree-plugins',
      'https://cdn.jsdelivr.net/gh/hebijunge/musicfree-plugins@master',
    ];
    return roots.any((root) => url == root || url == '$root/');
  }

  /// Check if a plugin has an update available by fetching its updateUrl
  /// and comparing the version number.
  Future<PluginUpdateResult> checkPluginUpdate(
    PluginInfo plugin, {
    List<CeruMarketEntry>? marketCatalog,
  }) async {
    if (plugin.updateUrl == null || plugin.updateUrl!.isEmpty) {
      return PluginUpdateResult(plugin: plugin, available: false);
    }

    var url = _normalizeUpdateUrl(plugin.updateUrl!);
    if (_isCeruRepositoryRootUrl(url)) {
      final entry = marketCatalog?.where(
        (e) => e.id == plugin.manifestId || e.name == plugin.name,
      ).firstOrNull;
      if (entry == null) {
        return PluginUpdateResult(plugin: plugin, available: false);
      }
      final candidates = CeruMarketService.repositoryUrls(
        'ceru-plugins/${entry.file}',
      );
      if (candidates.isEmpty) {
        return PluginUpdateResult(plugin: plugin, available: false);
      }
      url = candidates.first;
    }

    try {
      final response = await _dio.get(
        url,
        options: Options(
          responseType: ResponseType.plain,
          headers: {
            'User-Agent':
                'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
                '(KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36',
          },
          receiveTimeout: const Duration(seconds: 15),
          followRedirects: true,
          maxRedirects: 5,
        ),
      );

      if (response.statusCode != 200) {
        return PluginUpdateResult(plugin: plugin, available: false);
      }

      final code = response.data.toString();
      final remoteVersion = _extractVersionFromCode(code);

      if (remoteVersion != null && _isNewerVersion(remoteVersion, plugin.version)) {
        return PluginUpdateResult(
          plugin: plugin,
          available: true,
          remoteVersion: remoteVersion,
          remoteCode: code,
          updateUrl: url,
        );
      }
    } catch (e) {
      print('[PluginRepository] Update check failed for ${plugin.name}: $e');
    }

    return PluginUpdateResult(plugin: plugin, available: false);
  }

  /// Check all installed plugins for updates.
  ///
  /// 传入的 [plugins] 可以是设置页合并后的 v1/v2/v3 列表；不传时保持
  /// 启动检查的旧行为，只查 v1 插件。
  Future<List<PluginUpdateResult>> checkAllPluginUpdates([
    List<PluginInfo>? plugins,
  ]) async {
    final targets = plugins ?? await loadPlugins();
    final withUpdateUrl = targets
        .where((plugin) => plugin.updateUrl != null && plugin.updateUrl!.isNotEmpty)
        .toList();
    if (withUpdateUrl.isEmpty) return const [];

    List<CeruMarketEntry>? catalog;
    if (withUpdateUrl.any(
      (plugin) =>
          _isCeruRepositoryRootUrl(_normalizeUpdateUrl(plugin.updateUrl!)),
    )) {
      try {
        catalog = await CeruMarketService().fetchCatalog();
      } catch (e) {
        print('[PluginRepository] 无法读取 Ceru 插件目录: $e');
      }
    }

    return Future.wait(
      withUpdateUrl.map(
        (plugin) => checkPluginUpdate(plugin, marketCatalog: catalog),
      ),
    );
  }

  /// Extract version string from plugin JS code.
  String? _extractVersionFromCode(String code) {
    // Ceru v3/v2 制品的清单是静态字面量，优先从清单顶层读取版本，
    // 避免误取插件内部依赖或注释里的 version。
    final v3 = V3ArtifactReader.tryRead(code);
    if (v3 != null) return v3.manifest.version;
    final v2 = PluginArtifactReader.tryRead(code);
    if (v2 != null) return v2.manifest.version;

    // Try common version patterns in JS plugin code
    // 1. @version X.Y.Z in comment header
    final commentVersion = RegExp(
      r'@version\s+(\S+)',
      caseSensitive: false,
    ).firstMatch(code);
    if (commentVersion != null) {
      return commentVersion.group(1);
    }

    // 2. version: 'X.Y.Z' in object literal
    final objectVersion = RegExp(
      "version\\s*:\\s*['\"]([^'\"]+)['\"]",
      caseSensitive: false,
    ).firstMatch(code);
    if (objectVersion != null) {
      return objectVersion.group(1);
    }

    // 3. "version": "X.Y.Z" in JSON-like metadata
    final jsonVersion = RegExp(
      '"version"\\s*:\\s*"([^"]+)"',
      caseSensitive: false,
    ).firstMatch(code);
    return jsonVersion?.group(1);
  }

  /// Compare two semantic version strings.
  /// Returns true if [remote] is newer than [local].
  bool _isNewerVersion(String remote, String local) {
    final remoteParts = _parseVersion(remote);
    final localParts = _parseVersion(local);

    final length = remoteParts.length > localParts.length
        ? remoteParts.length
        : localParts.length;
    for (var i = 0; i < length; i++) {
      final r = i < remoteParts.length ? remoteParts[i] : 0;
      final l = i < localParts.length ? localParts[i] : 0;
      if (r > l) return true;
      if (r < l) return false;
    }
    return false;
  }

  List<int> _parseVersion(String version) {
    final cleaned = version.replaceAll(RegExp(r'[^0-9.]'), '');
    return cleaned.split('.').map((s) => int.tryParse(s) ?? 0).toList();
  }
}

class PluginUpdateResult {
  final PluginInfo plugin;
  final bool available;
  final String? remoteVersion;
  final String? remoteCode;
  final String? updateUrl;

  const PluginUpdateResult({
    required this.plugin,
    required this.available,
    this.remoteVersion,
    this.remoteCode,
    this.updateUrl,
  });
}
