import Foundation

/// 传输期间持有的活动断言。
/// 只阻止「空闲系统睡眠」，不阻止用户主动睡眠/合盖；用户主动睡眠后按断线恢复处理。
@MainActor
public final class TransferActivityKeeper {
    public struct Hooks: Sendable {
        public var begin: @Sendable () -> Int
        public var end: @Sendable (Int) -> Void

        public init(begin: @escaping @Sendable () -> Int, end: @escaping @Sendable (Int) -> Void) {
            self.begin = begin
            self.end = end
        }

        #if os(macOS)
        private final class SystemTokens: @unchecked Sendable {
            private let lock = NSLock()
            private var tokens: [Int: NSObjectProtocol] = [:]
            private var next = 1

            func store(_ token: NSObjectProtocol) -> Int {
                lock.lock(); defer { lock.unlock() }
                let id = next
                next += 1
                tokens[id] = token
                return id
            }

            func take(_ id: Int) -> NSObjectProtocol? {
                lock.lock(); defer { lock.unlock() }
                return tokens.removeValue(forKey: id)
            }
        }

        private static let systemTokens = SystemTokens()

        public static let system = Hooks(
            begin: {
                let token = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .idleSystemSleepDisabled],
                    reason: "正在从录音豆接收录音"
                )
                return systemTokens.store(token)
            },
            end: { id in
                guard let token = systemTokens.take(id) else { return }
                ProcessInfo.processInfo.endActivity(token)
            }
        )
        #else
        public static let system = Hooks(begin: { 0 }, end: { _ in })
        #endif
    }

    private let hooks: Hooks
    private var token: Int?

    public init(hooks: Hooks = .system) {
        self.hooks = hooks
    }

    public var isActive: Bool { token != nil }

    /// 幂等：重复 begin 不会叠加第二个断言。
    public func begin() {
        guard token == nil else { return }
        token = hooks.begin()
    }

    /// 幂等：完成、暂停、失败、取消都立即调用。
    public func end() {
        guard let token else { return }
        self.token = nil
        hooks.end(token)
    }
}

public enum TransferActivityPhase: Equatable, Sendable {
    case receiving
    case saving
    case paused
    case failed
    case cancelled
    case waitingForDevice
    case idle
}

/// 只有正在接收和正在保存时持断言；其余状态必须释放。
public enum TransferActivityPolicy {
    public static func shouldHold(_ phase: TransferActivityPhase) -> Bool {
        switch phase {
        case .receiving, .saving: true
        case .paused, .failed, .cancelled, .waitingForDevice, .idle: false
        }
    }
}
