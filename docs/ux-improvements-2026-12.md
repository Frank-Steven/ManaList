# UX 与工程改进方案（2026-12）

> 状态：草案 v1（2026-12-02）
> 来源：代码评审结论 + 用户反馈 7 条。每条均标注对应代码现状（文件:行），改造按里程碑 M1–M4 排序，M1 内全部为低风险高收益项。
> 约束：沿用项目惯例——改动配 widget/unit 测试；文案与口径如实；注释说明「为什么」。

---

## 0. 横切：设计令牌（Design Tokens）

**问题**：全仓 148 处硬编码 `fontSize:`（12 / 11.5 / 12.5 / 13 混用），TextTheme 仅被引用约 38 处；间距、圆角、右缘缩进均为散落魔法数。这是下面第 3 条（右缘不齐）和第 2 条（弹层样式各异）的总根源。

**方案**：
- 新增 `mobile/lib/ui/shared/app_tokens.dart`（或 ThemeExtension）：
  - `AppSpacing`：4 / 8 / 12 / 16 / 20；
  - `AppText`：caption(11.5) / body(13) / bodyLarge(15) / title(16)，统一挂 `FontFeature.tabularFigures()`；
  - `kEdgeMargin = 16`：所有页面级内容距屏幕边缘的统一值；
  - `kListTrailingInset`：列表项 trailing 控件的视觉右缘规则（见 §3）。
- 不做一次性大扫除式替换：每个里程碑触到哪个页面，就把哪个页面收敛到令牌上，避免巨型 diff。

---

## 1. FAB 收敛（反馈不一致 + 多余）

**现状**：
- `library_page.dart:113` 按分区切换 FAB 语义：消息→「手动添加」、笔记→「新建笔记本」、文件→「导入文件」；
- 任务页（`tasks_page.dart:161`）FAB 创建任务；对话列表页（`conversations_page.dart:539`）FAB 新建对话；
- 三者点击反馈不一致：有的开新页面、有的开底部抽屉、有的弹输入框。

**方案**：
- **删除**消息分区与文件分区的 FAB（用户判定为多余）：「手动添加」与「导入文件」上收为各自分区 AppBar 的 action 图标（归档箱已在 AppBar，同列）。
- **保留**任务页 FAB 与（改造后的）助理对话入口，但立下规范：**FAB 只承载页面级唯一主创建动作，行为一律为「进入创建流程」，禁止弹菜单**；菜单类操作一律 AppBar 或列表项三点。
- 笔记分区「新建笔记本」同样上收 AppBar，库页 FAB 整体移除。

**验证**：四个主 Tab 截图走查 + widget 测试断言消息/文件分区无 FAB。

---

## 2. 文件页交互语义 + 底部弹层溢出根治

**现状**：
- `files_page.dart:1095`：点击文件本体弹出的是**操作菜单**（`_showActions`），「打开」只是菜单里的一项——语义颠倒；
- `_showActions`（`files_page.dart:729`）用 `Column(mainAxisSize: min)` 纵向堆 7 个 ListTile，**不可滚动**——小屏或横屏下必然溢出（Flutter RenderFlex overflow 报错的来源）；同类写法散布全仓 20+ 处 `showModalBottomSheet`。

**方案**：
1. **点击语义对调**：点击文件 = 预览/打开（`_open`）；三点按钮 = 操作菜单。多选态、pick 模式行为不变。文件夹行同理（点击进入，三点出菜单——现状已正确，仅文件行需改）。
2. **统一弹层封装** `showAppActionSheet`（放 `ui/shared/`）：
   - `isScrollControlled: true` + 内容约束最大高度（屏高 60%）+ `SingleChildScrollView`，从结构上**不可能**再溢出；
   - 统一 drag handle、SafeArea、内边距（接 §0 令牌）；
   - 全仓菜单型 `showModalBottomSheet` 逐页迁移（文件页优先），迁移完在 lint 或代码评审清单中禁止新增裸 `Column` 弹层。

**验证**：widget 测试构造矮屏（如 320pt 高）打开文件菜单断言无 overflow 异常；点击文件行的行为测试从「弹菜单」改为「打开」。

---

## 3. 右缘对齐统一

**现状**（用户反馈 + 代码核实）：
- 笔记/文件页三点按钮视觉上偏左：`ListTile` 默认 `contentPadding` 16 + `IconButton` 自带约 8dp 内边距，几何右缘与视觉右缘不一致，且各页取值不一；
- 任务视图底部面板的时间指示靠「左侧对齐 + 固定留白」实现，而非从右缘对齐；
- 对话页胶囊行（`ReasoningPillRow` 右端 `ContextMeter`）右缘口径与其他页不一致。

**方案**：
- 在 §0 令牌中定义唯一规则：**所有列表项/工具行的末位控件，视觉右缘距屏幕 kEdgeMargin(16)**。实现上用 `IconButton` 负 margin 抵消自带内边距（Material 官方做法），或自定义紧凑 IconButton；全 App 二选一，写进令牌注释。
- 任务底部面板时间指示：改为 `Row` + `Spacer()` / `MainAxisAlignment.end` 从右缘推出，删除固定宽度留白。
- 逐页排查清单：笔记列表、文件列表、任务底部面板、对话页胶囊行、消息分组头。每页改造时替换为令牌值。

**验证**：widget 测试断言关键行末位控件的 `globalPosition.dx + width` 与屏宽差值在容差内（已有同类断言先例：context_meter 的定位 key 测试）。

---

## 4. 导航方向感与返回栈

**现状**：
- 主 Tab 切换固定「右→左 12px 滑入」（`main.dart:442` `_TabVisibility`），与目标页的相对位置无关——在右侧页切到左侧页时方向感是反的；
- 对话搜索是**页内模式**（`conversations_page.dart:425` `_setSearching`）：从搜索结果进入对话页再返回，落在搜索态已清空的列表上，无法「返回回到搜索」；
- 类似的页内模式还有：文件页进入子文件夹、消息归档页——返回层级全靠页内状态，系统返回键语义模糊。

**方案**：
- **Tab 切换方向**：`HomeShell` 记录上次 index，把「目标在左/右」传入 `_TabVisibility`，滑入方向 = 目标页相对方向（向左切 → 新页从左侧 12px 滑入）。无方向变化（首次构建）时不位移只淡入。
- **搜索改路由**：对话搜索从页内模式改为 `Navigator.push` 独立搜索页（保留搜索词与结果在自身 State 内）——返回键天然回到搜索结果，再返回回到对话结构首页。验收场景：搜索 → 进对话 → 返回 → 仍在搜索结果页。
- **页内层级梳理**：文件子文件夹、归档页统一评估是否同样路由化；二级页转场统一（Material 默认 sharedAxis 即可，不另造轮子）。

**验证**：搜索-进入-返回的集成级 widget 测试（搜索词保留）；Tab 左右切换方向的 pump 测试。

---

## 5. 助理页结构重构（主页 = 对话，列表 = 菜单）

**现状**：
- 助理 Tab 主页是对话列表（`conversations_page.dart`），对话页是 push 出来的二级页；
- `_newConversation`（`conversations_page.dart:276`）点 FAB 立即 `createConversation()` 落库——**空对话永久留存**；
- 待确认提案以卡片内联在消息流里（`chat_page.dart:1718` `_buildProposalCard`），回合状态条 `TurnActivityBar` 固定在消息流与输入栏之间（`chat_page.dart:1199`）。

**方案**：
1. **结构反转**：助理 Tab 主页直接是「当前对话页」（无当前对话时 = 空态新对话页）；对话列表降级为切换入口——AppBar 左侧菜单按钮开 Drawer（或顶部下拉），内含搜索入口与对话列表。`HomeShell` 的 `_assistantKey` 从 `ConversationsPage` 换成对话容器页。
2. **空对话不落库**：`createConversation` 改为内存态创建，**首条消息发出时才 insert**（需处理 `draft_attachments` 挂 conversation id 的依赖：草稿附件改挂内存草稿对象，随首发一并落库）。兜底：对话列表加载时清理「零消息且超过 24h」的残留会话，双保险。
3. **提案托盘（ProposalTray）**：在胶囊行（模型/思考强度/上下文）**上方**新增常驻提案条：
   - 有待确认提案时显示「N 项待确认 · 摘要」可展开为审批列表（复用 `ProposalCard`），审批动作原地完成；
   - 消息流内不再内联提案卡片（历史已审批的保留在流内作为记录）。
4. **Agent 状态区**：`TurnActivityBar` 与提案托盘合并为一条「Agent 状态区」，承载：当前阶段（思考/工具/生成）、已完成步骤、**任务规划与进度**（助理产出计划时展示 checklist 与完成度）。计划数据先以工具回注结构化提案承载，UI 先行渲染，后续再扩展专门通道。

**验证**：空对话不产生 DB 行的 unit 测试；提案托盘出现/审批/消失的 widget 测试；结构反转后既有 chat_page 测试全部保持绿色。

---

## 6. 附件展示直观化

**现状**：草稿附件与消息附件均以 chip/卡片行展示（`attachment_cards.dart`）；图片只在卡片缩略图里出现（`attachment_cards.dart:148` 有 `Image.file`，但尺度小、非正文内联），文件与图片的展示形态区分度低。

**方案**：
- **图片**：在消息气泡/附件区**直接渲染缩略图**（圆角 8、最大高 160dp、等比裁剪）；点击进全屏预览页（Hero 转场 + 双指缩放 + 导出/分享）。多图横排可滑动。
- **文件**：统一为附件列表行（类型图标 + 文件名 + 大小/失效标注），一行一个，可点击打开——替代现在的卡片堆叠。
- 草稿附件行与已发送附件**同一套渲染组件**，区别只在草稿态带删除按钮。

**验证**：图片附件渲染与点击预览的 widget 测试；失效文件（B29 标注）在新形态下的展示测试。

---

## 7. 横屏与宽屏适配

**现状**：全仓 `OrientationBuilder` **0 处**；弹层溢出（§2）在横屏下是重灾区；网格列数、消息区宽度均写死竖屏假设。

**方案**（用宽度断点而非 Orientation，天然兼容折叠屏/分屏）：
- 断点：`<600 compact`、`600–840 medium`、`≥840 expanded`（Material 3 窗口级别），工具函数放 `ui/shared/`。
- **Phase 1（随 M1 落地）**：弹层统一封装（§2）+ 网格列数按宽度计算（`files_page` grid）——先保证横屏**不报错、不溢出**。
- **Phase 2（M3–M4）**：关键页宽屏布局：
  - 对话页：消息区 `ConstrainedBox(maxWidth: 720)` 居中，输入栏同宽；
  - 文件页/库页：宽屏双栏（左文件夹树 `folder_tree.dart` 常驻 + 右文件列表）；
  - 任务视图：日/周视图横屏加宽时间轴，底部面板改侧栏。
- 系统层面：确认 `android:configChanges` 与 manifest 未锁竖屏（如已锁 `portrait`，解除并回归验证）。

**验证**：各关键页在 840pt 宽下的 golden/布局测试；横屏打开全部弹层无 overflow。

---

## 8. 工程债（评审结论，随里程碑顺带偿还）

| 项 | 位置 | 时机 |
|---|---|---|
| 迁移按版本拆出 | `database.dart`（2832 行，16 个迁移与查询同文件） | M2 |
| 消息列表改 `ListView.builder` | `chat_page.dart:1281` | M3（动消息流时顺带） |
| `messages_page.dart`（2013 行）组件化拆分 | 库页改造（§1）触及该页时 | M1–M2 |
| GlobalKey 穿透刷新 → 显式状态层 | `main.dart:328` `_reloadTab` | 暂缓，仅在新结构（§5）落地时评估 |
| 依赖升级（37 个包有新版本） | `pubspec.yaml` | 独立批次，不混入 UX 改动 |

---

## 里程碑

- **M1（一致性修复，约 1 周量级）**：§0 令牌落地 + §1 FAB 收敛 + §2 点击语义与弹层封装 + §3 右缘统一。全部低风险，逐页推进。✅ 已完成（caf996c）
- **M2（导航与结构）**：§4 方向感与搜索路由化 + §5.1/5.2 助理页结构反转与空对话治理。✅ 已完成（实施说明：§4 搜索随 §5.1 抽屉化消解——列表不再 push 对话页，选中即切换并携带命中定位，「返回回不到搜索」在结构上不存在）
- **M3（助理体验）**：§5.3/5.4 提案托盘与 Agent 状态区 + §6 附件渲染与图片预览 + 消息流 builder 化。✅ 已完成（实施说明：附件直排替代纸牌堆叠——图片缩略图直接渲染 + 文件列表行；TurnActivityBar 闲时待确认职责移交 ProposalTray；builder 化需配 findChildIndexCallback 保 B34 element 身份。任务规划 checklist 渲染待后续数据源落地）
- **M4（宽屏）**：§7 Phase 2 全面铺开 + 工程债收尾。✅ 已完成（manifest 未锁竖屏且 configChanges 完备、无需改动；新增 breakpoints.dart 宽度断点、文件页网格列数按宽度、对话页 720dp 阅读限宽居中；database.dart 迁移链拆出为 database_migrations.dart（2832→2398 行，export 保持调用方零改动）。宽屏双栏/任务侧栏与 messages_page 拆分留作后续）

每个里程碑单独成 PR 串（沿用 fix/* 分支惯例），验收以「测试全绿 + 真机走查清单」为准。
