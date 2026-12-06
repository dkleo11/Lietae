import CoreData
import Foundation

/// 一条待确认的修改：人话摘要 + 执行闭包。
/// 摘要由工具层按参数生成（模型不参与），保证清单与真正执行的内容一致。
struct AIAction: Identifiable {
    let id: String
    let tool: String
    let summary: String
    let apply: @MainActor (NSManagedObjectContext) throws -> [String: Any]
    /// 保存成功之后才跑的联动（例如待办勾选回写系统提醒）
    var postCommit: (@MainActor () -> Void)?

    init(
        id: String,
        tool: String,
        summary: String,
        postCommit: (@MainActor () -> Void)? = nil,
        apply: @escaping @MainActor (NSManagedObjectContext) throws -> [String: Any]
    ) {
        self.id = id
        self.tool = tool
        self.summary = summary
        self.postCommit = postCommit
        self.apply = apply
    }
}

/// 批量执行：单 context、唯一提交点、失败整体回滚。
enum AIExecutor {
    @MainActor
    static func apply(_ actions: [AIAction], in context: NSManagedObjectContext) throws -> [[String: Any]] {
        var results: [[String: Any]] = []
        do {
            for action in actions {
                var data = try action.apply(context)
                data["ok"] = true
                results.append(data)
            }
            try context.save()
        } catch {
            context.rollback()
            if let aiError = error as? AIError, case .applyFailed = aiError {
                throw aiError
            }
            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            throw AIError.applyFailed(message)
        }
        for action in actions {
            action.postCommit?()
        }
        return results
    }
}
