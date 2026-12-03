import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:msgrepo_mobile/models/library_file.dart';
import 'package:msgrepo_mobile/services/assistant/models.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/attachment_cards.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/context_meter.dart';
import 'package:msgrepo_mobile/ui/assistant/widgets/input_bar.dart';

/// F03 附件预览子项（真机 FAIL）：草稿图片附件 chip 原先只有 onDeleted，
/// 点按毫无反应。修复后：图片点按 → 复用附件卡片的全屏查看器
/// （Dialog + InteractiveViewer）；非图片 chip 仍不可点。
/// 2026-12（用户定稿）：图片草稿附件改为直接渲染缩略图（不再写文件名），
/// 移除入口改为缩略图右上角的小圆钮；非图片仍是文件名 chip。
void main() {
  // 1x1 PNG（真实文件，避免 Image.file 解码报错刷日志）
  const kPng1x1 =
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==';

  late Directory tmp;
  late LibraryFile imageFile;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('f03_chip_');
    final p = File('${tmp.path}/shot.png')
      ..writeAsBytesSync(base64Decode(kPng1x1));
    imageFile = LibraryFile(
      id: 'f-img',
      name: 'shot.png',
      mimeType: 'image/png',
      size: p.lengthSync(),
      localPath: p.path,
      source: 'album',
      createdAt: 0,
    );
  });

  tearDown(() {
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  const imageAtt = ChatAttachment(type: ChatAttachmentType.file, id: 'a-img');
  const noteAtt = ChatAttachment(type: ChatAttachmentType.note, id: 'a-note');

  Widget harness({
    required List<ChatAttachment> atts,
    required ValueChanged<ChatAttachment> onRemove,
    int? attachmentTokens,
    int tokenLimit = 32768,
  }) {
    final metas = <String, AttachmentMeta>{
      'a-img': AttachmentMeta(
          title: 'shot.png', icon: Icons.image_outlined, file: imageFile),
      'a-note': const AttachmentMeta(
          title: '随手记', icon: Icons.sticky_note_2_outlined),
    };
    return MaterialApp(
      home: Scaffold(
        body: ChatInputBar(
          controller: TextEditingController(),
          busy: false,
          attachments: atts,
          metaOf: (a) => metas[a.id],
          onRemoveAttachment: onRemove,
          onAddAttachments: () {},
          onPickScreenshots: () {},
          onSend: () {},
          onCancel: () {},
          attachmentTokens: attachmentTokens,
          tokenLimit: tokenLimit,
        ),
      ),
    );
  }

  testWidgets('图片草稿渲染缩略图（非文件名 chip），点按 → 打开全屏预览', (tester) async {
    await tester.pumpWidget(harness(atts: const [imageAtt], onRemove: (_) {}));
    expect(find.byType(InputChip), findsNothing,
        reason: '2026-12：图片附件直接渲染缩略图，不再是文件名 chip');
    expect(find.byType(Image), findsOneWidget, reason: '缩略图直渲');

    await tester.tap(find.byType(Image));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsOneWidget);
    expect(find.byType(InteractiveViewer), findsOneWidget,
        reason: '复用附件卡片的查看器，支持双指缩放');
  });

  testWidgets('非图片草稿 chip 点按不弹预览（保持原交互）', (tester) async {
    await tester.pumpWidget(harness(atts: const [noteAtt], onRemove: (_) {}));

    await tester.tap(find.text('随手记'));
    await tester.pumpAndSettle();

    expect(find.byType(Dialog), findsNothing);
    final chip = tester.widget<InputChip>(find.byType(InputChip));
    expect(chip.onPressed, isNull, reason: '笔记/消息/非图片文件仍不可点开');
  });

  testWidgets('删除入口与批量附件条保持可用', (tester) async {
    ChatAttachment? removed;
    await tester.pumpWidget(harness(
        atts: const [imageAtt, noteAtt], onRemove: (a) => removed = a));

    expect(find.byType(InputChip), findsOneWidget,
        reason: '图片渲染缩略图，非图片（笔记）仍是 chip');
    // 图片缩略图的移除入口 = 右上角小圆钮
    await tester.tap(find.byIcon(Icons.close));
    expect(removed?.id, 'a-img');
    // 非图片 chip 的删除按钮不变
    final chip = tester.widget<InputChip>(find.byType(InputChip));
    expect(chip.onDeleted, isNotNull, reason: '非图片 chip 删除按钮必须保留');
  });

  testWidgets('有附件草稿时输入框提示「可留空直接发送」（2026-12 任何附件均可）', (tester) async {
    await tester.pumpWidget(harness(atts: const [imageAtt], onRemove: (_) {}));
    expect(find.text('可留空：直接发送附件'), findsOneWidget);
  });

  // B33（用户定稿）：附件行只放附件 chip，不要放上下文圆环等其它控件。
  testWidgets('B33：附件行内不存在上下文圆环/百分比文本', (tester) async {
    await tester.pumpWidget(harness(
      atts: const [imageAtt, noteAtt],
      onRemove: (_) {},
      attachmentTokens: 1400,
    ));

    expect(find.byType(InputChip), findsOneWidget,
        reason: '非图片附件 chip 仍在（图片为缩略图）');
    expect(find.byType(Image), findsOneWidget, reason: '图片附件渲染缩略图');
    expect(find.byType(ContextMeter), findsNothing,
        reason: 'B33：圆环唯一生产实例在输入区上方的 ReasoningPillRow');
    expect(find.textContaining('%'), findsNothing,
        reason: '附件行不再出现百分比文案');
  });

  testWidgets('非图片附件（笔记）同样提示可留空发送；空草稿保持原文案', (tester) async {
    // 2026-12（用户定稿）：允许单独发送任何附件，hint 不再区分图片与否
    await tester.pumpWidget(harness(atts: const [noteAtt], onRemove: (_) {}));
    expect(find.text('可留空：直接发送附件'), findsOneWidget);
    await tester.pumpWidget(harness(atts: const [], onRemove: (_) {}));
    expect(find.text('和助理说点什么…'), findsOneWidget);
  });
}
