import 'package:flutter/material.dart';

import '../../services/app_ui_state.dart';
import '../messages/messages_page.dart';
import '../notes/notes_page.dart';
import 'files_page.dart';

/// v3 阶段 3「库」页容器（design-v3 §3.1）：顶部三分区切换「消息 / 笔记 / 文件」，
/// 首次默认「消息」分区（带未处理数角标的采集入口）。
///
/// ui-structure §3/§6.1 收编后：整屏唯一 AppBar 由本页持有（标题「库」，
/// TabBar 收进 AppBar.bottom），三个分区页不再带 AppBar；分区级操作上收
/// 进 AppBar actions，按分区分显隐。
/// 2026-12（用户定稿）：笔记/文件分区的主创建回到**右下角悬浮按钮**
/// （新建笔记本 / 导入文件，FAB 由分区页自渲染），AppBar 不再放这两个入口，
/// 分区内的同功能按钮（面包屑「导入文件」等）一并移除；
/// 消息分区保留「手动添加 / 已归档」两个 action。
/// 当前分区与 [AppUiState.librarySection] 双向同步，别处（如 AI 横幅）
/// 可通过 AppUiState.openLibrary 定位分区。
class LibraryPage extends StatefulWidget {
  const LibraryPage({super.key});

  @override
  State<LibraryPage> createState() => LibraryPageState();
}

class LibraryPageState extends State<LibraryPage>
    with SingleTickerProviderStateMixin {
  late final TabController _tab;

  final _notesKey = GlobalKey<NotesPageState>();
  final _messagesKey = GlobalKey<MessagesPageState>();
  final _filesKey = GlobalKey<FilesPageState>();

  @override
  void initState() {
    super.initState();
    _tab = TabController(
      length: 3,
      vsync: this,
      initialIndex: AppUiState.instance.librarySection,
    );
    _tab.addListener(_onTabChanged);
    AppUiState.instance.addListener(_syncSectionFromState);
  }

  @override
  void dispose() {
    AppUiState.instance.removeListener(_syncSectionFromState);
    _tab.removeListener(_onTabChanged);
    _tab.dispose();
    super.dispose();
  }

  /// 用户切分区 → 回写 AppUiState（messagesVisible 等判定依赖它）；
  /// setState 驱动 AppBar actions / FAB 按分区分显隐。
  void _onTabChanged() {
    if (_tab.indexIsChanging) return;
    AppUiState.instance.setLibrarySection(_tab.index);
    setState(() {});
  }

  /// 外部（AppUiState.openLibrary）请求定位分区 → 驱动 TabController。
  void _syncSectionFromState() {
    if (!mounted) return;
    final target = AppUiState.instance.librarySection;
    if (target != _tab.index) _tab.animateTo(target);
  }

  /// 供底部导航切页时调用：刷新当前分区。
  Future<void> reload() async {
    switch (_tab.index) {
      case AppUiState.librarySectionNotes:
        await _notesKey.currentState?.reload();
      case AppUiState.librarySectionMessages:
        await reloadMessages();
      case AppUiState.librarySectionFiles:
        await _filesKey.currentState?.reload();
    }
  }

  /// AI 横幅等需要单独刷消息列表的入口。
  Future<void> reloadMessages() async =>
      _messagesKey.currentState?.reload();

  /// 分区主操作（2026-12 用户定稿）：笔记/文件分区的主创建走分区页自带的
  /// 右下角 FAB，AppBar 不再放；消息分区保留「手动添加 / 已归档」。
  List<Widget> _buildActions() {
    return switch (_tab.index) {
      AppUiState.librarySectionMessages => [
          IconButton(
            tooltip: '手动添加',
            icon: const Icon(Icons.add),
            onPressed: () => _messagesKey.currentState?.addManually(),
          ),
          // 分区级操作上收（ui-structure §3）：归档箱仅消息分区显示。
          IconButton(
            tooltip: '已归档',
            icon: const Icon(Icons.archive_outlined),
            onPressed: () => _messagesKey.currentState?.openArchived(),
          ),
        ],
      _ => const [],
    };
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('库'),
        actions: _buildActions(),
        bottom: TabBar(
          controller: _tab,
          tabs: [
            // 消息分区是采集入口，带未处理数角标（与底部导航「库」同源）。
            Tab(
              child: AnimatedBuilder(
                animation: MessageBadges.instance,
                builder: (context, _) {
                  final pending = MessageBadges.instance.pending;
                  return Badge(
                    isLabelVisible: pending > 0,
                    label: Text(pending > 99 ? '99+' : '$pending'),
                    child: const Text('消息'),
                  );
                },
              ),
            ),
            const Tab(text: '笔记'),
            const Tab(text: '文件'),
          ],
        ),
      ),
      body: TabBarView(
        controller: _tab,
        children: [
          MessagesPage(key: _messagesKey),
          NotesPage(key: _notesKey),
          FilesPage(key: _filesKey),
        ],
      ),
    );
  }
}
