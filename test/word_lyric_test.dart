import 'package:flutter_test/flutter_test.dart';

import 'package:mintmusic/features/player/domain/services/lyric_parser.dart';
import 'package:mintmusic/features/player/domain/services/ttml_db_service.dart';

/// 逐字歌词格式解析（YRC / KRC / MRC / LRCx）回归。
///
/// 平台歌词由插件提供，这里只验证通用解析器与外部歌词库的逐字能力。
void main() {
  group('逐字格式解析', () {
    test('咪咕 LRCx（[mm:ss.mmm]<相对起始,时长>字）能解析出逐字', () {
      const lrcx = '[00:01.000]<0,200>晴<200,200>天\n'
          '[00:05.500]<0,300>故<300,300>事';
      final lines = parseLyricAuto(lrcx);
      expect(lines, isNotEmpty);
      expect(lines.any((l) => l.isYrc), isTrue);
      expect(lines.first.words.length, greaterThan(1));
    });

    test('咪咕 LRCx 毫秒只有 1 位也能识别（老数据）', () {
      const lrcx = '[00:01.0]<0,200>晴<200,200>天';
      final lines = parseLyricAuto(lrcx);
      expect(lines, isNotEmpty);
      expect(lines.any((l) => l.isYrc), isTrue);
    });

    test('咪咕 LRCx 毫秒 2 位也能识别', () {
      const lrcx = '[00:01.50]<0,200>晴<200,200>天';
      final lines = parseLyricAuto(lrcx);
      expect(lines, isNotEmpty);
      expect(lines.any((l) => l.isYrc), isTrue);
    });

    test('酷我 / 网易的 YRC（[行起始,行时长](绝对,时长,0)字）能解析出逐字', () {
      const yrc = '[1000,3000](1000,300,0)故(1300,300,0)事(1600,300,0)的';
      final lines = parseLyricAuto(yrc);
      expect(lines, isNotEmpty);
      expect(lines.any((l) => l.isYrc), isTrue);
      expect(lines.first.words.map((w) => w.word).join(), '故事的');
    });

    test('普通 LRC 不会被误判成逐字', () {
      const lrc = '[00:01.00]晴天\n[00:05.00]故事的小黄花';
      final lines = parseLyricAuto(lrc);
      expect(lines, isNotEmpty);
      expect(lines.any((l) => l.isYrc), isFalse);
    });
  });

  group('外部歌词库（需要网络）', () {
    test('TTML 数据库（AMLL）能取到网易逐字', () async {
      final service = TtmlDbService();
      final lines = await service.fetchTtmlLyrics('wy', '186016');
      if (lines == null) {
        markTestSkipped('TTML 数据库暂不可用');
        return;
      }
      expect(lines, isNotEmpty);
      expect(lines.any((l) => l.isYrc), isTrue);
    });
  });
}
