import SwiftUI

struct AISettingsScreen: View {
    @AppStorage(AIConfig.enabledKey) private var enabled = false
    @AppStorage(AIConfig.baseURLKey) private var baseURL = ""
    @AppStorage(AIConfig.modelKey) private var model = ""
    @AppStorage(AIConfig.resolvedBaseKey) private var resolvedBase = ""
    @AppStorage(AIConfig.modelsKey) private var modelsJSON = "[]"

    @State private var keyDraft = ""
    @State private var keySaved = false
    @State private var showConsent = false
    @State private var detecting = false
    @State private var detectNote: String?
    @State private var detectFailed = false
    @State private var testing = false
    @State private var testResult: String?
    @State private var testFailed = false
    @State private var showClearKey = false

    private var models: [String] {
        guard let data = modelsJSON.data(using: .utf8),
              let list = try? JSONDecoder().decode([String].self, from: data)
        else { return [] }
        return list
    }

    var body: some View {
        Form {
            Section {
                Toggle("启用 AI 助手", isOn: enabledBinding)
            } header: {
                Text("AI 助手")
            } footer: {
                Text("开启后，左上角的星形入口可用来对话；所有写操作会先列出修改清单，确认后才写入。对话保存在本机，下次打开可继续，面板左上角可清空。")
            }

            Section {
                LabeledContent("服务地址") {
                    TextField("https://api.deepseek.com", text: $baseURL)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                SecureField("API Key", text: $keyDraft)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    saveKey()
                } label: {
                    HStack {
                        Text("保存 API Key")
                        Spacer()
                        if keySaved {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
                .disabled(keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } header: {
                Text("服务")
            } footer: {
                Text("只填服务地址即可（带不带 /v1 都可以），App 会自己检测。")
            }

            Section {
                if models.isEmpty {
                    Button {
                        detect()
                    } label: {
                        HStack {
                            Text("检测可用模型")
                            Spacer()
                            if detecting {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(detecting || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } else {
                    Picker("模型", selection: $model) {
                        ForEach(models, id: \.self) { id in
                            Text(id).tag(id)
                        }
                    }
                    .pickerStyle(.menu)
                    Button {
                        detect()
                    } label: {
                        HStack {
                            Text("重新检测模型")
                            Spacer()
                            if detecting {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(detecting)
                }

                if let detectNote {
                    Text(detectNote)
                        .font(.footnote)
                        .foregroundStyle(detectFailed ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("模型")
            } footer: {
                if models.isEmpty {
                    Text("填好服务地址与 API Key 后点「检测可用模型」，从结果里选一个，不用手填模型名。")
                } else {
                    Text("从服务返回的列表中选择。修改服务地址后需要重新检测。")
                }
            }

            Section {
                Button {
                    runTest()
                } label: {
                    HStack {
                        Text("测试连接")
                        Spacer()
                        if testing {
                            ProgressView().controlSize(.small)
                        }
                    }
                }
                .disabled(testing || model.isEmpty
                          || baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if let testResult {
                    Text(testResult)
                        .font(.footnote)
                        .foregroundStyle(testFailed ? .red : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            } header: {
                Text("连接")
            }

            Section {
                Button("清除 API Key", role: .destructive) {
                    showClearKey = true
                }
            } footer: {
                Text("API Key 仅保存在本机钥匙串，不进入备份、iCloud 同步或日志。")
            }
        }
        .readableContent(maxWidth: 640)
        .navigationTitle("AI 助手")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            keyDraft = AIConfig.apiKey
            normalizeModel()
            if resolvedBase.isEmpty, !AIConfig.apiKey.isEmpty {
                detectNote = "还没有检测过模型，请点「检测可用模型」。"
            }
        }
        .onChange(of: baseURL) { _, _ in
            // 地址变了：解析出的前缀、模型列表与已选模型都不能再用
            // （只清 resolvedBase 时 isConfigured 仍为 true，会拿旧服务的模型去请求新地址，得到 404/400）
            resolvedBase = ""
            modelsJSON = "[]"
            model = ""
            detectNote = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? nil
                : "服务地址已修改，请重新检测模型。"
            detectFailed = false
        }
        .alert("开启 AI 助手？", isPresented: $showConsent) {
            Button("取消", role: .cancel) {}
            Button("开启") {
                enabled = true
                Haptics.success()
            }
        } message: {
            Text("开启后，你输入的对话内容和完成操作所必需的日程上下文（日期、分类名称、相关记录/计划/待办的文字）会发送到你配置的 API 服务。Lietae 本身不收集遥测。")
        }
        .confirmationDialog("清除 API Key？", isPresented: $showClearKey, titleVisibility: .visible) {
            Button("清除", role: .destructive) {
                AIKeychain.delete()
                keyDraft = ""
                keySaved = false
                testResult = nil
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("清除后 AI 助手会停止工作，重新填写才能继续使用。")
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { enabled },
            set: { newValue in
                if newValue {
                    showConsent = true
                } else {
                    enabled = false
                }
            }
        )
    }

    private func normalizeModel() {
        guard !models.isEmpty else { return }
        if model.isEmpty || !models.contains(model) {
            model = models.first ?? ""
        }
    }

    private func saveKey() {
        if AIKeychain.save(keyDraft) {
            keyDraft = AIConfig.apiKey
            keySaved = true
            Haptics.success()
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                keySaved = false
            }
        } else {
            testResult = "API Key 保存失败"
            testFailed = true
        }
    }

    private func detect() {
        if keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            detectNote = "请先填写 API Key"
            detectFailed = true
            return
        }
        saveKey()
        detecting = true
        detectNote = nil
        detectFailed = false
        let base = baseURL
        let key = keyDraft
        Task { @MainActor in
            defer { detecting = false }
            do {
                let result = try await AIService.shared.detectModels(baseURL: base, apiKey: key)
                resolvedBase = result.resolvedBase
                if let data = try? JSONEncoder().encode(result.models),
                   let raw = String(data: data, encoding: .utf8) {
                    modelsJSON = raw
                }
                if !result.models.contains(model) {
                    model = result.models.first ?? ""
                }
                detectNote = "检测到 \(result.models.count) 个模型，前缀：\(result.resolvedBase)"
                detectFailed = false
            } catch {
                detectNote = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                detectFailed = true
            }
        }
    }

    private func runTest() {
        if keyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            testResult = "请先填写 API Key"
            testFailed = true
            return
        }
        saveKey()
        testing = true
        testResult = nil
        testFailed = false
        let base = resolvedBase.isEmpty ? baseURL : resolvedBase
        let name = model
        let key = keyDraft
        Task { @MainActor in
            defer { testing = false }
            do {
                let result = try await AIService.shared.testConnection(baseURL: base, model: name, apiKey: key)
                testResult = result
                testFailed = false
            } catch {
                testResult = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                testFailed = true
            }
        }
    }
}
