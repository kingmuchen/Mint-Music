import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/plugin/application/v2/v2_plugin_service.dart';
import 'package:mintmusic/features/plugin/data/v2/plugin_artifact_reader.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _samplePlugin = r'''
exports.manifest = {
  manifestVersion: 2,
  id: "ceru.demo-import",
  name: "演示歌单导入",
  version: "1.0.0",
  engines: { hostApi: "^2.0.0", logicRuntime: "ceru-js@1" },
  modules: {
    logic: { entry: "logic.main" },
    surfaces: [
      { id: "import", kind: "web", entry: "view.import", title: "导入面板",
        presentation: { kind: "modal", size: 620 } },
      { id: "account", kind: "web", entry: "ui.account", title: "账号",
        presentation: { kind: "drawer", size: 480 },
        lifecycle: { openAction: "account.open", closeAction: "account.close" } }
    ]
  },
  contributes: {
    commands: [ { id: "import.open", title: "打开", action: "import.open" } ],
    settingsPages: [ { id: "account", title: "账号", view: "account" } ],
    playlistImporters: [
      { id: "import.wy", title: "网易云音乐", placeholder: "粘贴歌单链接" }
    ],
    menus: [
      { id: "lx-file", slot: "playlist.import", title: "从洛雪歌单文件导入",
        description: "选择洛雪导出的歌单文件", commandId: "import.open",
        icon: { kind: "host", name: "import" }, when: { kinds: ["playlist"] } }
    ]
  }
};
exports.activate = function(ctx) {
  ctx.actions.register("import.open", function() { return Promise.resolve(null); });
};
''';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('静态读取 v2 manifest 中的 menus 与 surfaces', () {
    final artifact = PluginArtifactReader.readRequired(_samplePlugin);
    final manifest = artifact.manifest;
    expect(manifest.contributes.menus, hasLength(1));
    final menu = manifest.contributes.menus.single;
    expect(menu.slot, 'playlist.import');
    expect(menu.title, '从洛雪歌单文件导入');
    expect(menu.commandId, 'import.open');
    expect(menu.when?['kinds'], ['playlist']);
    final importSurface = manifest.modules.surfaces
        .where((s) => s.id == 'import')
        .single;
    expect(importSurface.title, '导入面板');
    expect(importSurface.presentation?['size'], 620);
    final accountSurface = manifest.modules.surfaces
        .where((s) => s.id == 'account')
        .single;
    expect(accountSurface.lifecycle?['openAction'], 'account.open');
    expect(manifest.contributes.settingsPages.single.view, 'account');
    expect(
      manifest.contributes.playlistImporters.single.title,
      '网易云音乐',
    );

    final json = jsonDecode(PluginArtifactReader.manifestToJson(manifest))
        as Map<String, dynamic>;
    final contributes = json['contributes'] as Map<String, dynamic>;
    expect((contributes['menus'] as List).single['slot'], 'playlist.import');
  });

  test('V2PluginService 聚合已启用插件的 playlist.import 菜单', () async {
    final dir = await Directory.systemTemp.createTemp('mint-v2-menu-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/demo.js');
    await file.writeAsString(_samplePlugin);

    final installed = [
      {
        'id': 'ceru.demo-import',
        'name': '演示歌单导入',
        'version': '1.0.0',
        'author': 'tester',
        'type': 'cr',
        'isEnabled': true,
        'installTime': DateTime.now().toIso8601String(),
        'supportedSources': <dynamic>[],
        'filePath': file.path,
        'format': 'v2',
        'manifestId': 'ceru.demo-import',
      },
      {
        'id': 'ceru.disabled-import',
        'name': '已停用插件',
        'version': '1.0.0',
        'author': 'tester',
        'type': 'cr',
        'isEnabled': false,
        'installTime': DateTime.now().toIso8601String(),
        'supportedSources': <dynamic>[],
        'filePath': file.path,
        'format': 'v2',
        'manifestId': 'ceru.demo-import',
      },
    ];
    SharedPreferences.setMockInitialValues({
      'installed_v2_plugins': jsonEncode(installed),
    });

    final service = V2PluginService();
    await service.loadPlugins();
    final menus = service.playlistImportMenus;
    expect(menus, hasLength(1));
    expect(menus.single.pluginId, 'ceru.demo-import');
    expect(menus.single.title, '从洛雪歌单文件导入');
    expect(menus.single.commandId, 'import.open');
    expect(service.hasWebSettingsSurface('ceru.demo-import'), isTrue);
  });

  test('parses B站账号设置面板声明 if present', () {
    final file = File(r'C:\Users\wujuntao\Downloads\plugin.js');
    if (!file.existsSync()) return;
    final manifest =
        PluginArtifactReader.readRequired(file.readAsStringSync()).manifest;
    expect(manifest.contributes.settingsPages.first.view, 'account');
    final account = manifest.modules.surfaces
        .where((s) => s.id == 'account')
        .single;
    expect(account.kind, 'web');
    expect(account.lifecycle?['openAction'], 'account.open');
    expect(account.lifecycle?['closeAction'], 'account.close');
  }, skip: !Platform.isWindows);

  test('parses playlist importers from 洛雪兼容环境 if present', () {
    final file = File(r'C:\Users\wujuntao\Downloads\洛雪兼容环境1.2.3 (1).js');
    if (!file.existsSync()) return;
    final manifest =
        PluginArtifactReader.readRequired(file.readAsStringSync()).manifest;
    expect(
      manifest.contributes.playlistImporters.map((i) => i.id),
      contains('import.tx'),
    );
  }, skip: !Platform.isWindows);

  test('parses the real 洛雪歌单导入 plugin if present', () {
    final file = File(r'C:\Users\wujuntao\Downloads\洛雪歌单导入.js');
    if (!file.existsSync()) return;
    final artifact = PluginArtifactReader.readRequired(file.readAsStringSync());
    expect(artifact.manifest.id, 'ceru.lx-playlist-import');
    expect(
      artifact.manifest.contributes.menus
          .where((m) => m.slot == 'playlist.import')
          .map((m) => m.title),
      contains('从洛雪歌单文件导入'),
    );
    expect(
      artifact.manifest.modules.surfaces.map((s) => s.id),
      contains('import'),
    );
  }, skip: !Platform.isWindows);
}
