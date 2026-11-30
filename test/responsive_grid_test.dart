import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mintmusic/core/utils/responsive_layout.dart';

void main() {
  testWidgets('gridItemWidth 与原生 Grid 的列宽计算完全一致', (tester) async {
    for (final size in <Size>[
      const Size(360, 800),
      const Size(390, 844),
      const Size(600, 900),
      const Size(1280, 800),
    ]) {
      late double itemWidth;
      late int crossAxisCount;
      late double spacing;
      late double horizontalPadding;
      late bool showSidebar;

      await tester.pumpWidget(
        MaterialApp(
          home: MediaQuery(
            data: MediaQueryData(size: size),
            child: Builder(
              builder: (context) {
                itemWidth = ResponsiveLayout.gridItemWidth(context);
                crossAxisCount = ResponsiveLayout.gridCrossAxisCount(context);
                spacing = ResponsiveLayout.gridSpacing(context);
                horizontalPadding = ResponsiveLayout.horizontalPadding(context);
                showSidebar = ResponsiveLayout.shouldShowSidebar(context);
                return const SizedBox.shrink();
              },
            ),
          ),
        ),
      );

      final availableWidth = size.width -
          (showSidebar ? ResponsiveLayout.sidebarWidth : 0) -
          horizontalPadding * 2;
      // 原生 SliverGrid(FixedCrossAxisCount) 的单元宽度就是这个值；
      // 插件歌单卡片使用它后，左右两端与原生卡片对齐。
      expect(
        itemWidth * crossAxisCount + spacing * (crossAxisCount - 1),
        closeTo(availableWidth, 0.001),
        reason: 'size=$size count=$crossAxisCount',
      );
      expect(itemWidth, greaterThan(0));
    }
  });
}
