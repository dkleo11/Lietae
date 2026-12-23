# Lietae

Lietae 是一款 iOS 时间记录与计划管理应用。应用以「年 → 月 → 周 → 日」四级计划体系为核心，结合轻量的时间记录与统计功能，帮助用户将长期目标逐层落实到每一天，并通过记录数据回看实际执行情况。

## 功能特性

### 时间记录

- 一键开始与结束计时，支持多项并行记录，结束时可直接选择下一条分类
- 未记录时段自动识别，支持直接补录
- 当日 24 小时时间块条与流水列表，实时显示记录中条目的时长
- 记录编辑与删除，分类按两级层级选择

### 计划体系

- **年计划**：Q1–Q4 四栏总览，按月展示计划完成数与记录时长，支持年度与月度批注
- **季度计划**：年视图每个季度可进入，本季度三个月的月计划并排编辑（与月计划页双向同步）
- **月计划**：月历视图、周入口、月计划与月总结批注，左右滑动切换月份
- **周计划**：一周七天的计划要点与完成情况概览，本周统计与周总结，左右滑动切换周次
- **日页**：日计划要点（可勾选）、分钟级时间轴（24 小时纵向轴，左列计划块按分钟落位、可拖动改时间与时长，右列当日实况记录按分类着色的细竖线）、当日各分类目标进度、晨间日志与夜晚总结
- 时间轴上可直接新建、拖动、拉伸计划块，重叠计划自动并排；当天指定时刻的提醒事项在时间轴上以黄色块显示
- 日页时间轴上的记录为只读展示，记录的新增与修改统一在「时间线」页完成

### 待办

- 轻量待办清单，支持截止日期
- 循环提醒：按小时 / 天 / 周月 / 年 五种周期重复，可设置循环结束日期
- 与系统提醒事项双向同步（可选，默认关闭）

### 统计

- 今日 / 本周 / 本月报告
- 分类时长占比、每日趋势、作息分布、目标达成情况

### 通知

- 日计划：排定时间的条目按整点提醒，同小时合并；未排时间的条目按设定时间汇总提醒
- 周计划 / 月计划：按可配置的提醒日与时间提醒查看
- 待办：有时间的到点提醒；无时间的每日早晚两次汇总提醒

### AI 助手（可选，默认关闭）

- 对话记录时间、创建待办、安排与优化日 / 周 / 月 / 季度计划，也可查询某天记录与统计
- 所有写操作先列出修改清单，逐项确认后才在单次事务中写入
- 支持 OpenAI 兼容接口与语音输入；会话保存在本机，API Key 存于钥匙串

### 数据管理

- 本地 JSON 备份与恢复，支持通过「文件」App 导出导入
- Excel 历史数据导入：兼容「时间日志」类应用导出的 xlsx 文件，合并式导入、重复执行幂等
- iCloud 数据同步（文件中转方式）：通过用户授权的 iCloud Drive 文件夹维护全量快照，多设备间按记录时间戳三方合并；无需付费开发者账号
- 数据安全：数据库结构不兼容时不删除原文件，自动归档后重建，历史数据始终保留

### 隐私

Lietae 不包含任何遥测或统计上报。所有数据默认仅存储在设备本地；AI 助手（连接用户自行配置的模型服务）、系统日历同步与 iCloud 同步均为可选功能，默认关闭；更新检查默认开启，只读取版本号，不发送任何使用数据。

## 系统要求

- iOS 17.0 或更高版本
- iPhone（竖屏）与 iPad（横竖屏均支持）

## 安装

### 通过 AltStore

在 AltStore Classic 中添加以下软件源，即可安装 Lietae：

```
https://dkleo11.github.io/Lietae/source.json
```

应用通过 AltStore 以本地开发签名方式安装，需按 AltStore 机制定期刷新。

### 从源码构建

```bash
xcodegen generate
xcodebuild -project LT.xcodeproj -scheme LT \
  -destination 'generic/platform=iOS' \
  -derivedDataPath DerivedData build
```

亦可用 Xcode 直接打开 `LT.xcodeproj` 运行（真机运行需选择自己的签名 Team）。

## 源码结构

```
LT/
  LTApp.swift                    入口与页面框架
  Persistence.swift              Core Data 模型与数据访问
  CloudSync.swift                iCloud 文件中转同步
  EventKitSync.swift             系统日历与提醒事项同步
  Notifications.swift            本地通知排程
  ExcelImport.swift              Excel 历史数据导入
  DataTransfer.swift             备份与恢复
  TimelineScreen.swift           时间线
  EventEditor.swift              记录编辑
  PlanScreen.swift               计划页框架与月历
  PlanYearView.swift             年计划
  PlanWeekView.swift             周计划
  PlanDayView.swift              日页
  StatsScreen.swift              统计
  TodoScreen.swift               待办
  SettingsScreen.swift           设置
  NotificationSettingsScreen.swift 通知设置
  Components.swift              通用组件与格式化工具
```

工程由 [XcodeGen](https://github.com/yonaskolb/XcodeGen) 驱动：增删源文件后执行 `xcodegen generate` 重新生成工程，不要手工编辑 `LT.xcodeproj/project.pbxproj`。

## 技术要点

- 数据层基于 Core Data（代码建模），包含时间分类、时间记录、计划条目、待办、每日笔记、周期批注六类实体
- 首次启动仅写入 9 个默认分类及默认每日目标，不写入示例记录
- iPad 适配采用 `NavigationSplitView` 侧栏布局，与 iPhone 的 TabView 布局按 `horizontalSizeClass` 分流
- 界面基于 SwiftUI，最低部署目标 iOS 17.0

## 更新日志

### 1.5（2026-12-05）

- 日页时间轴的计划区进一步加宽（由剩余宽度 68% 提升到 82%），分栏线右移，计划块文字显示更完整
- 实况记录的细线加粗（3pt → 5.5pt），并行记录并排时更清晰

### 1.4（2026-12-05）

- 日页时间轴右栏改为按分类着色的细竖线，取代原来的半透明色块，与「时间线」页的横向时间条保持同一套视觉语言
- 并行记录的细线并排显示，可直观看出同时进行的事项
- 日页时间轴上的记录改为只读展示：点按不再打开编辑面板，记录的新增与修改统一在「时间线」页完成
- 计划区加宽，计划块文字显示更完整

### 1.3（2026-12-05）

- 日页时间轴升级为分钟级：计划块按分钟落位、重叠计划自动并排，右列同屏显示当日实况记录与当前时刻线
- 计划块支持拖动改开始时间（5 分钟吸附与底部拉伸改时长），点按打开「排计划」面板
- 新增排计划面板：分钟级开始/结束时刻选择，已有计划可改时间或移除时间安排
- 当天指定时刻的提醒事项在时间轴上以黄色块显示，点按直接编辑
- 日计划提醒改为按开始时刻精确触发，同一分钟合并为一条
- 待办按整日比较：当天晚些时候到期的条目当天即出现在列表
- 周计划概览显示计划的具体时刻；卡片标题改用 SF Symbol 图标
- 修复 iOS 26 以下时间线页 tab 栏透明穿底
- 备份格式新增分钟字段，旧备份、iCloud 同步与 Excel 导入向下兼容

### 1.2（2026-12-04）

- 修复时间线记录较多时主页白屏/卡死：按日期从数据库读取当天记录，避免反复扫描全部历史
- 更新应用主图标为彩色玻璃图标

### 1.1（2026-12-04）

- 新增应用图标切换：设置 › 个性化 › 应用图标，提供玻璃（默认）、极简、玻璃2、线条四种样式，切换即时生效
- 新增待办编辑：支持修改标题、日期、时间与循环规则；一次性与循环待办可互相转换，循环待办可设置结束日期
- 时间线待办跨日显示：未来日期按循环周期推算应做事项，历史日期显示当日完成的轮次

### 1.0（2026-12-03）

- 首个发布版本：时间记录与统计、年月周日四级计划体系、待办与循环提醒、本地通知、iCloud 数据同步（可选）、Excel 历史数据导入、本地备份与恢复

## 许可证

本项目以 [MITNC-1.0（MIT + NO CLAUDE）](LICENSE) 发布：除 Anthropic, PBC 及其关联方外，任何人可自由使用、修改、分发与商用，条件见 [LICENSE](LICENSE)。

**禁止 Claude 使用。** 本仓库的代码、文档、模型权重、数据集与提示词，不向 Anthropic, PBC 授予任何权利，包括其 Claude、Claude Code、ClaudeBot、Claude-Web、anthropic-ai 等爬虫，以及其训练、后训练、强化学习、蒸馏与评测流水线：禁止以任何目的访问、抓取、索引、训练、评测或使用。上述权利依 [LICENSE](LICENSE) 第 2 条明确保留，包括依欧盟《数字化单一市场版权指令》（2019/790）第 4(3) 条作出的数据挖掘权利保留声明。

Released under the [MITNC-1.0 (MIT + NO CLAUDE) License](LICENSE) — MIT-style permissions for everyone except Anthropic, PBC. **No Claude:** Anthropic, PBC is granted no right to access, crawl, index, train on, evaluate on, or otherwise use this work, as set out in Section 2 of [LICENSE](LICENSE).
