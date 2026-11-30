import '../../../plugin/domain/v2/v2_models.dart';

class PluginSource {
  final String name;
  final List<String> qualities;

  const PluginSource({
    required this.name,
    required this.qualities,
  });

  Map<String, dynamic> toJson() => {
        'name': name,
        'qualities': qualities,
      };

  factory PluginSource.fromJson(Map<String, dynamic> json) {
    return PluginSource(
      name: json['name'] as String,
      qualities: List<String>.from(json['qualities'] as List),
    );
  }
}

/// 插件制品格式。
/// - `v3`：CeruMusic v3 单文件制品（同容器，清单用 `entry/provides/uses/ui`）
/// - `v2`：CeruMusic v2 单文件制品（`exports.manifest` + `exports.activate`）
/// - `v1`：旧版澜音插件（`module.exports = {pluginInfo, sources, musicUrl}`）
/// - `lx`：旧版洛雪音源脚本（v2 中禁止直接导入，必须作为 Guest 导入兼容环境）
class PluginFormat {
  static const String v3 = 'v3';
  static const String v2 = 'v2';
  static const String v1 = 'v1';
  static const String lx = 'lx';
}

class PluginInfo {
  final String id;
  final String name;
  final String version;
  final String author;
  final String description;
  final String type;
  final bool isEnabled;
  final DateTime installTime;
  final List<PluginSource> supportedSources;
  final String? filePath;
  final String? updateUrl;

  /// 新增：制品格式，默认为 v1 以兼容历史安装记录。
  final String format;

  /// 新增：v2 manifest.id（用于 sha256 文件名与升级比对）。
  final String? manifestId;

  /// 新增：v2 兼容环境声明的 Guest 适配器。
  final List<V2GuestAdapter> guestAdapters;

  /// 新增：v2 插件声明的权限。
  final List<V2Permission> permissions;

  /// 新增：v2 Guest 策略（最大深度、网络授权方式等）。
  final V2GuestPolicy? guestPolicy;

  const PluginInfo({
    required this.id,
    required this.name,
    required this.version,
    required this.author,
    this.description = '',
    this.type = 'cr',
    this.isEnabled = true,
    required this.installTime,
    this.supportedSources = const [],
    this.filePath,
    this.updateUrl,
    this.format = PluginFormat.v1,
    this.manifestId,
    this.guestAdapters = const [],
    this.permissions = const [],
    this.guestPolicy,
  });

  bool get isV2 => format == PluginFormat.v2;
  bool get isV3 => format == PluginFormat.v3;
  bool get isCeruPlugin => isV2 || isV3;
  bool get isCompatEnvironment => guestAdapters.isNotEmpty;

  PluginInfo copyWith({
    String? id,
    String? name,
    String? version,
    String? author,
    String? description,
    String? type,
    bool? isEnabled,
    DateTime? installTime,
    List<PluginSource>? supportedSources,
    String? filePath,
    String? updateUrl,
    String? format,
    String? manifestId,
    List<V2GuestAdapter>? guestAdapters,
    List<V2Permission>? permissions,
    V2GuestPolicy? guestPolicy,
  }) {
    return PluginInfo(
      id: id ?? this.id,
      name: name ?? this.name,
      version: version ?? this.version,
      author: author ?? this.author,
      description: description ?? this.description,
      type: type ?? this.type,
      isEnabled: isEnabled ?? this.isEnabled,
      installTime: installTime ?? this.installTime,
      supportedSources: supportedSources ?? this.supportedSources,
      filePath: filePath ?? this.filePath,
      updateUrl: updateUrl ?? this.updateUrl,
      format: format ?? this.format,
      manifestId: manifestId ?? this.manifestId,
      guestAdapters: guestAdapters ?? this.guestAdapters,
      permissions: permissions ?? this.permissions,
      guestPolicy: guestPolicy ?? this.guestPolicy,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'id': id,
      'name': name,
      'version': version,
      'author': author,
      'description': description,
      'type': type,
      'isEnabled': isEnabled,
      'installTime': installTime.toIso8601String(),
      'supportedSources': supportedSources.map((s) => s.toJson()).toList(),
      'filePath': filePath,
      if (updateUrl != null) 'updateUrl': updateUrl,
      'format': format,
      if (manifestId != null) 'manifestId': manifestId,
      'guestAdapters': guestAdapters.map((g) => g.toJson()).toList(),
      'permissions': permissions.map((p) => p.toJson()).toList(),
      if (guestPolicy != null) 'guestPolicy': guestPolicy!.toJson(),
    };
  }

  factory PluginInfo.fromJson(Map<String, dynamic> json) {
    return PluginInfo(
      id: json['id'] as String,
      name: json['name'] as String,
      version: json['version'] as String,
      author: json['author'] as String,
      description: json['description'] as String? ?? '',
      type: json['type'] as String? ?? 'cr',
      isEnabled: json['isEnabled'] as bool? ?? true,
      installTime: DateTime.parse(json['installTime'] as String),
      supportedSources: (json['supportedSources'] as List<dynamic>?)
              ?.map((e) => PluginSource.fromJson(e as Map<String, dynamic>))
              .toList() ??
          [],
      filePath: json['filePath'] as String?,
      updateUrl: json['updateUrl'] as String?,
      format: json['format'] as String? ?? PluginFormat.v1,
      manifestId: json['manifestId'] as String?,
      guestAdapters: (json['guestAdapters'] as List<dynamic>?)
              ?.whereType<Map>()
              .map((e) => V2GuestAdapter.fromJson(Map<String, dynamic>.from(e)))
              .toList() ??
          [],
      permissions: (json['permissions'] as List<dynamic>?)
              ?.whereType<Map>()
              .map((e) => V2Permission.fromJson(Map<String, dynamic>.from(e)))
              .toList() ??
          [],
      guestPolicy: json['guestPolicy'] is Map
          ? V2GuestPolicy.fromJson(Map<String, dynamic>.from(json['guestPolicy']))
          : null,
    );
  }
}
