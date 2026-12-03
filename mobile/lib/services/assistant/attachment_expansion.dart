import 'dart:io';

import '../database.dart';
import 'image_encoder.dart';
import 'models.dart';

/// 附件展开（design-v3 §3.6：请求前把消息级附件引用展开为上下文块）。
///
/// 2026-12（用户定稿③）：从 AssistantService 下沉为独立模块——
/// 「附件主动访问」改造后，attachment.read 只读工具（ProposalExecutor）
/// 与回合层（AssistantService）共用同一份展开逻辑，避免两处漂移。
///
/// 展开产物：带引用头的正文块（[#note:标题] 等），文本类文件做正文抽取
/// （截断）；图片文件在 visionCapable 时内联缩放后的 PNG
/// （[ChatAttachment.dataBase64]），否则只在头部声明「未附带图像内容」——
/// 避免非多模态模型误以为能看图。
const int attachmentMaxChars = 8000;

String capAttachmentText(String text) => text.length > attachmentMaxChars
    ? '${text.substring(0, attachmentMaxChars)}…（已截断）'
    : text;

/// 把消息级附件引用展开为带引用头的正文块。
Future<List<ChatAttachment>> expandAttachments(
  AppDatabase db,
  List<ChatAttachment> refs, {
  bool visionCapable = false,
}) async {
  final out = <ChatAttachment>[];
  for (final ref in refs) {
    switch (ref.type) {
      case ChatAttachmentType.note:
        final note = await db.getNoteById(ref.id);
        if (note == null) break;
        out.add(ChatAttachment(
          type: ref.type,
          id: ref.id,
          content: capAttachmentText('[#note:${note.title}]\n${note.content}'),
        ));
      case ChatAttachmentType.message:
        final msg = await db.getMessageById(ref.id);
        if (msg == null) break;
        out.add(ChatAttachment(
          type: ref.type,
          id: ref.id,
          content: capAttachmentText('[#message:${msg.title}]\n${msg.body}'),
        ));
      case ChatAttachmentType.file:
        final file = await db.getFileById(ref.id);
        if (file == null) break;
        var header = '[#file:${file.name}]（${file.mimeType ?? '未知类型'}）';
        final mime = file.mimeType ?? '';
        String? dataBase64;
        if (mime.startsWith('image/')) {
          if (visionCapable) {
            final inline = await encodeInlineImage(file.localPath);
            if (inline != null) {
              dataBase64 = inline.dataBase64;
              header = '$header\n[图像已内联：${inline.width}×${inline.height} PNG]';
            } else {
              header = '$header\n（图像读取失败，未附带图像内容）';
            }
          } else {
            header = '$header\n（当前模型不支持图像输入，未附带图像内容）';
          }
        } else if ((mime.startsWith('text/') || mime.endsWith('json')) &&
            (file.size ?? 0) < 256 * 1024) {
          try {
            final text = await File(file.localPath).readAsString();
            header = '$header\n$text';
          } catch (_) {
            // 读不出来就只给头部元信息
          }
        }
        out.add(ChatAttachment(
          type: ref.type,
          id: ref.id,
          content: capAttachmentText(header),
          // dataBase64 固定是 PNG 重编码产物，mimeType 描述的是它而非原文件
          mimeType: dataBase64 != null ? 'image/png' : null,
          dataBase64: dataBase64,
        ));
    }
  }
  return out;
}

/// 附件里是否含**截图**（图片文件）。
///
/// 与 visionCapable 解耦：非 vision 模型看不到图，但用户「整理截图」的
/// 意图仍成立，整理约定照样要注入系统前言，避免模型按纯文本瞎猜。
/// 只看 `file` 类型引用（笔记/消息引用不可能是截图）。
Future<bool> attachmentsContainScreenshot(
    AppDatabase db, List<ChatAttachment> refs) async {
  for (final ref in refs) {
    if (ref.type != ChatAttachmentType.file) continue;
    final file = await db.getFileById(ref.id);
    if ((file?.mimeType ?? '').startsWith('image/')) return true;
  }
  return false;
}

/// 历史消息附件的展示名解析（2026-12 ③：附件引用声明用）。
///
/// 只解析「type + 名字 + id」，**不展开正文**——历史消息不再被动灌输
/// 附件全文，模型看到声明后按需用 attachment.read 主动读取。
/// 已被删除的附件跳过（不出现在声明里）。
Future<List<({String type, String id, String name})>> attachmentDisplayNames(
    AppDatabase db, List<ChatAttachment> refs) async {
  final out = <({String type, String id, String name})>[];
  for (final ref in refs) {
    switch (ref.type) {
      case ChatAttachmentType.note:
        final note = await db.getNoteById(ref.id);
        if (note != null) {
          out.add((type: ref.type, id: ref.id, name: note.title));
        }
      case ChatAttachmentType.message:
        final msg = await db.getMessageById(ref.id);
        if (msg != null) {
          out.add((type: ref.type, id: ref.id, name: msg.title));
        }
      case ChatAttachmentType.file:
        final file = await db.getFileById(ref.id);
        if (file != null) {
          out.add((type: ref.type, id: ref.id, name: file.name));
        }
      default:
        out.add((type: ref.type, id: ref.id, name: ref.id));
    }
  }
  return out;
}

/// 历史消息的模型侧正文（2026-12 ③，纯函数便于单测）：
/// 在原正文后追加一行附件引用声明，让模型知道「这条消息带附件、
/// 可随时用 attachment.read 主动读取」，而不是把附件全文再灌一遍
/// （那是「只保留一轮」时代的被动灌输，token 成本高且模型无从索引）。
///
/// - 无附件 → 原样返回；
/// - 空正文（纯附件消息，2026-12 允许单独发送附件）→ 只有声明行，
///   保证这类消息不再因「空正文」被历史构建整体丢弃。
String historyContentWithAttachmentDecls(
  String content,
  List<({String type, String id, String name})> decls,
) {
  if (decls.isEmpty) return content;
  final list = decls
      .map((d) => '${d.type}「${d.name}」(type=${d.type}, id=${d.id})')
      .join('；');
  const hint = '需要内容时用 attachment.read 工具读取，不要让用户重发';
  if (content.isEmpty) return '[附件] $list（$hint）';
  return '$content\n[附件] $list（$hint）';
}
