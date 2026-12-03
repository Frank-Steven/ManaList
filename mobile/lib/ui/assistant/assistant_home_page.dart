import 'package:flutter/material.dart';

import '../../models/conversation.dart';
import '../../services/assistant/assistant_service.dart';
import 'chat_page.dart';
import 'conversations_page.dart';

/// 助理主 Tab 容器（2026-12 ux-improvements §5.1）：**主页 = 对话页**，
/// 对话列表降级为 Drawer 菜单（点汉堡或右缘手势打开），不再以
/// 「一屏对话列表」作为落地页。
///
/// 结构：
/// - body 恒为当前对话的 [ChatPage]（按对话实例换 GlobalObjectKey 重建）；
/// - Drawer = [ConversationsPage] 内嵌形态（embedded），选中经回调切换；
/// - 「新建对话」= 内存草稿（[AssistantService.newConversationDraft]），
///   首发/加附件才落库（§5.2）——空对话不再出现在列表里；
/// - 打开 Drawer 时刷新列表（在途回合秒数、待审批角标保持新鲜）；
/// - 删除当前对话后回落到新的草稿对话。
class AssistantHomePage extends StatefulWidget {
  const AssistantHomePage({super.key});

  @override
  State<AssistantHomePage> createState() => AssistantHomePageState();
}

class AssistantHomePageState extends State<AssistantHomePage> {
  final _listKey = GlobalKey<ConversationsPageState>();

  /// 当前对话（初始 = 内存草稿）。实例身份即 ChatPage 的 key。
  late Conversation _current =
      AssistantService.instance.newConversationDraft();

  /// ChatPage 的 key 随对话实例走：切换对话 = 重建 State 重新加载。
  late GlobalObjectKey<ChatPageState> _chatKey =
      GlobalObjectKey<ChatPageState>(_current);

  String? _scrollToMessageId;

  /// 供 HomeShell 切页时调用：刷新对话（草稿附件可能被他页追加）与列表。
  Future<void> reload() async {
    await _chatKey.currentState?.reload();
    await _listKey.currentState?.reload();
  }

  void _switchTo(Conversation conv, {String? scrollToMessageId}) {
    // Drawer 是路由式浮层，pop 即关闭（context 在容器层，Drawer 已入栈）。
    Navigator.of(context).pop();
    setState(() {
      _current = conv;
      _chatKey = GlobalObjectKey<ChatPageState>(_current);
      _scrollToMessageId = scrollToMessageId;
    });
  }

  void _newConversation() {
    Navigator.of(context).pop();
    setState(() {
      _current = AssistantService.instance.newConversationDraft();
      _chatKey = GlobalObjectKey<ChatPageState>(_current);
      _scrollToMessageId = null;
    });
  }

  void _onDeleted() {
    setState(() {
      _current = AssistantService.instance.newConversationDraft();
      _chatKey = GlobalObjectKey<ChatPageState>(_current);
      _scrollToMessageId = null;
    });
    unawaitedReload();
  }

  /// 删除/切换后让列表立刻反映（下次打开 Drawer 前已就绪）。
  void unawaitedReload() => _listKey.currentState?.reload();

  @override
  Widget build(BuildContext context) {
    return ChatPage(
      key: _chatKey,
      conversation: _current,
      initialScrollToMessageId: _scrollToMessageId,
      onDeleted: _onDeleted,
      onDrawerChanged: (isOpen) {
        // 每次打开都刷新：在途回合副标题秒数/待审批角标保持新鲜。
        if (isOpen) _listKey.currentState?.reload();
      },
      drawer: Drawer(
        child: ConversationsPage(
          key: _listKey,
          embedded: true,
          onSelect: _switchTo,
          onNewConversation: _newConversation,
          // 2026-12（用户要求）：在对话列表里删除的若是当前打开的对话，
          // 移除其打开状态并切到新的草稿对话（与顶栏删除同一路径）。
          onConversationDeleted: (conv) {
            if (conv.id == _current.id) {
              _onDeleted();
            } else {
              unawaitedReload();
            }
          },
        ),
      ),
    );
  }
}
