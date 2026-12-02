import SwiftUI

// MARK: - AI 对话入口（占位）

/// 左上角 AI 入口按钮：现在只是入口，后续接入微调模型做自然语言处理
/// （用自然语言记录时间/建待办/查统计等）
struct AIEntryButton: View {
    @State private var showChat = false

    var body: some View {
        Button {
            showChat = true
        } label: {
            Image(systemName: "sparkles")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.accentColor)
        }
        .accessibilityLabel("AI 助手")
        .sheet(isPresented: $showChat) {
            AIChatSheet()
        }
    }
}

/// AI 对话面板（占位骨架）：顶部标题 + 空状态说明 + 底部输入栏。
/// 模型接入前发送按钮禁用；接入后把 draft 发给推理端点、messages 渲染气泡即可。
struct AIChatSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @State private var messages: [ChatBubble] = []

    private struct ChatBubble: Identifiable {
        let id = UUID()
        let isUser: Bool
        let text: String
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if messages.isEmpty {
                    Spacer()
                    VStack(spacing: 12) {
                        Image(systemName: "sparkles.rectangle.stack")
                            .font(.system(size: 40))
                            .foregroundStyle(Color.accentColor.opacity(0.7))
                        Text("AI 助手")
                            .font(.headline)
                        Text("之后会接入微调模型，\n用一句话就能记录时间、安排待办、查统计。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .padding(.horizontal, 24)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 10) {
                            ForEach(messages) { m in
                                bubble(m)
                            }
                        }
                        .padding(14)
                    }
                }

                Divider()
                HStack(spacing: 10) {
                    TextField("试试「记 30 分钟学习」…", text: $draft, axis: .vertical)
                        .textFieldStyle(.plain)
                        .lineLimit(1...4)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(
                            RoundedRectangle(cornerRadius: 18)
                                .fill(Color(uiColor: .secondarySystemGroupedBackground))
                        )
                    Button {
                        // 模型就绪前不发送
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.title2)
                            .foregroundStyle(draft.isEmpty ? Color.secondary.opacity(0.4) : Color.accentColor)
                    }
                    .disabled(true)
                    .accessibilityLabel("发送")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("AI 助手")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func bubble(_ m: ChatBubble) -> some View {
        HStack {
            if m.isUser { Spacer(minLength: 48) }
            Text(m.text)
                .font(.subheadline)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .background(
                    RoundedRectangle(cornerRadius: 16)
                        .fill(m.isUser
                              ? AnyShapeStyle(Color.accentColor.opacity(0.18))
                              : AnyShapeStyle(Color(uiColor: .secondarySystemGroupedBackground)))
                )
            if !m.isUser { Spacer(minLength: 48) }
        }
    }
}
