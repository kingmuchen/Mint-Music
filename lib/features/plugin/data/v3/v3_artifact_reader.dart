import '../../domain/v3/v3_models.dart';
import '../v2/js_literal_parser.dart';
import '../v2/plugin_artifact_reader.dart';

/// 静态读取 CeruMusic v3 插件制品。
///
/// 对齐 CeruMusic `sniffManifestVersion()` / `readArtifact()`：
/// - 成品可能是 `exports.manifest = {...}`，也可能是 `/* @ceru-plugin-v2 … */`
///   静态头容器（容器名仍是 v2，运行时版本看 `manifestVersion`）；
/// - 版本只取清单对象**顶层**的字面量属性，嵌套配置里的同名字段不参与判定，
///   不要求整个清单可由 Dart 解析。
class V3ArtifactReader {
  static const String _staticStart = '/* @ceru-plugin-v2\n';
  static const String _staticEnd = '\n@end-ceru-plugin */';

  static String _normalize(String code) {
    final withoutBom = code.startsWith('\uFEFF') ? code.substring(1) : code;
    return withoutBom.replaceAll('\r\n', '\n');
  }

  /// 提取清单文本，支持静态头与 `exports.manifest` 两种容器。
  static String? extractManifestLiteral(String code) {
    final normalized = _normalize(code);
    if (normalized.startsWith(_staticStart)) {
      final end = normalized.indexOf(_staticEnd, _staticStart.length);
      if (end < 0) {
        throw const FormatException('插件静态头缺少 @end-ceru-plugin 边界');
      }
      return normalized.substring(_staticStart.length, end);
    }
    return PluginArtifactReader.extractManifestLiteral(normalized);
  }

  /// 嗅探制品版本；重复声明或无法识别时返回 null。
  /// 与 CeruMusic 一致，只接受字面量版本值，不执行插件代码。
  static int? sniffManifestVersion(String code) {
    try {
      final literal = extractManifestLiteral(code);
      if (literal == null) return null;
      final normalized = _normalize(code);
      if (normalized.startsWith(_staticStart)) {
        // 静态头是 CeruMusic 写入的严格 JSON，直接读取顶层属性。
        final json = JsLiteralParser.parseObject(literal);
        final version = (json['manifestVersion'] as num?)?.toInt();
        return version == 2 || version == 3 ? version : null;
      }
      final version = _scanTopLevelVersion(literal);
      return version == 2 || version == 3 ? version : null;
    } catch (_) {
      return null;
    }
  }

  /// 只扫描清单对象顶层的 `manifestVersion` 字面量，忽略嵌套同名字段。
  static int? _scanTopLevelVersion(String literal) {
    final text = _blankStringsAndComments(literal);
    var depth = 0;
    var i = 0;
    int? found;
    while (i < text.length) {
      final c = text.codeUnitAt(i);
      if (c == 0x7B) {
        depth++;
        i++;
        continue;
      }
      if (c == 0x7D) {
        depth--;
        i++;
        continue;
      }
      if (depth == 1 && _isIdentStart(c)) {
        final start = i;
        while (i < text.length && _isIdentPart(text.codeUnitAt(i))) i++;
        if (text.substring(start, i) == 'manifestVersion') {
          var j = i;
          while (j < text.length && _isSpace(text.codeUnitAt(j))) j++;
          if (j < text.length && text.codeUnitAt(j) == 0x3A) {
            j++;
            while (j < text.length && _isSpace(text.codeUnitAt(j))) j++;
            final numberStart = j;
            while (j < text.length && _isDigit(text.codeUnitAt(j))) j++;
            final value = int.tryParse(text.substring(numberStart, j));
            if (value != null) {
              // 与 CeruMusic 的 astObject().get() 一致：顶层重复声明视为无效。
              if (found != null) return null;
              found = value;
            }
          }
        }
        continue;
      }
      i++;
    }
    return found;
  }

  static bool _isIdentStart(int c) =>
      (c >= 0x41 && c <= 0x5A) ||
      (c >= 0x61 && c <= 0x7A) ||
      c == 0x5F ||
      c == 0x24;
  static bool _isIdentPart(int c) => _isIdentStart(c) || _isDigit(c);
  static bool _isDigit(int c) => c >= 0x30 && c <= 0x39;
  static bool _isSpace(int c) =>
      c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

  /// 将字符串与注释替换为等长空白，保留结构用于定位顶层属性。
  static String _blankStringsAndComments(String text) {
    final buffer = StringBuffer();
    var i = 0;
    while (i < text.length) {
      final c = text.codeUnitAt(i);
      if (c == 0x22 || c == 0x27 || c == 0x60) {
        final quote = c;
        buffer.write(' ');
        i++;
        while (i < text.length && text.codeUnitAt(i) != quote) {
          if (text.codeUnitAt(i) == 0x5C && i + 1 < text.length) {
            buffer.write('  ');
            i += 2;
          } else {
            buffer.write(text.codeUnitAt(i) == 0x0A ? '\n' : ' ');
            i++;
          }
        }
        if (i < text.length) {
          buffer.write(' ');
          i++;
        }
        continue;
      }
      if (c == 0x2F && i + 1 < text.length) {
        final next = text.codeUnitAt(i + 1);
        if (next == 0x2F) {
          while (i < text.length && text.codeUnitAt(i) != 0x0A) {
            buffer.write(' ');
            i++;
          }
          continue;
        }
        if (next == 0x2A) {
          buffer.write('  ');
          i += 2;
          while (i + 1 < text.length &&
              !(text.codeUnitAt(i) == 0x2A && text.codeUnitAt(i + 1) == 0x2F)) {
            buffer.write(text.codeUnitAt(i) == 0x0A ? '\n' : ' ');
            i++;
          }
          if (i + 1 < text.length) {
            buffer.write('  ');
            i += 2;
          }
          continue;
        }
      }
      buffer.write(String.fromCharCode(c));
      i++;
    }
    return buffer.toString();
  }

  static V3Artifact? tryRead(String code) {
    try {
      final literal = extractManifestLiteral(code);
      if (literal == null) return null;
      final json = JsLiteralParser.parseObject(literal);
      final manifest = V3Manifest.fromJson(json);
      if (!manifest.isValidV3) return null;
      return V3Artifact(manifest: manifest, code: code);
    } catch (_) {
      return null;
    }
  }

  static V3Artifact readRequired(String code) {
    final literal = extractManifestLiteral(code);
    if (literal == null) {
      throw const FormatException('不是 CeruMusic 插件（缺少 manifest 声明）');
    }
    final json = JsLiteralParser.parseObject(literal);
    final manifest = V3Manifest.fromJson(json);
    if (!manifest.isValidV3) {
      throw const FormatException('插件 manifest 无效：manifestVersion 必须为 3 且 id 非空');
    }
    return V3Artifact(manifest: manifest, code: code);
  }

  /// 注入 JS ctx 用的稳定清单序列化。
  static Map<String, dynamic> manifestToJson(V3Manifest manifest) =>
      Map<String, dynamic>.from(manifest.raw);
}
