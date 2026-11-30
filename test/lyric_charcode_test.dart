import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/features/player/domain/services/lyric_parser.dart';

/// 复现日志里的歌词数据形态：
/// [LyricParser] firstLine="60,63,120,109,108,32,118,101,114,115,105,111,110,..."
/// 即整段 XML 被转换成逗号分隔的字符码后传给 Dart，导致解析出 0 行。
void main() {
  const lrc = '[00:12.00]或许再见\n[00:15.00]再也不见';

  String wrapAsQqXml(String content) =>
      '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\r\n'
      '<Lyric><LrcContent><![CDATA[$content]]></LrcContent></Lyric>';

  String toCodePointCsv(String text) => text.codeUnits.join(',');

  String toUtf8ByteCsv(String text) => utf8.encode(text).join(',');

  test('解码 Unicode 码点 CSV + QQ XML CDATA 后能解析出歌词行', () {
    final csv = toCodePointCsv(wrapAsQqXml(lrc));
    expect(csv.startsWith('60,63,120,109,108'), isTrue);

    final lines = parseLyricAuto(csv);
    expect(lines.length, 2);
    expect(lines[0].plainText, '或许再见');
    expect(lines[1].plainText, '再也不见');
    expect(lines[0].startTimeMs, 12000);
  });

  test('解码 UTF-8 字节 CSV + QQ XML CDATA 后能解析出歌词行', () {
    final csv = toUtf8ByteCsv(wrapAsQqXml(lrc));
    final lines = parseLyricAuto(csv);
    expect(lines.length, 2);
    expect(lines[0].plainText, '或许再见');
  });

  test('普通 LRC 不受影响', () {
    final lines = parseLyricAuto(lrc);
    expect(lines.length, 2);
    expect(lines[0].plainText, '或许再见');
  });

  test('解析 v2 插件返回的结构化 CrLyric 文档', () {
    const crLyric = '''{
      "format": "crlyric", "version": 1, "offsetMs": 100,
      "lines": [
        {"startTimeMs": 12000, "endTimeMs": 13000, "text": "或许再见",
         "words": [
           {"startTimeMs": 12000, "endTimeMs": 12500, "text": "或许"},
           {"startTimeMs": 12500, "endTimeMs": 13000, "text": "再见"}
         ]},
        {"startTimeMs": 15000, "text": "再也不见", "translation": "Never again"}
      ]
    }''';
    final lines = parseLyricAuto(crLyric);
    expect(lines.length, 2);
    expect(lines[0].startTimeMs, 12100);
    expect(lines[0].plainText, '或许再见');
    expect(lines[0].isYrc, isTrue);
    expect(lines[0].words[0].startTimeMs, 12100);
    expect(lines[1].translatedLyric, 'Never again');
    expect(lines[1].endTimeMs, 18100);
  });
}
