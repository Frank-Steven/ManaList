import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:msgrepo_mobile/ui/shared/app_action_sheet.dart';

/// ux-improvements §2 验收：菜单型弹层在矮屏（横屏高度量级）下
/// 无论多少项都不得 RenderFlex 溢出，且内容可滚动。
void main() {
  testWidgets('矮屏 + 超多项：无溢出、可滚动、点击回报值', (tester) async {
    // 横屏高度量级：旧 Column 写法 7 个 ListTile 在此高度必然溢出
    tester.view.physicalSize = const Size(800, 320);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    String? result;
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: ElevatedButton(
            onPressed: () async {
              result = await showAppActionSheet<String>(
                context,
                children: (sheetContext) => [
                  for (var i = 0; i < 20; i++)
                    ListTile(
                      title: Text('操作 $i'),
                      onTap: () => Navigator.of(sheetContext).pop('op$i'),
                    ),
                ],
              );
            },
            child: const Text('open'),
          ),
        ),
      ),
    ));

    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    // 抛 overflow 异常时 pumpAndSettle 会带出，能走到这里即未溢出；
    // 内容限高屏高 60%（192），BottomSheet 整体 = 内容 + drag handle 区，
    // 只断言「远小于满屏、未占满矮屏」这个本质性质，不钉死把手像素。
    final sheet = tester.getSize(find.byType(BottomSheet));
    expect(sheet.height, lessThan(320 * 0.9));

    // 末尾项在树中但初始被滚出视口（SingleChildScrollView 一次性构建全部
    // 子节点，find 不看可见性）→ 滚动到底后可点
    await tester.dragUntilVisible(
      find.text('操作 19'),
      find.byType(SingleChildScrollView),
      const Offset(0, -100),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('操作 19'));
    await tester.pumpAndSettle();
    expect(result, 'op19');
  });

  testWidgets('少量项时高度随内容（不被限高撑大）', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => Scaffold(
          body: ElevatedButton(
            onPressed: () => showAppActionSheet<void>(
              context,
              children: (sheetContext) => [
                ListTile(
                  title: const Text('仅一项'),
                  onTap: () => Navigator.of(sheetContext).pop(),
                ),
              ],
            ),
            child: const Text('open'),
          ),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('仅一项'), findsOneWidget);
    expect(tester.getSize(find.byType(BottomSheet)).height, lessThan(400));
  });
}
