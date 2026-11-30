import 'dart:convert';

import '../../domain/v2/v2_models.dart';
import 'js_literal_parser.dart';

/// 静态读取 v2 插件制品：只解析 `exports.manifest`，不执行插件业务代码。
///
/// 与 CeruMusic v2 的 `readPluginArtifact()` 语义一致：
/// install 阶段先读声明、校验 `manifestVersion === 2`，确认通过后才把代码
/// 交给隔离运行时。这样恶意/损坏的插件不会在安装阶段污染宿主。
class PluginArtifactReader {
  /// 从完整 JS 源码里截取 `exports.manifest = { ... }` 的对象字面量文本。
  ///
  /// 使用大括号配平，同时跳过字符串与注释，避免 manifest 里出现
  /// `reason: "含 } 的说明"` 这类内容时提前截断。
  static String? extractManifestLiteral(String code) {
    final patterns = <RegExp>[
      RegExp(r'\bexports\s*\.\s*manifest\s*=\s*\{'),
      RegExp(r'\bmodule\s*\.\s*exports\s*\.\s*manifest\s*=\s*\{'),
    ];
    for (final pattern in patterns) {
      final match = pattern.firstMatch(code);
      if (match == null) continue;
      final braceStart = match.end - 1;
      final braceEnd = _findMatchingBrace(code, braceStart);
      if (braceEnd == -1) {
        throw const FormatException('exports.manifest 大括号未闭合');
      }
      return code.substring(braceStart, braceEnd + 1);
    }
    return null;
  }

  static int _findMatchingBrace(String code, int start) {
    var depth = 0;
    var i = start;
    while (i < code.length) {
      final c = code.codeUnitAt(i);
      // 字符串
      if (c == 0x22 || c == 0x27 || c == 0x60) {
        i = _skipString(code, i, c);
        continue;
      }
      // 注释
      if (c == 0x2F && i + 1 < code.length) {
        final next = code.codeUnitAt(i + 1);
        if (next == 0x2F) {
          i += 2;
          while (i < code.length && code.codeUnitAt(i) != 0x0A) {
            i++;
          }
          continue;
        }
        if (next == 0x2A) {
          i += 2;
          while (i + 1 < code.length &&
              !(code.codeUnitAt(i) == 0x2A && code.codeUnitAt(i + 1) == 0x2F)) {
            i++;
          }
          i = (i + 1 < code.length) ? i + 2 : code.length;
          continue;
        }
      }
      if (c == 0x7B) {
        // {
        depth++;
      } else if (c == 0x7D) {
        // }
        depth--;
        if (depth == 0) return i;
      }
      i++;
    }
    return -1;
  }

  static int _skipString(String code, int start, int quote) {
    var i = start + 1;
    while (i < code.length) {
      final c = code.codeUnitAt(i);
      if (c == 0x5C) {
        // \
        i += 2;
        continue;
      }
      if (c == quote) return i + 1;
      i++;
    }
    return code.length;
  }

  /// 尝试把 [code] 当作 v2 制品读取。
  ///
  /// 返回 `null` 表示这不是 v2 制品（可能是 v1 澜音插件或裸 LX 脚本），
  /// 由调用方决定走旧路径还是拒绝导入。
  /// 静态读取 `exports.resources.<entry>` 里的 JSON schema（设置抽屉表单）。
  /// 即使插件激活失败也能拿到，方便用户先配置再重试。
  static Map<String, dynamic>? readSchemaResource(String code, String entry) {
    final match = RegExp(r'\bexports\s*\.\s*resources\s*=\s*\{').firstMatch(code);
    if (match == null) return null;
    final braceStart = match.end - 1;
    final braceEnd = _findMatchingBrace(code, braceStart);
    if (braceEnd == -1) return null;
    try {
      final resources = JsLiteralParser.parseObject(
          code.substring(braceStart, braceEnd + 1));
      final value = resources[entry];
      if (value is Map) {
        final inner = value['value'];
        if (inner is Map) return Map<String, dynamic>.from(inner);
        return Map<String, dynamic>.from(value);
      }
    } catch (_) {}
    return null;
  }

  /// 安全探测：非 v2（包括 v3）返回 null，不抛异常。
  /// 供安装入口分流使用；明确要求 v2 请用 [readRequired]。
  static V2Artifact? tryRead(String code) {
    try {
      final literal = extractManifestLiteral(code);
      if (literal == null) return null;
      final json = JsLiteralParser.parseObject(literal);
      final manifest = V2Manifest.fromJson(json);
      if (!manifest.isValidV2) return null;
      return V2Artifact(manifest: manifest, code: code);
    } catch (_) {
      return null;
    }
  }

  /// 明确要求 v2 制品，失败时抛出可读错误。
  static V2Artifact readRequired(String code) {
    final literal = extractManifestLiteral(code);
    if (literal == null) {
      throw const FormatException('不是 v2 插件（缺少 exports.manifest 声明）');
    }
    final json = JsLiteralParser.parseObject(literal);
    final manifest = V2Manifest.fromJson(json);
    if (!manifest.isValidV2) {
      throw const FormatException('插件 manifest 无效：manifestVersion 必须为 2 且 id 非空');
    }
    return V2Artifact(manifest: manifest, code: code);
  }

  /// 判断源码是否看起来是裸 LX 脚本（用于给出精准的拒绝提示）。
  static bool looksLikeLxScript(String code) {
    final lower = code.toLowerCase();
    return lower.contains('globalthis.lx') ||
        lower.contains('lx.on(') ||
        lower.contains('lx.send(') ||
        (lower.contains('event_names') && lower.contains('musicurl'));
  }

  /// 判断源码是否是 v1 澜音插件（`module.exports = { pluginInfo, sources, musicUrl }`）。
  static bool looksLikeV1Plugin(String code) {
    return code.contains('module.exports') &&
        (code.contains('pluginInfo') ||
            code.contains('musicUrl') ||
            code.contains('@name'));
  }

  /// 把 manifest 序列化为稳定 JSON（供持久化/比对），键顺序固定。
  static String manifestToJson(V2Manifest manifest) => jsonEncode({
        'manifestVersion': manifest.manifestVersion,
        'id': manifest.id,
        'name': manifest.name,
        'version': manifest.version,
        'description': manifest.description,
        'author': manifest.author,
        'homepage': manifest.homepage,
        'engines': {
          'hostApi': manifest.engines?.hostApi ?? '',
          'logicRuntime': manifest.engines?.logicRuntime ?? '',
          if (manifest.engines?.uiSchema != null)
            'uiSchema': manifest.engines!.uiSchema,
        },
        'config': manifest.config,
        'settingsPages': manifest.contributes.settingsPages
            .map((p) => {'id': p.id, 'title': p.title, 'view': p.view})
            .toList(),
        'modules': {
          if (manifest.modules.logic?.entry != null)
            'logic': {'entry': manifest.modules.logic!.entry},
          if (manifest.modules.share != null)
            'share': {
              'entry': manifest.modules.share!.entry,
              'guestAdapterId': manifest.modules.share!.guestAdapterId,
              'guestGlobals': manifest.modules.share!.guestGlobals,
            },
          'surfaces': manifest.modules.surfaces
              .map((s) => s.toJson())
              .where((s) => s.isNotEmpty)
              .toList(),
        },
        'contributes': manifest.contributes.toJson(),
        'permissions': manifest.permissions
            .map((p) => {
                  'key': p.key,
                  'name': p.name,
                  'reason': p.reason,
                  'optional': p.optional,
                })
            .toList(),
        'guestPolicy': manifest.guestPolicy.toJson(),
      });
}
