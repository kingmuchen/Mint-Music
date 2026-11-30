/// v2 插件系统的数据模型。
///
/// 这些模型只描述插件的“静态声明”与“标准数据”，与 CeruMusic v2
/// (`@shiqianjiang/ceru-plugin-core` / `ceru-plugin-sdk`) 的 manifest、
/// provider 协议一一对应。文件故意不依赖 freezed，以便与项目里既有的
/// `plugin_types.dart` 风格保持一致，也避免为纯数据结构跑代码生成。

class V2EngineSpec {
  final String hostApi;
  final String logicRuntime;
  final String? uiSchema;

  const V2EngineSpec({
    required this.hostApi,
    required this.logicRuntime,
    this.uiSchema,
  });

  factory V2EngineSpec.fromJson(Map<String, dynamic> json) => V2EngineSpec(
        hostApi: json['hostApi']?.toString() ?? '',
        logicRuntime: json['logicRuntime']?.toString() ?? '',
        uiSchema: json['uiSchema']?.toString(),
      );
}

class V2ProviderContribution {
  final String id;
  final String name;
  final List<String> qualities;
  final List<String> protocols;
  final Map<String, dynamic>? icon;

  const V2ProviderContribution({
    required this.id,
    required this.name,
    this.qualities = const [],
    this.protocols = const [],
    this.icon,
  });

  bool supportsProtocol(String protocol) => protocols.contains(protocol);

  factory V2ProviderContribution.fromJson(Map<String, dynamic> json) =>
      V2ProviderContribution(
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? json['id']?.toString() ?? '',
        qualities: (json['qualities'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        protocols: (json['protocols'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        icon: json['icon'] is Map ? Map<String, dynamic>.from(json['icon']) : null,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'qualities': qualities,
        'protocols': protocols,
        if (icon != null) 'icon': icon,
      };
}

class V2Badge {
  final String label;
  final String? backgroundColor;
  final String? textColor;

  const V2Badge({required this.label, this.backgroundColor, this.textColor});

  factory V2Badge.fromJson(Map<String, dynamic> json) => V2Badge(
        label: json['label']?.toString() ?? '',
        backgroundColor: json['backgroundColor']?.toString(),
        textColor: json['textColor']?.toString(),
      );
}

/// `contributes.guestAdapters` 的一项：兼容环境适配器（LX 兼容层的核心声明）。
class V2GuestAdapter {
  final String id;
  final String title;
  final String format;
  final V2Badge? badge;
  final List<String> extensions;
  final String compatibilityProfile;
  final String bootstrap;
  final String runtime;
  final List<String> projectableProtocols;

  const V2GuestAdapter({
    required this.id,
    required this.title,
    required this.format,
    this.badge,
    this.extensions = const ['js'],
    required this.compatibilityProfile,
    required this.bootstrap,
    required this.runtime,
    this.projectableProtocols = const [],
  });

  factory V2GuestAdapter.fromJson(Map<String, dynamic> json) => V2GuestAdapter(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? json['id']?.toString() ?? '',
        format: json['format']?.toString() ?? '',
        badge: json['badge'] is Map
            ? V2Badge.fromJson(Map<String, dynamic>.from(json['badge']))
            : null,
        extensions: (json['extensions'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const ['js'],
        compatibilityProfile: json['compatibilityProfile']?.toString() ?? '',
        bootstrap: json['bootstrap']?.toString() ?? '',
        runtime: json['runtime']?.toString() ?? 'ceru-js@1',
        projectableProtocols: (json['projectableProtocols'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'format': format,
        if (badge != null)
          'badge': {
            'label': badge!.label,
            if (badge!.backgroundColor != null)
              'backgroundColor': badge!.backgroundColor,
            if (badge!.textColor != null) 'textColor': badge!.textColor,
          },
        'extensions': extensions,
        'compatibilityProfile': compatibilityProfile,
        'bootstrap': bootstrap,
        'runtime': runtime,
        'projectableProtocols': projectableProtocols,
      };
}

class V2Permission {
  final String key;
  final String name;
  final String reason;
  final bool optional;

  const V2Permission({
    required this.key,
    required this.name,
    required this.reason,
    this.optional = false,
  });

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'reason': reason,
        'optional': optional,
      };

  factory V2Permission.fromJson(Map<String, dynamic> json) => V2Permission(
        key: json['key']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        reason: json['reason']?.toString() ?? '',
        optional: json['optional'] == true,
      );
}

class V2GuestPolicy {
  final int maxDepth;
  final List<String> allowedCapabilities;
  final String networkScopeMode;
  final bool allowNativeCode;
  final bool allowRemoteCodeExecution;

  const V2GuestPolicy({
    this.maxDepth = 1,
    this.allowedCapabilities = const [],
    this.networkScopeMode = 'per-guest-user-approved',
    this.allowNativeCode = false,
    this.allowRemoteCodeExecution = false,
  });

  factory V2GuestPolicy.fromJson(Map<String, dynamic> json) => V2GuestPolicy(
        maxDepth: (json['maxDepth'] as num?)?.toInt() ?? 1,
        allowedCapabilities: (json['allowedCapabilities'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        networkScopeMode:
            json['networkScopeMode']?.toString() ?? 'per-guest-user-approved',
        allowNativeCode: json['allowNativeCode'] == true,
        allowRemoteCodeExecution: json['allowRemoteCodeExecution'] == true,
      );

  Map<String, dynamic> toJson() => {
        'maxDepth': maxDepth,
        'allowedCapabilities': allowedCapabilities,
        'networkScopeMode': networkScopeMode,
        'allowNativeCode': allowNativeCode,
        'allowRemoteCodeExecution': allowRemoteCodeExecution,
      };
}

class V2ModuleDeclaration {
  final String? entry;
  final List<String> activation;
  final List<String> configKeys;
  final String? guestAdapterId;
  final List<String> guestGlobals;
  final String? kind;
  final String? id;
  final String? title;
  final Map<String, dynamic>? presentation;
  final Map<String, dynamic>? lifecycle;

  const V2ModuleDeclaration({
    this.entry,
    this.activation = const [],
    this.configKeys = const [],
    this.guestAdapterId,
    this.guestGlobals = const [],
    this.kind,
    this.id,
    this.title,
    this.presentation,
    this.lifecycle,
  });

  factory V2ModuleDeclaration.fromJson(Map<String, dynamic> json) =>
      V2ModuleDeclaration(
        entry: json['entry']?.toString(),
        activation: (json['activation'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        configKeys: (json['configKeys'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        guestAdapterId: json['guestAdapterId']?.toString(),
        guestGlobals: (json['guestGlobals'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        kind: json['kind']?.toString(),
        id: json['id']?.toString(),
        title: json['title']?.toString(),
        presentation: json['presentation'] is Map
            ? Map<String, dynamic>.from(json['presentation'])
            : null,
        lifecycle: json['lifecycle'] is Map
            ? Map<String, dynamic>.from(json['lifecycle'])
            : null,
      );

  Map<String, dynamic> toJson() => {
        if (entry != null) 'entry': entry,
        if (id != null) 'id': id,
        if (kind != null) 'kind': kind,
        if (title != null) 'title': title,
        if (presentation != null) 'presentation': presentation,
        if (lifecycle != null) 'lifecycle': lifecycle,
      };
}

class V2Modules {
  final V2ModuleDeclaration? logic;
  final V2ModuleDeclaration? share;
  final List<V2ModuleDeclaration> surfaces;

  const V2Modules({this.logic, this.share, this.surfaces = const []});

  factory V2Modules.fromJson(Map<String, dynamic> json) => V2Modules(
        logic: json['logic'] is Map
            ? V2ModuleDeclaration.fromJson(Map<String, dynamic>.from(json['logic']))
            : null,
        share: json['share'] is Map
            ? V2ModuleDeclaration.fromJson(Map<String, dynamic>.from(json['share']))
            : null,
        surfaces: (json['surfaces'] as List?)
                ?.whereType<Map>()
                .map((e) => V2ModuleDeclaration.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
      );
}

class V2SettingsPage {
  final String id;
  final String title;
  final String view;

  const V2SettingsPage({
    required this.id,
    required this.title,
    required this.view,
  });

  factory V2SettingsPage.fromJson(Map<String, dynamic> json) => V2SettingsPage(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? json['id']?.toString() ?? '',
        view: json['view']?.toString() ?? '',
      );
}

/// `contributes.playlistSections` 的一项：CeruMusic 在「我的歌单」页挂载的插件区块。
/// B站插件的 `B站收藏夹`、网易云账号插件的 `网易云歌单` 都通过它声明。
class V2PlaylistSectionContribution {
  final String id;
  final String title;
  final String view;
  final int order;

  const V2PlaylistSectionContribution({
    required this.id,
    required this.title,
    required this.view,
    this.order = 0,
  });

  factory V2PlaylistSectionContribution.fromJson(Map<String, dynamic> json) =>
      V2PlaylistSectionContribution(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? json['id']?.toString() ?? '',
        view: json['view']?.toString() ?? '',
        order: (json['order'] as num?)?.toInt() ?? 0,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'view': view,
        'order': order,
      };
}

/// `contributes.accountItems` 的一项：插件自管的账号入口。
class V2AccountItemContribution {
  final String id;
  final String title;
  final String view;
  final String action;
  final String? logoutAction;

  const V2AccountItemContribution({
    required this.id,
    required this.title,
    required this.view,
    required this.action,
    this.logoutAction,
  });

  factory V2AccountItemContribution.fromJson(Map<String, dynamic> json) =>
      V2AccountItemContribution(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? json['id']?.toString() ?? '',
        view: json['view']?.toString() ?? '',
        action: json['action']?.toString() ?? '',
        logoutAction: json['logoutAction']?.toString(),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'view': view,
        'action': action,
        if (logoutAction != null) 'logoutAction': logoutAction,
      };
}

class V2Command {
  final String id;
  final String title;
  final String action;
  final String? view;

  const V2Command({
    required this.id,
    required this.title,
    required this.action,
    this.view,
  });

  factory V2Command.fromJson(Map<String, dynamic> json) => V2Command(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? '',
        action: json['action']?.toString() ?? '',
        view: json['view']?.toString(),
      );
}

/// `contributes.playlistImporters` 的一项，供宿主在 `ui.playlistImport.open`
/// 未指定 importerId 时列出可选导入来源。
class V2PlaylistImporter {
  final String id;
  final String title;
  final String? description;
  final String? placeholder;
  final String? initialValue;
  final String? providerId;

  const V2PlaylistImporter({
    required this.id,
    required this.title,
    this.description,
    this.placeholder,
    this.initialValue,
    this.providerId,
  });

  factory V2PlaylistImporter.fromJson(Map<String, dynamic> json) =>
      V2PlaylistImporter(
        id: json['id']?.toString() ?? '',
        title: json['title']?.toString() ?? json['id']?.toString() ?? '',
        description: json['description']?.toString(),
        placeholder: json['placeholder']?.toString(),
        initialValue: json['initialValue']?.toString(),
        providerId: json['providerId']?.toString(),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        if (description != null) 'description': description,
        if (placeholder != null) 'placeholder': placeholder,
        if (initialValue != null) 'initialValue': initialValue,
        if (providerId != null) 'providerId': providerId,
      };
}

/// `contributes.menus` 的一项。CeruMusic 用 `slot` 把插件入口挂到宿主 UI，
/// 例如 `slot: playlist.import` 会在「我的歌单 → 导入」弹窗里追加一个选项。
class V2MenuContribution {
  final String id;
  final String slot;
  final String title;
  final String? description;
  final String commandId;
  final Map<String, dynamic>? icon;
  final Map<String, dynamic>? when;

  const V2MenuContribution({
    required this.id,
    required this.slot,
    required this.title,
    required this.commandId,
    this.description,
    this.icon,
    this.when,
  });

  factory V2MenuContribution.fromJson(Map<String, dynamic> json) =>
      V2MenuContribution(
        id: json['id']?.toString() ?? '',
        slot: json['slot']?.toString() ?? '',
        title: json['title']?.toString() ?? '',
        description: json['description']?.toString(),
        commandId: json['commandId']?.toString() ?? '',
        icon: json['icon'] is Map
            ? Map<String, dynamic>.from(json['icon'])
            : null,
        when: json['when'] is Map
            ? Map<String, dynamic>.from(json['when'])
            : null,
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'slot': slot,
        'title': title,
        if (description != null) 'description': description,
        'commandId': commandId,
        if (icon != null) 'icon': icon,
        if (when != null) 'when': when,
      };
}

class V2Contributes {
  final List<V2ProviderContribution> providers;
  final List<V2GuestAdapter> guestAdapters;
  final List<V2SettingsPage> settingsPages;
  final List<V2Command> commands;
  final List<V2MenuContribution> menus;
  final List<V2PlaylistImporter> playlistImporters;
  final List<V2AccountItemContribution> accountItems;
  final List<V2PlaylistSectionContribution> playlistSections;

  const V2Contributes({
    this.providers = const [],
    this.guestAdapters = const [],
    this.settingsPages = const [],
    this.commands = const [],
    this.menus = const [],
    this.playlistImporters = const [],
    this.accountItems = const [],
    this.playlistSections = const [],
  });

  bool get isCompatEnvironment => guestAdapters.isNotEmpty;

  factory V2Contributes.fromJson(Map<String, dynamic> json) => V2Contributes(
        providers: (json['providers'] as List?)
                ?.whereType<Map>()
                .map((e) =>
                    V2ProviderContribution.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        guestAdapters: (json['guestAdapters'] as List?)
                ?.whereType<Map>()
                .map((e) => V2GuestAdapter.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        settingsPages: (json['settingsPages'] as List?)
                ?.whereType<Map>()
                .map((e) => V2SettingsPage.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        commands: (json['commands'] as List?)
                ?.whereType<Map>()
                .map((e) => V2Command.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        menus: (json['menus'] as List?)
                ?.whereType<Map>()
                .map((e) => V2MenuContribution.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        playlistImporters: (json['playlistImporters'] as List?)
                ?.whereType<Map>()
                .map((e) =>
                    V2PlaylistImporter.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        accountItems: (json['accountItems'] as List?)
                ?.whereType<Map>()
                .map((e) => V2AccountItemContribution.fromJson(
                    Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        playlistSections: (json['playlistSections'] as List?)
                ?.whereType<Map>()
                .map((e) => V2PlaylistSectionContribution.fromJson(
                    Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
      );

  Map<String, dynamic> toJson() => {
        'providers': providers.map((p) => p.toJson()).toList(),
        'guestAdapters': guestAdapters.map((g) => g.toJson()).toList(),
        'settingsPages': settingsPages
            .map((p) => {'id': p.id, 'title': p.title, 'view': p.view})
            .toList(),
        'commands': commands
            .map((c) => {
                  'id': c.id,
                  'title': c.title,
                  'action': c.action,
                  if (c.view != null) 'view': c.view,
                })
            .toList(),
        'menus': menus.map((m) => m.toJson()).toList(),
        'playlistImporters':
            playlistImporters.map((i) => i.toJson()).toList(),
        'accountItems': accountItems.map((i) => i.toJson()).toList(),
        'playlistSections': playlistSections.map((i) => i.toJson()).toList(),
      };
}

class V2Manifest {
  final int manifestVersion;
  final String id;
  final String name;
  final String version;
  final String? description;
  final String? author;
  final String? homepage;
  final V2EngineSpec? engines;

  /// v2 manifest.config：作者提供的静态默认配置（如 apiOrigin / serverUrl）。
  /// ctx.config.get() 需要把它与用户保存的配置合并后交给插件。
  final Map<String, dynamic> config;
  final V2Modules modules;
  final V2Contributes contributes;
  final List<V2Permission> permissions;
  final V2GuestPolicy guestPolicy;

  const V2Manifest({
    required this.manifestVersion,
    required this.id,
    required this.name,
    required this.version,
    this.description,
    this.author,
    this.homepage,
    this.engines,
    this.config = const <String, dynamic>{},
    this.modules = const V2Modules(),
    this.contributes = const V2Contributes(),
    this.permissions = const [],
    this.guestPolicy = const V2GuestPolicy(),
  });

  bool get isValidV2 => manifestVersion == 2 && id.isNotEmpty;

  factory V2Manifest.fromJson(Map<String, dynamic> json) => V2Manifest(
        manifestVersion: (json['manifestVersion'] as num?)?.toInt() ?? 0,
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        version: json['version']?.toString() ?? '0.0.0',
        description: json['description']?.toString(),
        author: json['author']?.toString(),
        homepage: json['homepage']?.toString(),
        engines: json['engines'] is Map
            ? V2EngineSpec.fromJson(Map<String, dynamic>.from(json['engines']))
            : null,
        config: json['config'] is Map
            ? Map<String, dynamic>.from(json['config'])
            : const <String, dynamic>{},
        modules: json['modules'] is Map
            ? V2Modules.fromJson(Map<String, dynamic>.from(json['modules']))
            : const V2Modules(),
        contributes: json['contributes'] is Map
            ? V2Contributes.fromJson(
                Map<String, dynamic>.from(json['contributes']))
            : const V2Contributes(),
        permissions: (json['permissions'] as List?)
                ?.whereType<Map>()
                .map((e) =>
                    V2Permission.fromJson(Map<String, dynamic>.from(e)))
                .toList() ??
            const [],
        guestPolicy: json['guestPolicy'] is Map
            ? V2GuestPolicy.fromJson(
                Map<String, dynamic>.from(json['guestPolicy']))
            : const V2GuestPolicy(),
      );
}

/// 静态解析得到的 v2 插件制品（只含声明，不含执行结果）。
class V2Artifact {
  final V2Manifest manifest;
  final String code;

  const V2Artifact({required this.manifest, required this.code});
}

/// v2 标准资源引用。宿主与插件之间只传这个引用，不传私有数据给第三方插件。
class TrackRef {
  final String providerId;
  final String kind;
  final String id;
  final String? pluginId;
  final String? scope;
  final String? connectionId;
  final Map<String, dynamic>? data;

  const TrackRef({
    required this.providerId,
    required this.kind,
    required this.id,
    this.pluginId,
    this.scope,
    this.connectionId,
    this.data,
  });

  bool get isProviderScope => scope == 'provider';

  factory TrackRef.fromJson(Map<String, dynamic> json) => TrackRef(
        providerId: json['providerId']?.toString() ?? '',
        kind: json['kind']?.toString() ?? 'track',
        id: json['id']?.toString() ?? '',
        pluginId: json['pluginId']?.toString(),
        scope: json['scope']?.toString(),
        connectionId: json['connectionId']?.toString(),
        data: json['data'] is Map ? Map<String, dynamic>.from(json['data']) : null,
      );

  Map<String, dynamic> toJson() => {
        'providerId': providerId,
        'kind': kind,
        'id': id,
        if (pluginId != null) 'pluginId': pluginId,
        if (scope != null) 'scope': scope,
        if (connectionId != null) 'connectionId': connectionId,
        if (data != null) 'data': data,
      };
}

class V2Page<T> {
  final List<dynamic> items;
  final String? nextCursor;
  final int? totalEstimate;

  const V2Page({
    required this.items,
    this.nextCursor,
    this.totalEstimate,
  });

  factory V2Page.fromJson(Map<String, dynamic> json) => V2Page(
        items: (json['items'] as List?) ?? const [],
        nextCursor: json['nextCursor']?.toString(),
        totalEstimate: (json['totalEstimate'] as num?)?.toInt(),
      );
}

class V2ResolveResult {
  final bool ok;
  final String? url;
  final Map<String, String> headers;
  final int? expiresAt;
  final Map<String, dynamic>? error;

  const V2ResolveResult({
    required this.ok,
    this.url,
    this.headers = const {},
    this.expiresAt,
    this.error,
  });

  factory V2ResolveResult.fromJson(Map<String, dynamic> json) => V2ResolveResult(
        ok: json['ok'] == true,
        url: json['url']?.toString(),
        headers: (json['requestHeaders'] as Map?)
                ?.map((k, v) => MapEntry(k.toString(), v.toString())) ??
            const {},
        expiresAt: (json['expiresAt'] as num?)?.toInt(),
        error: json['error'] is Map
            ? Map<String, dynamic>.from(json['error'])
            : null,
      );
}

enum GuestState { ready, stopped, error }

class ProviderDescriptor {
  final String id;
  final String name;
  final List<String> qualities;
  final List<String> protocols;

  const ProviderDescriptor({
    required this.id,
    required this.name,
    this.qualities = const [],
    this.protocols = const [],
  });

  bool supportsProtocol(String protocol) => protocols.contains(protocol);

  factory ProviderDescriptor.fromJson(Map<String, dynamic> json) =>
      ProviderDescriptor(
        id: json['id']?.toString() ?? '',
        name: json['name']?.toString() ?? json['id']?.toString() ?? '',
        qualities: (json['qualities'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
        protocols: (json['protocols'] as List?)
                ?.map((e) => e.toString())
                .toList() ??
            const [],
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'qualities': qualities,
        'protocols': protocols,
      };
}

/// Guest（兼容环境中导入的 LX 音源）的元信息。
class GuestInfo {
  final String id;
  final String adapterId;
  final String name;
  final String version;
  final String? author;
  final GuestState state;
  final bool selected;
  final List<ProviderDescriptor> providers;
  final String? error;

  const GuestInfo({
    required this.id,
    required this.adapterId,
    required this.name,
    required this.version,
    this.author,
    this.state = GuestState.stopped,
    this.selected = false,
    this.providers = const [],
    this.error,
  });

  factory GuestInfo.fromJson(Map<String, dynamic> json) {
    final rawState = json['state']?.toString();
    return GuestInfo(
      id: json['id']?.toString() ?? '',
      adapterId: json['adapterId']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      version: json['version']?.toString() ?? '',
      author: json['author']?.toString(),
      state: rawState == 'ready'
          ? GuestState.ready
          : rawState == 'error'
              ? GuestState.error
              : GuestState.stopped,
      selected: json['selected'] == true,
      providers: (json['providers'] as List?)
              ?.whereType<Map>()
              .map((e) =>
                  ProviderDescriptor.fromJson(Map<String, dynamic>.from(e)))
              .toList() ??
          const [],
      error: json['error']?.toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'adapterId': adapterId,
        'name': name,
        'version': version,
        if (author != null) 'author': author,
        'state': state.name,
        'selected': selected,
        'providers': providers.map((p) => p.toJson()).toList(),
        if (error != null) 'error': error,
      };
}

/// 插件权限的授予状态。
class PluginPermissionState {
  final String key;
  final String name;
  final bool granted;

  const PluginPermissionState({
    required this.key,
    required this.name,
    required this.granted,
  });

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'granted': granted,
      };

  factory PluginPermissionState.fromJson(Map<String, dynamic> json) =>
      PluginPermissionState(
        key: json['key']?.toString() ?? '',
        name: json['name']?.toString() ?? '',
        granted: json['granted'] == true,
      );
}
