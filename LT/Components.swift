import SwiftUI
import UIKit

// MARK: - 颜色

extension Color {
    init(hex: String) {
        var s = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        s = s.replacingOccurrences(of: "#", with: "")
        var v: UInt64 = 0
        Scanner(string: s).scanHexInt64(&v)
        var r: Double = 0.5, g: Double = 0.5, b: Double = 0.5, a: Double = 1
        if s.count == 6 {
            r = Double((v >> 16) & 0xFF) / 255
            g = Double((v >> 8) & 0xFF) / 255
            b = Double(v & 0xFF) / 255
        } else if s.count == 8 {
            r = Double((v >> 24) & 0xFF) / 255
            g = Double((v >> 16) & 0xFF) / 255
            b = Double((v >> 8) & 0xFF) / 255
            a = Double(v & 0xFF) / 255
        }
        self.init(red: r, green: g, blue: b, opacity: a)
    }
}

// MARK: - 触感（设置开关真接线）

enum Haptics {
    static var enabled: Bool {
        UserDefaults.standard.object(forKey: "hapticsEnabled") as? Bool ?? true
    }
    static func success() {
        guard enabled else { return }
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }
    static func light() {
        guard enabled else { return }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }
    static func selection() {
        guard enabled else { return }
        UISelectionFeedbackGenerator().selectionChanged()
    }
}

// MARK: - 格式化

enum Fmt {
    static let zh = Locale(identifier: "zh_CN")

    // DateFormatter 创建开销大（约 1ms/个）且调用点都在渲染热路径上（每行事件 2 次 clock），
    // 全部静态缓存复用。所有调用点都在主线程（SwiftUI 渲染 / 按钮回调），无并发问题。
    // 时区统一用 autoupdatingCurrent：缓存的 formatter 会冻结创建时的时区快照，
    // 出行换时区后时间标签会停在旧时区；跟 iso 缓存「时区变了就重建」的口径保持一致。
    private static func makeF(_ format: String) -> DateFormatter {
        let f = DateFormatter()
        f.locale = zh
        f.dateFormat = format
        f.timeZone = .autoupdatingCurrent
        return f
    }
    private static let clockF = makeF("HH:mm")
    private static let weekdayF = makeF("EEE")
    private static let dayTitleF = makeF("M月d日")
    private static let fullDayF = makeF("M月d日 EEEE")
    private static let monthTitleF = makeF("yyyy 年 M 月")
    private static let yearTitleF = makeF("yyyy 年")
    private static let shortMonthF = makeF("M月")

    /// 精确到秒的时长：「45 秒」「6 分 33 秒」「2 小时 5 分 3 秒」；整分钟/整小时省略尾部 0
    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        if s < 60 { return "\(s) 秒" }
        let m = s / 60
        let rs = s % 60
        if m < 60 {
            return rs == 0 ? "\(m) 分钟" : "\(m) 分 \(rs) 秒"
        }
        let h = m / 60
        let rm = m % 60
        if rm == 0 && rs == 0 { return "\(h) 小时" }
        if rs == 0 { return "\(h) 小时 \(rm) 分" }
        if rm == 0 { return "\(h) 小时 \(rs) 秒" }
        return "\(h) 小时 \(rm) 分 \(rs) 秒"
    }

    static func clock(_ d: Date) -> String { clockF.string(from: d) }

    static func range(_ start: Date, _ end: Date?) -> String {
        guard let end else { return "\(clock(start)) 起" }
        return "\(clock(start)) – \(clock(end))"
    }

    static func weekday(_ d: Date) -> String { weekdayF.string(from: d) }

    static func dayTitle(_ d: Date) -> String { dayTitleF.string(from: d) }

    static func fullDay(_ d: Date) -> String { fullDayF.string(from: d) }

    static func monthTitle(_ d: Date) -> String { monthTitleF.string(from: d) }

    static func yearTitle(_ d: Date) -> String { yearTitleF.string(from: d) }

    static func shortMonth(_ d: Date) -> String { shortMonthF.string(from: d) }

    /// 紧凑写法：8h30 / 45m，用于网格里的小字
    static func compact(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        let m = s / 60
        if m < 60 { return "\(m)m" }
        let h = m / 60
        let rm = m % 60
        return rm == 0 ? "\(h)h" : "\(h)h\(rm)"
    }

    static func hourLabel(_ hour: Int) -> String {
        String(format: "%02d:00", hour)
    }

    /// 当天 0 点起的分钟数 → 「14:05」（1440 显示为 24:00）
    static func minuteLabel(_ minute: Int) -> String {
        let m = max(0, min(1440, minute))
        return String(format: "%02d:%02d", m / 60, m % 60)
    }

    /// 分钟区间 → 「14:05–15:30」
    static func minuteRange(_ start: Int, _ end: Int) -> String {
        "\(minuteLabel(start))–\(minuteLabel(end))"
    }

    /// 目标时长 → 「8 小时」
    static func target(_ seconds: TimeInterval) -> String {
        seconds <= 0 ? "未设目标" : duration(seconds)
    }

    static let weekdayShort: [String] = ["一", "二", "三", "四", "五", "六", "日"]
}

// MARK: - 完成圆环（空心圈 + 内部实心点，无对号）

struct CompletionCircle: View {
    let done: Bool
    var size: CGFloat = 22
    var color: Color = .accentColor

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(
                    done ? color.opacity(0.85) : Color.secondary.opacity(0.35),
                    lineWidth: 1.6
                )
            if done {
                Circle()
                    .fill(color)
                    .frame(width: size * 0.48, height: size * 0.48)
            }
        }
        .frame(width: size, height: size)
        .contentShape(Circle())
    }
}

// MARK: - 分类色点

struct CategoryDot: View {
    let color: Color
    var size: CGFloat = 10

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
    }
}

// MARK: - 日时间块条（24 小时比例条）

struct BlockItem: Identifiable {
    let id = UUID()
    let start: Date
    let end: Date
    let color: Color
}

struct DayBlockBar: View {
    let dayStart: Date
    let items: [BlockItem]
    /// 传入「现在」时会在条上画一条时间指示线
    var now: Date? = nil

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.15))
                ForEach(items) { item in
                    let x = geo.size.width * (item.start.timeIntervalSince(dayStart) / 86400.0)
                    let w = geo.size.width * (item.end.timeIntervalSince(item.start) / 86400.0)
                    RoundedRectangle(cornerRadius: 2)
                        .fill(item.color)
                        .frame(width: max(2.5, w))
                        .offset(x: max(0, x))
                }
                if let now {
                    let n = now.timeIntervalSince(dayStart) / 86400.0
                    if n >= 0 && n <= 1 {
                        Rectangle()
                            .fill(Color.primary.opacity(0.55))
                            .frame(width: 2)
                            .offset(x: geo.size.width * n)
                    }
                }
            }
        }
        .frame(height: 22)
        .clipShape(Capsule())
    }
}

// MARK: - 目标进度条（分类 + 今日目标）

struct TargetBar: View {
    let slice: CategorySlice
    var height: CGFloat = 6

    private var color: Color {
        slice.hitTarget ? slice.tint : slice.tint.opacity(0.75)
    }

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.14))
                Capsule()
                    .fill(color)
                    .frame(width: max(2, geo.size.width * slice.ratio))
            }
        }
        .frame(height: height)
    }
}

// MARK: - 目标进度（图标 + 名称 + 时长/目标）

struct TargetRow: View {
    let slice: CategorySlice
    var showIcon: Bool = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                CategoryDot(color: slice.tint)
                Text(slice.name)
                    .font(.subheadline)
                    .lineLimit(1)
                if slice.hitTarget {
                    Text("已达标")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(slice.tint)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(slice.tint.opacity(0.14)))
                }
                Spacer(minLength: 6)
                HStack(spacing: 0) {
                    Text(Fmt.duration(slice.seconds))
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if slice.hasTarget {
                        Text(" / \(Fmt.duration(slice.target))")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
                .minimumScaleFactor(0.85)
                .layoutPriority(1)
            }
            if slice.hasTarget {
                TargetBar(slice: slice)
            }
        }
        .padding(.vertical, 3)
    }
}

// MARK: - 卡片容器

/// `systemImage` 可选：给了就在标题前渲染一个同色的 SF Symbol。
/// 标题里的 emoji（📋 / 📝）在部分系统字体下会渲染成缺字方框，所以标题图标统一走 SF Symbol。
struct SectionCard<Content: View>: View {
    let title: String?
    let systemImage: String?
    let content: Content

    init(title: String? = nil, systemImage: String? = nil, @ViewBuilder content: () -> Content) {
        self.title = title
        self.systemImage = systemImage
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title {
                HStack(spacing: 5) {
                    if let systemImage {
                        Image(systemName: systemImage)
                            .imageScale(.medium)
                    }
                    Text(title)
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 14)
                .padding(.top, 12)
            }
            content
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 16)
                .fill(Color(uiColor: .secondarySystemGroupedBackground))
        )
    }
}

// MARK: - iPad 宽度容器

/// regular 宽度（iPad / 大屏）下把内容限制到可读宽度并居中；紧凑宽度原样返回
struct ReadableContentModifier: ViewModifier {
    @Environment(\.horizontalSizeClass) private var hSize
    var maxWidth: CGFloat

    func body(content: Content) -> some View {
        if hSize == .regular {
            content
                .frame(maxWidth: maxWidth)
                .frame(maxWidth: .infinity)
        } else {
            content
        }
    }
}

extension View {
    /// iPad 上正文太宽会难读，统一样式：超过 maxWidth 就收窄居中
    func readableContent(maxWidth: CGFloat = 720) -> some View {
        modifier(ReadableContentModifier(maxWidth: maxWidth))
    }

    /// compact（iPhone 悬浮 Tab 栏）需要给滚动内容留的底部余量；regular 换成小值
    func floatingTabCompensation(_ compact: CGFloat = 140, regular: CGFloat = 24) -> some View {
        modifier(FloatingTabCompensation(compact: compact, regular: regular))
    }
}

struct FloatingTabCompensation: ViewModifier {
    @Environment(\.horizontalSizeClass) private var hSize
    var compact: CGFloat
    var regular: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(.bottom, hSize == .regular ? regular : compact)
    }
}
