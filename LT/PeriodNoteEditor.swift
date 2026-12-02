import SwiftUI

/// 批注输入框的渲染层：占位文案与 TextEditor 读的是**同一个** `text`。
///
/// 调用方必须把它接到 `@State`（或由 `@State` 支撑的 Binding），**不能**直接把
/// Core Data 对象的属性当绑定源 —— 对象的属性变更不会让 SwiftUI 重算 body，
/// 那时占位判断会停在上一帧的 `true`，灰字就会一直盖在新输入的文字上
/// （用户在周/月计划、晨间日志里都遇到过）。
struct NoteTextEditor: View {
    let placeholder: String
    var minHeight: CGFloat = 84
    var font: Font = .body
    @Binding var text: String

    var body: some View {
        TextEditor(text: $text)
            .frame(minHeight: minHeight)
            .font(font)
            .scrollContentBackground(.hidden)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(font)
                        .foregroundStyle(.tertiary)
                        .padding(.top, 8)
                        .padding(.leading, 5)
                        .allowsHitTesting(false)
                }
            }
    }
}

/// 计划页批注输入框：周计划 / 本周总结 / 月计划 / 本月总结四处共用。
///
/// 为什么要单独抽这个组件：
/// 原先四处都是 `TextEditor(text: Binding(get: { note?.text ?? "" }, set: …))`
/// 再加一层 `if (note?.text ?? "").isEmpty { Text("提示…") }` 的灰字 overlay。
/// Core Data 对象的属性变更**不会**让 SwiftUI 重算 body（SwiftUI 只观察
/// @State / @ObservedObject / @FetchRequest 这类它自己管理的状态），
/// 所以输入第一个字时：文本框（UIKit 自己维护文本）里有字，但外层 View 没有失效，
/// `isEmpty` 判断仍停在上一次渲染时的 `true`，占位文案继续盖在新输入的文字上，
/// 看起来就像「写进去的字没生效、还在显示默认提示」。
///
/// 现在的写法是单一数据源：
/// - 正在编辑的文字只存在 `@State text` 一份，TextEditor 与占位文案都读它，
///   两者不可能不一致；每次按键先写 `text`（SwiftUI 必然重绘 → 占位文案当帧消失），
///   再同步落库，所以「屏幕上的字 == 库里的字」。
/// - `text.isEmpty` 是真正的占位语义：只在库里/编辑器为空时出现，非空时不可能残留。
struct PeriodNoteEditor: View {
    /// 归属周期（周一的日期 / 月初日期），与 scope 一起定位 PeriodNote
    let anchor: Date
    /// `week-plan` / `week-summary` / `month-plan` / `month-summary`
    let scope: String
    let placeholder: String
    var minHeight: CGFloat = 84
    var font: Font = .body

    @Environment(\.managedObjectContext) private var context
    @State private var note: PeriodNote?
    @State private var text = ""

    var body: some View {
        NoteTextEditor(placeholder: placeholder, minHeight: minHeight,
                       font: font, text: textBinding)
            .onAppear(perform: load)
            .onChange(of: anchor) { _, _ in load() }
    }

    private var textBinding: Binding<String> {
        Binding(
            get: { text },
            set: { newValue in
                text = newValue          // 先更新渲染源，占位文案随之消失
                guard let note else { return }
                note.text = newValue     // 再落库，保证库里与屏幕一致
                LTData.save(context)
            }
        )
    }

    /// 进页面 / 切换周月时从库里读一次；没有记录就补一条空记录
    private func load() {
        let n = LTData.ensurePeriodNote(anchor: anchor, scope: scope, in: context)
        note = n
        if text != n.text { text = n.text }
    }
}
