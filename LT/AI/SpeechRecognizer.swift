import Foundation
import AVFoundation
import Speech

// MARK: - 语音转文字（AI 助手输入栏）

/// 实时听写：SFSpeechRecognizer + AVAudioEngine 麦克风缓冲识别。
/// 识别过程把「到目前为止的累计文本」整段写进 transcript（主线程），
/// AIChatSheet 用它更新输入框（开始录音时输入框已有的文字会被保留在前面）。
@MainActor
final class SpeechRecognizer: ObservableObject {

    /// 正在录音听写
    @Published private(set) var isRecording = false
    /// 当前累计识别文本（partial 结果是全量替换）
    @Published private(set) var transcript = ""
    /// 权限被拒 / 启动失败时给用户看的提示（nil = 无异常）
    @Published var issue: String?

    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let recognizer: SFSpeechRecognizer?
    /// 授权回调到达前的过渡态：挡住「快速连点麦克风」——isRecording 要到 beginSession
    /// 成功才置 true，没有这个标志的话两次 start() 会各自走完授权回调、双跑 beginSession，
    /// 第二次 installTap 装在同一条 bus 上会直接抛 ObjC 异常崩溃
    private var isStarting = false

    init() {
        // 优先简体中文；设备不支持该语言时退回系统语言
        recognizer = SFSpeechRecognizer(locale: Locale(identifier: "zh-CN"))
            ?? SFSpeechRecognizer()
    }

    deinit {
        // 授权回调还在路上就关掉面板时，beginSession 仍会启动录音、随后对象随视图释放：
        // 不在这里收尾的话 AVAudioSession 会一直停在 .record 态，麦克风指示灯不灭、别家音频持续被压
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    /// 麦克风按钮点击入口：录音中则停，否则先请求权限再启动
    func toggle() {
        if isRecording {
            stop()
        } else {
            start()
        }
    }

    func start() {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        issue = nil
        transcript = ""
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            DispatchQueue.main.async {
                self?.handleAuthorization(status)
            }
        }
    }

    /// 结束听写：保留已识别进输入框的文字
    func stop() {
        guard isRecording else { return }
        isRecording = false
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: - 内部

    private func handleAuthorization(_ status: SFSpeechRecognizerAuthorizationStatus) {
        guard status == .authorized else {
            isStarting = false
            issue = "语音识别权限未开启：请到系统设置 › Lietae 中允许「语音识别」和「麦克风」。"
            return
        }
        beginSession()
    }

    private func beginSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.record, mode: .measurement,
                                    options: [.duckOthers, .interruptSpokenAudioAndMixWithOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            isStarting = false
            issue = "无法启动麦克风：\(error.localizedDescription)"
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        recognitionRequest = request

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            input.removeTap(onBus: 0)
            recognitionRequest = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            isStarting = false
            issue = "无法启动录音：\(error.localizedDescription)"
            return
        }

        isStarting = false
        isRecording = true
        recognitionTask = recognizer?.recognitionTask(with: request) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self, self.isRecording else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                }
                if error != nil || result?.isFinal == true {
                    self.stop()
                }
            }
        }
    }
}
