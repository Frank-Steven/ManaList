import 'dart:io';

import 'package:flutter/material.dart';

import '../../../models/library_file.dart';
// 本文件只用到字符估算；其余符号由下方 export 转发给既有 UI 调用点。
import '../../../services/token_estimate.dart' show estimateTokensFromChars;
import '../../../services/assistant/models.dart';

// R03-A5：唯一定义已搬到 services/token_estimate.dart（服务层预算要用同一口径）。
// 这里只做**转发**，既有 UI 调用点（chat_page.dart 等）零改动；禁止再保留本地实现。
export '../../../services/token_estimate.dart'
    show
        kInlineImageMaxSide,
        kImageTokenAreaDivisor,
        kConservativeImageTokens,
        estimateImageTokens,
        estimateTokensFromChars;
import '../../../services/context_window.dart';
import '../../../services/library_file_service.dart'
    show isImageFile;
import '../../../services/notification_bridge.dart';
import '../../library/files_page.dart' show libraryFileIcon;

/// 附件的展示元数据（由 chat_page 按类型从库里解析）。
class AttachmentMeta {
  final String title;
  final IconData icon;

  /// file 类型附件的库实体（媒体预览/文件块用），其余类型为 null。
  final LibraryFile? file;

  /// 正文字符数估算（token 预算条用，assistant-v4-ui §3.6）：
  /// 消息 = body 长度，笔记 = content 长度，**文本文件** = 字节数（近似）；
  /// 对象已被删除/不可读时为 null（按 0 计）。
  ///
  /// ⚠️ 图片附件**不得**再用字节数（F22）：见 [imageTokens]。
  final int? chars;

  /// 图片附件的 token 估算（F22）：按**内联后的像素**算，不用文件字节。
  /// 非图片附件为 null。
  final int? imageTokens;

  /// B29：库实体查不到（文件已删除/归档丢行）——UI 必须显示「文件已失效」，
  /// 不能显示 0 或空白。token 按 0 计。
  final bool missing;

  const AttachmentMeta({
    required this.title,
    required this.icon,
    this.file,
    this.chars,
    this.imageTokens,
    this.missing = false,
  });
}

/// 未知大小的**文本/其它附件**保守下界（B29）：按 200 字符估算 → 100 tokens。
/// 用于「库里 size 列为 NULL」的存量行，避免附件预算静默算 0；
/// 这个值明显小于任何真实附件，不会把预算撑爆，但能让「0 token」不再出现。
const int kUnknownTextAttachmentChars = 200;
const int kUnknownTextAttachmentTokens = 100;

/// 草稿附件 token 估算合计（§3.6）：图片走 [AttachmentMeta.imageTokens]，
/// 其余类型沿用「字符/2」。
///
/// B29：只有「实体真的查不到（meta.missing）」才按 0 计（UI 会显示「文件已失效」）；
/// 只要有 meta 就一定有贡献——未知大小的图片/文本分别走 1400 / 100 的下界兜底。
int sumAttachmentTokens(Iterable<AttachmentMeta?> metas) {
  var sum = 0;
  for (final meta in metas) {
    if (meta == null) continue;
    if (meta.missing) continue; // 已失效：UI 明确报错，token 记 0
    final imageTokens = meta.imageTokens;
    if (imageTokens != null) {
      sum += imageTokens;
      continue;
    }
    final chars = meta.chars;
    if (chars != null) sum += estimateTokensFromChars(chars);
  }
  return sum;
}

/// 附件预算档（§3.6）：≤80% 灰、>80% amber、>100% 红且禁用发送。
enum BudgetLevel { normal, warning, over }

/// 模型上下文上限缺省值：模型配置无数据时按 32k（§3.6）。
/// 别名（F44 去重）：唯一定义在 services/context_window.dart 的
/// kAssumedContextTokenLimit，**勿再写字面量**。
const int kDefaultContextTokenLimit = kAssumedContextTokenLimit;

BudgetLevel budgetLevel(int usedTokens, int limitTokens) {
  if (limitTokens <= 0 || usedTokens <= 0) return BudgetLevel.normal;
  final ratio = usedTokens / limitTokens;
  if (ratio > 1) return BudgetLevel.over;
  if (ratio > 0.8) return BudgetLevel.warning;
  return BudgetLevel.normal;
}

/// B32：附件实体已失效（库行被删）时唯一的展示文案——**唯一定义**，勿再写字面量。
const String kMissingAttachmentText = '文件已失效';

/// 草稿 chip / 附件卡片共用的三态标题（B32 补丁）：
/// - meta 还没解析 → 「正在读取…」（不显示 UUID）；
/// - 实体已失效 → [kMissingAttachmentText]；
/// - 正常 → 真实文件名。
String attachmentTitleText(AttachmentMeta? meta) {
  if (meta == null) return '正在读取…';
  if (meta.missing) return kMissingAttachmentText;
  return meta.title;
}

/// 草稿 chip 的三态图标：未解析 → 回形针；已失效 → 断链；正常 → meta.icon。
IconData attachmentTitleIcon(AttachmentMeta? meta, {IconData? fallback}) {
  if (meta == null) return fallback ?? Icons.attach_file;
  if (meta.missing) return Icons.link_off;
  return meta.icon;
}

String formatAttachmentSize(int? bytes) {
  if (bytes == null) return '大小未知';
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
}

/// 是否图片附件（B29）：委托 services/library_file_service.dart 的 [isImageFile]，
/// 统一口径 = MIME 前缀 或 MIME 缺失时扩展名兜底（`.jpg` 这类存量行不再漏判）。
bool isImageAttachment(LibraryFile f) => isImageFile(f);

bool _isImage(LibraryFile f) => isImageAttachment(f);

/// 是否为可全屏预览的图片附件：附件卡片与草稿 chip（input_bar）共用同一判定，
/// 避免两处各写一份 mime 判断导致行为漂移（F03）。
bool isPreviewableImage(AttachmentMeta? meta) {
  final f = meta?.file;
  return f != null && _isImage(f);
}

/// 全屏图片查看器（可缩放）：附件卡片点按与草稿 chip 点按共用。
Future<void> showImagePreview(BuildContext context, LibraryFile file) {
  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      insetPadding: const EdgeInsets.all(12),
      child: InteractiveViewer(
        child: Image.file(File(file.localPath),
            errorBuilder: (_, __, ___) =>
                const Icon(Icons.broken_image_outlined, size: 64)),
      ),
    ),
  );
}

bool _isVideo(LibraryFile f) => (f.mimeType ?? '').startsWith('video/');

/// 交给系统应用打开库文件（无可用应用时给可见反馈）。
Future<void> _openFile(BuildContext context, LibraryFile file) async {
  final ok = await NotificationBridge.instance
      .openDeeplink('file://${file.localPath}');
  if (!ok && context.mounted) {
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('系统没有可打开该文件的应用')));
  }
}
bool _isAudio(LibraryFile f) => (f.mimeType ?? '').startsWith('audio/');

/// 消息附件的直排展示（2026-12 ux-improvements §6，取代 2026-11-01
/// 的纸牌堆叠卡）：**图片直接渲染**缩略图（单图大卡、多图方格横排，
/// 点按全屏可缩放），**非图片一律附件列表行**（类型图标 + 名称 +
/// 大小，可打开的交给系统应用）——不再左右滑动切换（多附件要逐张
/// 翻牌才能看全，既不直观也不高效）。
class AttachmentCardStack extends StatelessWidget {
  final List<ChatAttachment> attachments;
  final AttachmentMeta? Function(ChatAttachment) metaOf;

  const AttachmentCardStack({
    super.key,
    required this.attachments,
    required this.metaOf,
  });

  @override
  Widget build(BuildContext context) {
    final images = <ChatAttachment>[];
    final files = <ChatAttachment>[];
    for (final a in attachments) {
      (isPreviewableImage(metaOf(a)) ? images : files).add(a);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (images.isNotEmpty)
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final a in images)
                _ImageThumb(
                  file: metaOf(a)!.file!,
                  // 单图给大卡（最大 200×160），多图 96 方格
                  width: images.length == 1 ? 200 : 96,
                  height: images.length == 1 ? 160 : 96,
                ),
            ],
          ),
        if (images.isNotEmpty && files.isNotEmpty) const SizedBox(height: 8),
        for (final a in files) _FileRow(attachment: a, meta: metaOf(a)),
      ],
    );
  }
}

/// 图片缩略图：圆角裁剪直接渲染，点按全屏预览（可缩放）。
class _ImageThumb extends StatelessWidget {
  final LibraryFile file;
  final double width;
  final double height;

  const _ImageThumb({
    required this.file,
    required this.width,
    required this.height,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return GestureDetector(
      onTap: () => showImagePreview(context, file),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Container(
          width: width,
          height: height,
          color: cs.surfaceContainerHigh,
          child: Image.file(
            File(file.localPath),
            fit: BoxFit.cover,
            // 缩略图不需要原图全分辨率，限制解码尺寸省内存
            cacheWidth: (width * 2).round(),
            cacheHeight: (height * 2).round(),
            errorBuilder: (_, __, ___) => _IconFallback(
                icon: Icons.broken_image_outlined, label: file.name),
          ),
        ),
      ),
    );
  }
}

/// 非图片附件行：类型图标 + 文件名 + 大小（§6 附件列表形态）。
/// 有库实体的点按交给系统应用打开（此前仅音视频可点，其余无反馈）。
class _FileRow extends StatelessWidget {
  final ChatAttachment attachment;
  final AttachmentMeta? meta;

  const _FileRow({required this.attachment, required this.meta});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final file = meta?.file;
    final playable = file != null && (_isVideo(file) || _isAudio(file));
    final icon = file != null
        ? (_isVideo(file)
            ? Icons.play_circle_outline
            : _isAudio(file)
                ? Icons.audiotrack_outlined
                : libraryFileIcon(file))
        : (meta?.icon ?? Icons.attach_file);
    final sizeText = file == null
        ? switch (attachment.type) {
            ChatAttachmentType.note => '笔记',
            ChatAttachmentType.message => '消息',
            // B29：查不到实体时明确告知失效，不能显示成 0/空白。
            _ => meta?.missing == true ? kMissingAttachmentText : '文件',
          }
        : formatAttachmentSize(file.size);
    return InkWell(
      onTap: file == null ? null : () => _openFile(context, file),
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
        child: Row(
          children: [
            Icon(icon,
                size: 22,
                color: playable ? cs.primary : cs.onSurfaceVariant),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                // B32：三态（未解析/失效/正常）统一走 attachmentTitleText，
                // 不要回退成 UUID，也不要各处再写一份判断。
                attachmentTitleText(meta),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
            const SizedBox(width: 8),
            Text(
              sizeText,
              style: TextStyle(
                  fontSize: 11,
                  color: cs.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
        ),
      ),
    );
  }
}

/// 单个附件卡片：按类型渲染媒体预览或文件块。
class AttachmentCard extends StatelessWidget {
  final ChatAttachment attachment;
  final AttachmentMeta? meta;

  const AttachmentCard({
    super.key,
    required this.attachment,
    required this.meta,
  });

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final file = meta?.file;
    final body = file != null && _isImage(file)
        ? _ImagePreview(file: file)
        : _FileBlock(attachment: attachment, meta: meta);
    return Card(
      margin: EdgeInsets.zero,
      elevation: 2,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: cs.outlineVariant, width: 0.5),
      ),
      child: body,
    );
  }
}

/// 图片附件：直接预览，点按全屏（可缩放）。
class _ImagePreview extends StatelessWidget {
  final LibraryFile file;

  const _ImagePreview({required this.file});

  @override
  Widget build(BuildContext context) {
    final image = Image.file(
      File(file.localPath),
      fit: BoxFit.cover,
      // 卡片预览不需要原图全分辨率，限制解码尺寸省内存
      cacheWidth: 420,
      cacheHeight: 420,
      errorBuilder: (_, __, ___) => _IconFallback(
          icon: Icons.broken_image_outlined, label: file.name),
    );
    return GestureDetector(
      onTap: () => showImagePreview(context, file),
      child: SizedBox.expand(child: image),
    );
  }
}

/// 非图片附件：文件块（类型图标 + 文件名 + 大小）；
/// 视频/音频带播放 affordance，点按交给系统应用打开。
class _FileBlock extends StatelessWidget {
  final ChatAttachment attachment;
  final AttachmentMeta? meta;

  const _FileBlock({required this.attachment, required this.meta});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final file = meta?.file;
    final playable = file != null && (_isVideo(file) || _isAudio(file));
    final icon = file != null
        ? (_isVideo(file)
            ? Icons.play_circle_outline
            : _isAudio(file)
                ? Icons.audiotrack_outlined
                : libraryFileIcon(file))
        : (meta?.icon ?? Icons.attach_file);
    final sizeText = file == null
        ? switch (attachment.type) {
            ChatAttachmentType.note => '笔记',
            ChatAttachmentType.message => '消息',
            // B29：查不到实体时明确告知失效，不能显示成 0/空白。
            _ => meta?.missing == true ? kMissingAttachmentText : '文件',
          }
        : formatAttachmentSize(file.size);
    return InkWell(
      onTap: playable ? () => _openFile(context, file) : null,
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 30, color: cs.primary),
            const Spacer(),
            Text(
              // B32：三态（未解析/失发/正常）统一走 attachmentTitleText，
              // 不要回退成 UUID，也不要各处再写一份判断。
              attachmentTitleText(meta),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                  fontSize: 12, fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 2),
            Text(
              sizeText,
              style: TextStyle(
                  fontSize: 10,
                  color: cs.onSurfaceVariant,
                  fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ],
        ),
      ),
    );
  }
}

class _IconFallback extends StatelessWidget {
  final IconData icon;
  final String label;

  const _IconFallback({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 28, color: cs.onSurfaceVariant),
          const SizedBox(height: 4),
          Text(label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 10, color: cs.onSurfaceVariant)),
        ],
      ),
    );
  }
}
