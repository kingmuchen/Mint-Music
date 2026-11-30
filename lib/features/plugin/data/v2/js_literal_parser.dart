/// 一个“只读、非执行”的 JavaScript 字面量解析器。
///
/// v2 插件把声明写成顶层的 `exports.manifest = { ... }`，这是一个纯对象字面量。
/// 为了在不执行任何插件业务代码的前提下拿到 manifest，这里实现了一个最小
/// 递归下降解析器，支持：对象、数组、字符串（单/双引号 + 转义）、数字、
/// `true`/`false`/`null`/`undefined`/`void 0`、行注释与块注释、尾逗号。
///
/// 它不是通用 JS 求值器：遇到函数、模板字符串、标识符表达式会直接抛错，
/// 这恰好是我们想要的安全边界——manifest 必须是静态可解析的。
class JsLiteralParser {
  final String _src;
  int _pos = 0;

  JsLiteralParser(this._src);

  static Map<String, dynamic> parseObject(String source) {
    final parser = JsLiteralParser(source);
    parser._skipWhitespace();
    final value = parser._parseValue();
    parser._skipWhitespace();
    if (parser._pos != source.length) {
      throw FormatException(
          'JS 字面量后存在多余内容 (offset ${parser._pos})', source, parser._pos);
    }
    if (value is! Map<String, dynamic>) {
      throw const FormatException('顶层 JS 字面量必须是对象');
    }
    return value;
  }

  bool get _eof => _pos >= _src.length;

  String _preview([int length = 40]) {
    final start = _pos > 20 ? _pos - 20 : 0;
    final end = (_pos + length > _src.length) ? _src.length : _pos + length;
    return _src.substring(start, end).replaceAll('\n', '\\n');
  }

  FormatException _fail(String message) =>
      FormatException('$message (offset $_pos): ${_preview()}', _src, _pos);

  void _skipWhitespace() {
    while (!_eof) {
      final c = _src.codeUnitAt(_pos);
      if (c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D || c == 0xFEFF) {
        _pos++;
        continue;
      }
      // // 行注释
      if (c == 0x2F &&
          _pos + 1 < _src.length &&
          _src.codeUnitAt(_pos + 1) == 0x2F) {
        _pos += 2;
        while (!_eof && _src.codeUnitAt(_pos) != 0x0A) {
          _pos++;
        }
        continue;
      }
      // /* 块注释 */
      if (c == 0x2F &&
          _pos + 1 < _src.length &&
          _src.codeUnitAt(_pos + 1) == 0x2A) {
        _pos += 2;
        var closed = false;
        while (!_eof) {
          if (_src.codeUnitAt(_pos) == 0x2A &&
              _pos + 1 < _src.length &&
              _src.codeUnitAt(_pos + 1) == 0x2F) {
            _pos += 2;
            closed = true;
            break;
          }
          _pos++;
        }
        if (!closed) throw _fail('未闭合的块注释');
        continue;
      }
      break;
    }
  }

  dynamic _parseValue() {
    _skipWhitespace();
    if (_eof) throw _fail('意外的文件结尾');
    final c = _src.codeUnitAt(_pos);
    if (c == 0x7B) return _parseObjectValue(); // {
    if (c == 0x5B) return _parseArray(); // [
    if (c == 0x22 || c == 0x27) return _parseString(); // " '
    if (c == 0x2D || (c >= 0x30 && c <= 0x39)) return _parseNumber(); // - 0-9
    return _parseKeywordOrIdentifier();
  }

  Map<String, dynamic> _parseObjectValue() {
    _expect(0x7B); // {
    final result = <String, dynamic>{};
    _skipWhitespace();
    if (!_eof && _src.codeUnitAt(_pos) == 0x7D) {
      _pos++;
      return result;
    }
    while (true) {
      _skipWhitespace();
      final key = _parseKey();
      _skipWhitespace();
      _expect(0x3A); // :
      final value = _parseValue();
      result[key] = value;
      _skipWhitespace();
      if (_eof) throw _fail('未闭合的对象');
      final sep = _src.codeUnitAt(_pos);
      if (sep == 0x2C) {
        // ,
        _pos++;
        _skipWhitespace();
        // 允许尾逗号
        if (!_eof && _src.codeUnitAt(_pos) == 0x7D) {
          _pos++;
          return result;
        }
        continue;
      }
      if (sep == 0x7D) {
        // }
        _pos++;
        return result;
      }
      throw _fail('对象中期望 , 或 }');
    }
  }

  String _parseKey() {
    _skipWhitespace();
    if (_eof) throw _fail('缺少对象键');
    final c = _src.codeUnitAt(_pos);
    if (c == 0x22 || c == 0x27) return _parseString();
    // 未加引号的标识符键：artifactId、$ref、_types 等
    final buffer = StringBuffer();
    while (!_eof) {
      final ch = _src.codeUnitAt(_pos);
      final isIdent = (ch >= 0x41 && ch <= 0x5A) || // A-Z
          (ch >= 0x61 && ch <= 0x7A) || // a-z
          (ch >= 0x30 && ch <= 0x39) || // 0-9
          ch == 0x5F || // _
          ch == 0x24; // $
      if (!isIdent) break;
      buffer.write(_src[_pos]);
      _pos++;
    }
    if (buffer.isEmpty) throw _fail('无效的对象键');
    return buffer.toString();
  }

  List<dynamic> _parseArray() {
    _expect(0x5B); // [
    final result = <dynamic>[];
    _skipWhitespace();
    if (!_eof && _src.codeUnitAt(_pos) == 0x5D) {
      _pos++;
      return result;
    }
    while (true) {
      result.add(_parseValue());
      _skipWhitespace();
      if (_eof) throw _fail('未闭合的数组');
      final sep = _src.codeUnitAt(_pos);
      if (sep == 0x2C) {
        _pos++;
        _skipWhitespace();
        if (!_eof && _src.codeUnitAt(_pos) == 0x5D) {
          _pos++;
          return result;
        }
        continue;
      }
      if (sep == 0x5D) {
        _pos++;
        return result;
      }
      throw _fail('数组中期望 , 或 ]');
    }
  }

  String _parseString() {
    final quote = _src.codeUnitAt(_pos);
    _pos++;
    final buffer = StringBuffer();
    while (!_eof) {
      final c = _src.codeUnitAt(_pos);
      if (c == quote) {
        _pos++;
        return buffer.toString();
      }
      if (c == 0x5C) {
        // \
        _pos++;
        if (_eof) break;
        final esc = _src.codeUnitAt(_pos);
        _pos++;
        switch (esc) {
          case 0x6E: // n
            buffer.write('\n');
            break;
          case 0x72: // r
            buffer.write('\r');
            break;
          case 0x74: // t
            buffer.write('\t');
            break;
          case 0x62: // b
            buffer.write('\b');
            break;
          case 0x66: // f
            buffer.write('\f');
            break;
          case 0x76: // v
            buffer.write('\v');
            break;
          case 0x30: // 0
            buffer.write('\0');
            break;
          case 0x78: // xHH
            buffer.write(_parseHexDigits(2));
            break;
          case 0x75: // uHHHH
            buffer.write(_parseHexDigits(4));
            break;
          default:
            buffer.writeCharCode(esc);
        }
        continue;
      }
      if (c == 0x0A || c == 0x0D) {
        throw _fail('字符串中出现了未转义的换行');
      }
      buffer.writeCharCode(c);
      _pos++;
    }
    throw _fail('未闭合的字符串');
  }

  String _parseHexDigits(int count) {
    if (_pos + count > _src.length) throw _fail('不完整的十六进制转义');
    var value = 0;
    for (var i = 0; i < count; i++) {
      final digit = int.tryParse(_src[_pos + i], radix: 16);
      if (digit == null) throw _fail('无效的十六进制转义');
      value = value * 16 + digit;
    }
    _pos += count;
    return String.fromCharCode(value);
  }

  num _parseNumber() {
    final start = _pos;
    if (!_eof && _src.codeUnitAt(_pos) == 0x2D) _pos++; // -
    while (!_eof) {
      final c = _src.codeUnitAt(_pos);
      final isNum = (c >= 0x30 && c <= 0x39) ||
          c == 0x2E || // .
          c == 0x65 || // e
          c == 0x45 || // E
          c == 0x2B || // +
          c == 0x2D; // -
      if (!isNum) break;
      _pos++;
    }
    final text = _src.substring(start, _pos);
    final value = num.tryParse(text);
    if (value == null) throw _fail('无效的数字: $text');
    return value;
  }

  dynamic _parseKeywordOrIdentifier() {
    final start = _pos;
    while (!_eof) {
      final c = _src.codeUnitAt(_pos);
      final isIdent = (c >= 0x41 && c <= 0x5A) ||
          (c >= 0x61 && c <= 0x7A) ||
          (c >= 0x30 && c <= 0x39) ||
          c == 0x5F ||
          c == 0x24;
      if (!isIdent) break;
      _pos++;
    }
    // 允许 `void 0` 这种（SDK 产物里偶尔出现）
    if (_src.substring(start, _pos) == 'void') {
      _skipWhitespace();
      if (!_eof && _src.codeUnitAt(_pos) == 0x30) {
        _pos++;
        return null;
      }
    }
    final word = _src.substring(start, _pos);
    switch (word) {
      case 'true':
        return true;
      case 'false':
        return false;
      case 'null':
      case 'undefined':
      case 'NaN':
        return null;
      default:
        throw _fail('manifest 中不允许出现标识符/表达式: $word');
    }
  }

  void _expect(int codeUnit) {
    if (_eof || _src.codeUnitAt(_pos) != codeUnit) {
      throw _fail('期望字符 ${String.fromCharCode(codeUnit)}');
    }
    _pos++;
  }
}
