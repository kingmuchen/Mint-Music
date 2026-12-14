import '../../../settings/domain/models/plugin_info.dart';
import '../v2/v2_models.dart';

/// CeruMusic v3 插件清单声明。
///
/// v3 与 v2 使用相同的单文件容器（`exports.manifest` + `exports.activate`），
/// 差别仅在 manifest 字段：`modules/contributes` 改为 `entry/provides/uses/ui`。
/// 本类只建模 Flutter 宿主可安全消费的契约子集；`component` / `native` 视图、
/// 本机服务、完全信任进程等 Electron 专有能力只保留原始声明，不执行。
class V3Manifest {
  final int manifestVersion;
  final String id;
  final String name;
  final String version;
  final String? description;
  final String? author;
  final String? homepage;
  final Map<String, dynamic> engines;
  final Map<String, dynamic> entry;
  final Map<String, dynamic> provides;
  final Map<String, dynamic> uses;
  final Map<String, dynamic> ui;
  final Map<String, dynamic> config;
  final Map<String, dynamic> raw;

  const V3Manifest({
    required this.manifestVersion,
    required this.id,
    required this.name,
    required this.version,
    this.description,
    this.author,
    this.homepage,
    this.engines = const {},
    this.entry = const {},
    this.provides = const {},
    this.uses = const {},
    this.ui = const {},
    this.config = const {},
    this.raw = const {},
  });

  bool get isValidV3 => manifestVersion == 3 && id.isNotEmpty;

  static Map<String, dynamic> _asMap(Object? value) =>
      value is Map ? Map<String, dynamic>.from(value) : <String, dynamic>{};

  static List<Map<String, dynamic>> _asMapList(Object? value) {
    if (value is! List) return const [];
    return value
        .whereType<Map>()
        .map((e) => Map<String, dynamic>.from(e))
        .toList();
  }

  factory V3Manifest.fromJson(Map<String, dynamic> json) {
    return V3Manifest(
      manifestVersion: (json['manifestVersion'] as num?)?.toInt() ?? 0,
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      version: json['version']?.toString() ?? '',
      description: json['description']?.toString(),
      author: (json['author'] ?? json['publisher'])?.toString(),
      homepage: json['homepage']?.toString(),
      engines: _asMap(json['engines']),
      entry: _asMap(json['entry']),
      provides: _asMap(json['provides']),
      uses: _asMap(json['uses']),
      ui: _asMap(json['ui']),
      config: _asMap(json['config']),
      raw: json,
    );
  }

  List<Map<String, dynamic>> get providerDecls =>
      _asMapList(provides['providers']);

  List<Map<String, dynamic>> get actionDecls => _asMapList(provides['actions']);

  List<Map<String, dynamic>> get importerDecls =>
      _asMapList(provides['importers']);

  /// v3 `ui.menus`：插件在宿主 UI 上的挂载点（如 `slot: playlist.import`）。
  List<Map<String, dynamic>> get menuDecls => _asMapList(ui['menus']);

  /// v3 `provides.accounts`：插件提供的登录入口（如「卡密」）。
  List<Map<String, dynamic>> get accountDecls =>
      _asMapList(provides['accounts']);

  /// v3 `provides.guestAdapters`：插件提供的 Guest（子插件）适配器声明。
  ///
  /// 与 CeruMusic `readV3Descriptor()` 的 `guestAdapters: owned(provides?.guestAdapters)`
  /// 一致；字段结构与 v2 的 `contributes.guestAdapters` 相同，可直接复用
  /// [V2GuestAdapter] 模型与既有的 GuestStore 运行时。
  List<Map<String, dynamic>> get guestAdapterDecls =>
      _asMapList(provides['guestAdapters']);

  /// v3 `guestPolicy`：Guest 的运行策略（与 v2 同名字段同结构）。
  Map<String, dynamic> get guestPolicyDecl => _asMap(raw['guestPolicy']);

  List<Map<String, dynamic>> get permissionDecls =>
      _asMapList(uses['permissions']);

  List<Map<String, dynamic>> get pageDecls => _asMapList(ui['pages']);

  List<Map<String, dynamic>> get viewDecls => _asMapList(entry['views']);

  /// v3 Provider ID 即宿主音源 ID（如 `netease` / `qq`）。
  List<String> get providerIds => providerDecls
      .map((e) => e['id']?.toString() ?? '')
      .where((id) => id.isNotEmpty)
      .toList();

  /// 映射为 v2 模型，使既有权限 UI 与 Provider 路由无需分叉即可复用。
  List<V2Permission> toV2Permissions() => permissionDecls
      .map(
        (e) => V2Permission(
          key: e['key']?.toString() ?? '',
          name: e['name']?.toString() ?? '',
          reason: e['reason']?.toString() ?? '',
          optional: e['optional'] as bool? ?? false,
        ),
      )
      .where((p) => p.key.isNotEmpty || p.name.isNotEmpty)
      .toList();

  /// 映射为 Guest 适配器声明（v2/v3 通用模型）。
  List<V2GuestAdapter> toGuestAdapters() => guestAdapterDecls
      .map((e) => V2GuestAdapter.fromJson(e))
      .where((a) => a.id.isNotEmpty)
      .toList();

  /// 映射为 Guest 策略；清单未声明时返回 null（宿主按默认深度 1 处理）。
  V2GuestPolicy? toGuestPolicy() {
    final decl = guestPolicyDecl;
    if (decl.isEmpty) return null;
    return V2GuestPolicy.fromJson(decl);
  }

  /// 映射为插件管理页所需的音源声明。
  List<PluginSource> toPluginSources() => providerDecls
      .map(
        (e) => PluginSource(
          name: e['id']?.toString() ?? '',
          qualities: (e['qualities'] as List?)
                  ?.map((q) => q.toString())
                  .toList() ??
              const [],
        ),
      )
      .where((s) => s.name.isNotEmpty)
      .toList();

  Map<String, dynamic> toJson() => Map<String, dynamic>.from(raw);
}

/// 静态读取 v3 制品的结果。代码在执行前不会被解释。
class V3Artifact {
  final V3Manifest manifest;
  final String code;

  const V3Artifact({required this.manifest, required this.code});
}

/// v3 宿主统一描述符，字段与 CeruMusic `readV3Descriptor()` 对齐。
class V3Descriptor {
  final String pluginId;
  final String name;
  final String version;
  final List<String> providers;
  final List<String> actions;
  final List<String> pages;
  final List<String> views;
  final List<V2Permission> permissions;

  const V3Descriptor({
    required this.pluginId,
    required this.name,
    required this.version,
    required this.providers,
    required this.actions,
    required this.pages,
    required this.views,
    required this.permissions,
  });

  factory V3Descriptor.fromManifest(String pluginId, V3Manifest manifest) {
    return V3Descriptor(
      pluginId: pluginId,
      name: manifest.name,
      version: manifest.version,
      providers: manifest.providerIds,
      actions: manifest.actionDecls
          .map((e) => e['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toList(),
      pages: manifest.pageDecls
          .map((e) => e['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toList(),
      views: manifest.viewDecls
          .map((e) => e['id']?.toString() ?? '')
          .where((id) => id.isNotEmpty)
          .toList(),
      permissions: manifest.toV2Permissions(),
    );
  }
}
