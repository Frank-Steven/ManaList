import 'package:flutter/widgets.dart';

/// 宽度断点（docs/ux-improvements-2026-12.md §7）：按 **宽度** 而非
/// Orientation 适配——横屏、折叠屏展开、桌面窗口、分屏同一套口径。
/// 阈值取 Material 3 窗口级别：<600 compact、600–840 medium、≥840 expanded。
enum WidthClass { compact, medium, expanded }

WidthClass widthClassOf(double width) {
  if (width >= 840) return WidthClass.expanded;
  if (width >= 600) return WidthClass.medium;
  return WidthClass.compact;
}

/// 当前上下文的宽度级别。
WidthClass widthClassOfContext(BuildContext context) =>
    widthClassOf(MediaQuery.sizeOf(context).width);

/// 宽屏内容限宽（§7 Phase 2）：对话页消息区/输入区等「阅读型」内容
/// 在 medium 以上居中限宽，避免全宽拉长行。
const double kReadingMaxWidth = 720;

/// 宽屏限宽居中容器：compact 原样返回 child（零包装开销）。
Widget centerConstrained(BuildContext context, Widget child,
    {double maxWidth = kReadingMaxWidth}) {
  if (widthClassOfContext(context) == WidthClass.compact) return child;
  return Align(
    alignment: Alignment.topCenter,
    child: ConstrainedBox(
      constraints: BoxConstraints(maxWidth: maxWidth),
      child: child,
    ),
  );
}
