import Foundation

/// 录音库写盘状态：按代次记录哪次编辑已经落盘。
///
/// 只做纯状态判断，不碰文件系统，方便在主线程和测试里复用。
public struct LibrarySaveTracker: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case saved
        case pending
        case failed(message: String)
    }

    public private(set) var generation = 0
    public private(set) var writtenGeneration = 0
    public private(set) var failureMessage: String?
    private var failureGeneration: Int?

    public init() {}

    public var state: State {
        if let failureMessage, let failureGeneration, failureGeneration >= writtenGeneration {
            return .failed(message: failureMessage)
        }
        return writtenGeneration >= generation ? .saved : .pending
    }

    public var hasUnsavedChanges: Bool {
        writtenGeneration < generation || failureGeneration != nil
    }

    /// 每次编辑或重试生成一个新代次。旧代次的回调即使晚到，也不会覆盖新代次的失败。
    @discardableResult
    public mutating func schedule() -> Int {
        generation += 1
        return generation
    }

    public mutating func record(generation completed: Int, error message: String?) {
        if let message {
            if completed > writtenGeneration, completed >= (failureGeneration ?? 0) {
                failureGeneration = completed
                failureMessage = message
            }
            return
        }
        writtenGeneration = max(writtenGeneration, completed)
        if let failureGeneration, completed >= failureGeneration {
            self.failureGeneration = nil
            failureMessage = nil
        }
    }
}
