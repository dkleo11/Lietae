//
//  PlatformCompat.swift
//  Lietae — iOS / macOS 双平台兼容层
//
//  共享 UI 代码（11k 行）里用了不少只有 iOS 才有的 SwiftUI 修饰符和 UIColor 语义色。
//  这个文件在 macOS 编译时提供同名等价实现，让屏幕代码一行不改就能在 Mac 上编译；
//  全部包在 `#if os(macOS)` 里，iOS 产物和行为完全不受影响。
//

#if os(macOS)
import AppKit
import SwiftUI

// MARK: - 系统色（UIColor 语义 → NSColor 动态色）

/// macOS 上不存在 UIColor，但共享 UI 里 40 多处写 `Color(uiColor: .systemGroupedBackground)`
/// 这类 iOS 语义背景/卡片色。`Color(uiColor:)` 的参数类型是 NSColor，所以把同名静态色
/// 直接挂在 NSColor 上：静态成员按参数类型解析，`.systemGroupedBackground` 自然落到这里。
/// 值映射到 macOS 动态系统色（随浅色/深色自动切换，明暗关系与 iOS 一致）。
extension NSColor {
    /// 分组列表页底色（iOS 灰底）→ macOS 窗口底色
    static var systemGroupedBackground: NSColor { .windowBackgroundColor }
    /// 卡片 / 行底色（比分组底亮一层）
    static var secondarySystemGroupedBackground: NSColor { .controlBackgroundColor }
    /// 极淡填充（胶囊、图标底、进度槽）
    static var tertiarySystemFill: NSColor { NSColor.secondaryLabelColor.withAlphaComponent(0.10) }
}

extension Color {
    init(uiColor: NSColor) { self.init(nsColor: uiColor) }
}

// MARK: - 导航栏标题模式

/// iOS 有 `.inline` 紧凑标题；macOS 窗口标题栏不区分，直接忽略。
enum CompatTitleDisplayMode {
    case automatic, inline, large
}

extension View {
    func navigationBarTitleDisplayMode(_ mode: CompatTitleDisplayMode = .inline) -> some View {
        self
    }
}

// MARK: - 列表样式

/// iOS 的 `.insetGrouped` 分组卡片在 macOS 上对应 `.inset`（同样是分组容器 + 内缩卡片）。
enum CompatListStyle {
    case insetGrouped
}

extension View {
    func listStyle(_ style: CompatListStyle) -> some View {
        self.listStyle(InsetListStyle())
    }
}

// MARK: - 键盘类型（macOS 无软键盘，硬件键盘直接输入）

enum CompatKeyboardType {
    case numberPad
}

extension View {
    func keyboardType(_ type: CompatKeyboardType) -> some View {
        self
    }
}

// MARK: - 工具栏位置

extension ToolbarItemPlacement {
    /// iOS 17 顶部左 / 右 → macOS 导航区 / 主操作区
    static var topBarLeading: ToolbarItemPlacement { .navigation }
    static var topBarTrailing: ToolbarItemPlacement { .primaryAction }
}

// MARK: - 选择器样式

/// iOS 的滚轮选择器在 macOS 上是下拉菜单。
enum CompatPickerStyle {
    case wheel
}

extension View {
    func pickerStyle(_ style: CompatPickerStyle) -> some View {
        self.pickerStyle(MenuPickerStyle())
    }
}

#endif
