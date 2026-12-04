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
- **月计划**：月历视图、周入口、月计划与月总结批注，左右滑动切换月份
- **周计划**：一周七天的计划要点与完成情况概览，本周统计与周总结，左右滑动切换周次
- **日页**：日计划要点（可勾选）、06:00–23:00 时间轴（左列计划、右列实况色条）、当日各分类目标进度、晨间日志与夜晚总结
- 时间轴行内可直接安排计划时间或补录记录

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

### 数据管理

- 本地 JSON 备份与恢复，支持通过「文件」App 导出导入
- Excel 历史数据导入：兼容「时间日志」类应用导出的 xlsx 文件，合并式导入、重复执行幂等
- iCloud 数据同步（文件中转方式）：通过用户授权的 iCloud Drive 文件夹维护全量快照，多设备间按记录时间戳三方合并；无需付费开发者账号
- 数据安全：数据库结构不兼容时不删除原文件，自动归档后重建，历史数据始终保留

### 隐私

Lietae 不包含任何遥测、统计上报或第三方网络请求。所有数据默认仅存储在设备本地；系统日历同步与 iCloud 同步均为可选功能，默认关闭，开启后也仅访问用户明确授权的数据。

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

本项目以 [MIT License](LICENSE) 开源。
