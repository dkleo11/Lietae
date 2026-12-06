import SwiftUI

/// 检查更新：从自托管 AltStore 软件源读取最新版本。
/// 设置 › 关于 的「自动检查更新」开启后，App 启动 / 回到前台时静默检查；
/// 发现比本机新的版本时弹一次窗，同一个版本只提示一次。
/// 只提示，不下载、不安装 —— 更新仍走 AltStore / 侧载工具。
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    /// GitHub 发布页：弹窗「前往下载」跳这里
    static let downloadPageURL = URL(string: "https://github.com/dkleo11/Lietae/releases/latest")!

    /// AltStore 源（GitHub Pages 托管的 docs/source.json）
    private static let defaultSourceURL = URL(string: "https://dkleo11.github.io/Lietae/source.json")!
    private static let appBundleID = "com.leo.shiji"

    struct NewVersion: Identifiable, Equatable {
        let id = UUID()
        let version: String
        let build: String
        let notes: String
    }

    enum ManualResult: Equatable {
        case upToDate(String)          // 已是最新（本机版本号）
        case prompted(String)          // 发现新版本，弹窗已交给根视图
        case alreadyNotified(String)   // 该版本此前已提示过
        case failed
    }

    /// 有新版本待提示时由根视图弹窗消费
    @Published var prompt: NewVersion?

    private let defaults = UserDefaults.standard
    private var isChecking = false
    /// 自动检查节流：两小时内不重复请求网络；手动检查不受限
    private let autoCheckInterval: TimeInterval = 2 * 3600

    private enum Keys {
        static let lastCheckAt = "updateLastCheckAt"
        static let promptedVersion = "updatePromptedVersion"
    }

    /// 自动检查（启动 / 回前台时调用）：按节流跳过
    func checkIfDue() async {
        guard !isChecking else { return }
        if let last = defaults.object(forKey: Keys.lastCheckAt) as? Date,
           Date().timeIntervalSince(last) < autoCheckInterval {
            return
        }
        _ = await runCheck()
    }

    /// 手动检查（设置页「立即检查」）
    func checkNow() async -> ManualResult {
        await runCheck()
    }

    // MARK: - 检查

    private func runCheck() async -> ManualResult {
        guard !isChecking else { return .failed }
        isChecking = true
        defer { isChecking = false }
        defaults.set(Date(), forKey: Keys.lastCheckAt)

        var request = URLRequest(url: sourceURL)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let remote = try latestVersion(in: data) else {
                return .failed
            }
            guard isRemoteNewer(remote) else { return .upToDate(currentVersionText) }
            let key = "\(remote.version)/\(remote.buildVersion)"
            if defaults.string(forKey: Keys.promptedVersion) == key {
                return .alreadyNotified(remote.version)
            }
            // 先落记录再弹窗：同一个版本无论检查多少次都只提示一次
            defaults.set(key, forKey: Keys.promptedVersion)
            prompt = NewVersion(
                version: remote.version,
                build: remote.buildVersion,
                notes: (remote.localizedDescription ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            )
            return .prompted(remote.version)
        } catch {
            return .failed
        }
    }

    private func latestVersion(in data: Data) throws -> RemoteVersion? {
        let source = try JSONDecoder().decode(AltStoreSource.self, from: data)
        // AltStore 按 versions 数组顺序判定最新版：发布流程总把新版本放在最前面
        guard let app = source.apps.first(where: { $0.bundleIdentifier == Self.appBundleID }),
              let latest = app.versions.first else { return nil }
        return latest
    }

    // MARK: - 本机版本

    private var localShortVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }

    private var localBuildNumber: Int? {
        (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init)
    }

    private var currentVersionText: String {
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?"
        return "\(localShortVersion) (\(build))"
    }

    private func isRemoteNewer(_ remote: RemoteVersion) -> Bool {
        if let remoteBuild = Int(remote.buildVersion), let localBuild = localBuildNumber {
            return remoteBuild > localBuild
        }
        return isVersion(remote.version, newerThan: localShortVersion)
    }

    private func isVersion(_ lhs: String, newerThan rhs: String) -> Bool {
        let left = lhs.split(separator: ".").map { Int($0) ?? 0 }
        let right = rhs.split(separator: ".").map { Int($0) ?? 0 }
        for index in 0..<max(left.count, right.count) {
            let l = index < left.count ? left[index] : 0
            let r = index < right.count ? right[index] : 0
            if l != r { return l > r }
        }
        return false
    }

    private var sourceURL: URL {
        #if DEBUG
        // 模拟器联调可用本地 mock 源：simctl launch 时设置 UPDATE_CHECK_SOURCE_URL
        if let raw = ProcessInfo.processInfo.environment["UPDATE_CHECK_SOURCE_URL"],
           let url = URL(string: raw) {
            return url
        }
        #endif
        return Self.defaultSourceURL
    }
}

// MARK: - 界面接线

/// 更新检查的界面接线：App 启动 / 回到前台时自动检查，发现新版本弹一次窗
struct UpdateCheckLifecycle: ViewModifier {
    @AppStorage("autoUpdateCheck") private var autoUpdateCheck = true
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @ObservedObject private var checker = UpdateChecker.shared

    func body(content: Content) -> some View {
        content
            .task {
                guard autoUpdateCheck else { return }
                await checker.checkIfDue()
            }
            .onChange(of: scenePhase) { _, phase in
                guard phase == .active, autoUpdateCheck else { return }
                Task { await checker.checkIfDue() }
            }
            .alert(
                alertTitle,
                isPresented: Binding(
                    get: { checker.prompt != nil },
                    set: { showing in if !showing { checker.prompt = nil } }
                ),
                presenting: checker.prompt
            ) { _ in
                Button("前往下载") { openURL(UpdateChecker.downloadPageURL) }
                Button("以后再说", role: .cancel) {}
            } message: { item in
                Text(alertMessage(for: item))
            }
    }

    private var alertTitle: String {
        if let prompt = checker.prompt { return "发现新版本 \(prompt.version)" }
        return "发现新版本"
    }

    private func alertMessage(for item: UpdateChecker.NewVersion) -> String {
        var parts: [String] = []
        if !item.notes.isEmpty { parts.append(item.notes) }
        parts.append("在 AltStore / 侧载工具里刷新软件源即可更新，也可以点「前往下载」打开 GitHub 发布页。")
        return parts.joined(separator: "\n\n")
    }
}

// MARK: - AltStore source.json（只取用得到的字段）

private struct AltStoreSource: Decodable {
    let apps: [App]

    struct App: Decodable {
        let bundleIdentifier: String
        let versions: [RemoteVersion]
    }
}

private struct RemoteVersion: Decodable {
    let version: String
    let buildVersion: String
    let localizedDescription: String?

    private enum CodingKeys: String, CodingKey {
        case version, buildVersion, localizedDescription
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        version = (try? container.decode(String.self, forKey: .version)) ?? ""
        if let text = try? container.decode(String.self, forKey: .buildVersion) {
            buildVersion = text
        } else if let number = try? container.decode(Int.self, forKey: .buildVersion) {
            buildVersion = String(number)
        } else {
            buildVersion = ""
        }
        localizedDescription = try? container.decode(String.self, forKey: .localizedDescription)
    }
}
