import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 官方 Ceru 音源市场目录条目。
///
/// 数据来自 CeruMusic 官方插件仓库的 ceru-list.json：
/// https://github.com/hebijunge/musicfree-plugins
class CeruMarketEntry {
  final String id;
  final String name;
  final String version;
  final String author;
  final String description;
  final String category;
  final String file;

  const CeruMarketEntry({
    required this.id,
    required this.name,
    required this.version,
    required this.author,
    required this.description,
    required this.category,
    required this.file,
  });

  /// 官方仓库里这几个平台的 id，UI 上排在最前面。
  bool get isCommonPlatform {
    const common = {'qq', 'kuwo', 'kugou', 'netease', 'migu', 'qishui'};
    return common.contains(id.replaceFirst('ceru.', ''));
  }

  factory CeruMarketEntry.fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString() ?? '';
    return CeruMarketEntry(
      id: id,
      name: json['name']?.toString() ?? id,
      version: json['version']?.toString() ?? '0.0.0',
      author: json['author']?.toString() ?? '',
      description: json['description']?.toString() ?? '',
      category: json['category']?.toString() ?? '其他',
      file: json['file']?.toString() ?? '',
    );
  }
}
/// 官方 Ceru 插件市场的下载服务。
///
/// 参照 CeruMusic / CeruMusic-Mobile 的实现：同一仓库提供三条下载线路
/// （GitHub 原始文件、仓库 GitHub Pages、jsDelivr CDN），按顺序回退，
/// 避免国内网络直连 raw.githubusercontent.com 失败。
class CeruMarketService {
  static const List<({String name, String base})> _lines = [
    (
      name: 'GitHub 原始文件',
      base: 'https://raw.githubusercontent.com/hebijunge/musicfree-plugins/master/',
    ),
    (
      name: '仓库 GitHub Pages',
      base: 'https://hebijunge.github.io/musicfree-plugins/',
    ),
    (
      name: 'jsDelivr CDN',
      base: 'https://cdn.jsdelivr.net/gh/hebijunge/musicfree-plugins@master/',
    ),
  ];

  static const _catalogPath = 'ceru-list.json';
  static const String _cacheKey = 'ceru.market.catalog.v1';

  final Dio _dio;

  CeruMarketService({Dio? dio}) : _dio = dio ?? Dio();

  /// 拼接某个仓库文件的下载地址（按线路优先级）。
  static List<String> repositoryUrls(String path) {
    if (path == _catalogPath) {
      return _lines.map((line) => '${line.base}$path').toList();
    }
    if (!RegExp(r'^ceru-plugins/[\w.-]+\.ceru\.js$').hasMatch(path)) {
      return const [];
    }
    return _lines.map((line) => '${line.base}$path').toList();
  }

  /// 拉取官方插件目录。失败时回退到本地缓存，保证离线时仍能看到列表。
  Future<List<CeruMarketEntry>> fetchCatalog() async {
    final failures = <String>[];
    for (final url in repositoryUrls(_catalogPath)) {
      try {
        final response = await _dio.get<String>(
          url,
          options: Options(
            responseType: ResponseType.plain,
            headers: const {'User-Agent': 'MintMusic/1.0'},
            receiveTimeout: const Duration(seconds: 15),
          ),
        );
        final body = response.data;
        if (body == null || body.trim().isEmpty) {
          failures.add('$url: 返回内容为空');
          continue;
        }
        if (RegExp(r'^\s*(?:<!doctype\s+html|<html)', caseSensitive: false)
            .hasMatch(body)) {
          failures.add('$url: 返回的是网页，不是目录');
          continue;
        }
        final entries = parseCatalog(body);
        await _cacheCatalog(body);
        return entries;
      } catch (e) {
        failures.add('$url: ${_describeError(e)}');
      }
    }
    final cached = await _readCachedCatalog();
    if (cached.isNotEmpty) return cached;
    throw Exception('获取官方音源目录失败：${failures.join('；')}');
  }

  /// 解析 ceru-list.json。
  static List<CeruMarketEntry> parseCatalog(String body) {
    final decoded = jsonDecode(body);
    if (decoded is! Map) return const [];
    final plugins = decoded['plugins'];
    if (plugins is! List) return const [];
    final entries = <CeruMarketEntry>[];
    final seen = <String>{};
    for (final item in plugins) {
      if (item is! Map) continue;
      final entry = CeruMarketEntry.fromJson(Map<String, dynamic>.from(item));
      if (entry.id.isEmpty || entry.file.isEmpty) continue;
      if (!RegExp(r'^[\w.-]+\.ceru\.js$').hasMatch(entry.file)) continue;
      if (!seen.add(entry.id)) continue;
      entries.add(entry);
    }
    entries.sort((a, b) {
      if (a.isCommonPlatform != b.isCommonPlatform) {
        return a.isCommonPlatform ? -1 : 1;
      }
      return a.name.compareTo(b.name);
    });
    return entries;
  }

  /// 下载某个插件的 JS 源码。
  Future<String> downloadPlugin(CeruMarketEntry entry) async {
    final path = 'ceru-plugins/${entry.file}';
    final urls = repositoryUrls(path);
    if (urls.isEmpty) throw Exception('不支持的插件文件：${entry.file}');
    final failures = <String>[];
    for (final url in urls) {
      try {
        final response = await _dio.get<String>(
          url,
          options: Options(
            responseType: ResponseType.plain,
            headers: const {'User-Agent': 'MintMusic/1.0'},
            receiveTimeout: const Duration(seconds: 30),
          ),
        );
        final body = response.data;
        if (body == null || body.trim().isEmpty) {
          failures.add('$url: 返回内容为空');
          continue;
        }
        if (RegExp(r'^\s*(?:<!doctype\s+html|<html)', caseSensitive: false)
            .hasMatch(body)) {
          failures.add('$url: 返回的是网页，不是插件');
          continue;
        }
        return body;
      } catch (e) {
        failures.add('$url: ${_describeError(e)}');
      }
    }
    throw Exception('下载插件失败：${failures.join('；')}');
  }

  static String _describeError(Object error) {
    final text = error.toString();
    return text.length > 120 ? '${text.substring(0, 120)}…' : text;
  }

  Future<void> _cacheCatalog(String body) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey, body);
    } catch (_) {}
  }

  Future<List<CeruMarketEntry>> _readCachedCatalog() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final body = prefs.getString(_cacheKey);
      if (body == null || body.trim().isEmpty) return const [];
      return parseCatalog(body);
    } catch (_) {
      return const [];
    }
  }
}