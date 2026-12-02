/// 设计令牌（docs/ux-improvements-2026-12.md §0）：
/// 字号、间距、边缘留白的**唯一事实源**。新增 UI 一律用这里的值；
/// 旧页面触到时逐页收敛，不做一次性大扫除。
///
/// 背景：此前全仓 148 处硬编码 fontSize（12/11.5/12.5/13 混用）、
/// 右缘缩进各页不一，是一致性问题的总根源。
library;

import 'package:flutter/material.dart';

/// 间距阶梯（padding / gap / SizedBox）。
abstract final class AppSpacing {
  static const double xs = 4;
  static const double sm = 8;
  static const double md = 12;
  static const double lg = 16;
  static const double xl = 20;
}

/// 页面级内容距屏幕边缘的统一留白。
const double kEdgeMargin = 16;

/// 字阶。全部挂 tnum（全局 TextTheme 已有，这里保独立使用时的口径）。
/// 命名按用途而非像素值，避免「12 和 12.5 该用哪个」的再发明。
abstract final class AppText {
  static const _tnum = [FontFeature.tabularFigures()];

  /// 辅助说明、元信息（原 11.5/12 混用处统一为此）。
  static TextStyle caption(Color color) => TextStyle(
        fontSize: 12,
        height: 1.2,
        color: color,
        fontFeatures: _tnum,
      );

  /// 次级正文、列表副标题（原 12.5/13 混用处统一为此）。
  static TextStyle body(Color color) => TextStyle(
        fontSize: 13,
        color: color,
        fontFeatures: _tnum,
      );

  /// 主正文。
  static TextStyle bodyLarge(Color color) => TextStyle(
        fontSize: 15,
        color: color,
        fontFeatures: _tnum,
      );

  /// 小节标题。
  static TextStyle title(Color color) => TextStyle(
        fontSize: 16,
        fontWeight: FontWeight.w600,
        color: color,
        fontFeatures: _tnum,
      );
}

/// 列表项/工具行末位控件的右缘规则（ux-improvements §3）：
/// **视觉右缘距屏幕 [kEdgeMargin]**。ListTile 的 contentPadding 右 16 +
/// IconButton 自带约 8dp 内边距，会让图标视觉右缘实际离屏 24——各页
/// 「三点按钮偏左」即源于此。用 [trailingIconButton] 抵消内边距。
abstract final class AppEdge {
  /// 通用版：把任意尾端控件右移 8dp，抵消 IconButton/PopupMenuButton
  /// 自带的水平内边距。命中区域随之一并右移，不影响可点性。
  static Widget trailing(Widget child) =>
      Transform.translate(offset: const Offset(8, 0), child: child);

  /// 视觉对齐右缘的尾端图标按钮：负 margin 吃掉 IconButton 自带的
  /// 8dp 水平内边距，图标视觉右缘 = 容器右缘 - 0（容器本身已留 kEdgeMargin）。
  static Widget trailingIconButton({
    required IconData icon,
    required VoidCallback? onPressed,
    String? tooltip,
    double iconSize = 24,
  }) {
    return trailing(IconButton(
      tooltip: tooltip,
      icon: Icon(icon, size: iconSize),
      onPressed: onPressed,
    ));
  }
}
