import 'package:flutter/material.dart';

import 'app_tokens.dart';

/// 菜单型底部弹层统一封装（docs/ux-improvements-2026-12.md §2）。
///
/// 根治溢出：旧写法 `showModalBottomSheet + Column(mainAxisSize: min)`
/// 纵向堆 ListTile，内容不可滚动——小屏/横屏下必然 RenderFlex 溢出
/// （文件页 7 项菜单即触发）。本封装从结构上保证不可能溢出：
/// `isScrollControlled` + 限高（屏高 60%）+ 内容可滚动。
///
/// 用法（children 用 builder 形式传入，`Navigator.pop` 必须用回调里的
/// sheetContext，用外层 context 会错弹到页面路由）：
/// ```dart
/// final action = await showAppActionSheet<String>(context,
///     children: (sheetContext) => [
///           ListTile(
///               title: Text('打开'),
///               onTap: () => Navigator.of(sheetContext).pop('open')),
///         ]);
/// ```
Future<T?> showAppActionSheet<T>(
  BuildContext context, {
  required List<Widget> Function(BuildContext sheetContext) children,
  Widget? header,
}) {
  return showModalBottomSheet<T>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (sheetContext) => SafeArea(
      top: false,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(sheetContext).height * 0.6,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (header != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(
                      kEdgeMargin, 0, kEdgeMargin, AppSpacing.sm),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: header,
                  ),
                ),
              ...children(sheetContext),
              const SizedBox(height: AppSpacing.sm),
            ],
          ),
        ),
      ),
    ),
  );
}
