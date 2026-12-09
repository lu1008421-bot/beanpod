import Foundation

// MARK: - 进度节流

/// UI 进度最多每秒 4 次。按 1 秒窗口计数，而不是简单看两次间隔，
/// 避免同一秒内因为浮点边界多发一次。
public struct ProgressThrottle: Equatable, Sendable {
    public let maxPerSecond: Int
    private var windowStart: Date
    private var emittedInWindow: Int

    public init(maxPerSecond: Int = 4, now: Date = .now) {
        self.maxPerSecond = max(1, maxPerSecond)
        self.windowStart = now
        self.emittedInWindow = 0
    }

    /// 调用方拿到 true 才把进度送到主线程；窗口内第一次立即通过。
    public mutating func shouldPublish(now: Date) -> Bool {
        if now.timeIntervalSince(windowStart) >= 1 {
            windowStart = now
            emittedInWindow = 0
        }
        guard emittedInWindow < maxPerSecond else { return false }
        emittedInWindow += 1
        return true
    }
}

// MARK: - 命令写入背压

public enum CommandWriteMode: Equatable, Sendable {
    /// 特征支持 writeWithoutResponse：只能看 canSendWriteWithoutResponse，没有逐片确认。
    case withoutResponse
    /// 特征只支持 withResponse：每一片都要等 didWriteValueFor 才能发下一片。
    case withResponse
}

public enum CommandWriteError: Error, Equatable, Sendable {
    /// 等待 ready 回调或写入确认超时。超时只用于错误回传，不是固定延迟。
    case timedOut
    /// CoreBluetooth 回传的写入错误；只记录说明，不记录命令载荷。
    case peripheral(String)
    case disconnected
}

public enum CommandWriteStep: Equatable, Sendable {
    case write(offset: Int, length: Int)
    /// 无响应写入的发送缓冲区满了：等 peripheralIsReady 再继续，不轮询、不 sleep。
    case waitForReady
    case waitForAck
    case finished
    case failed(CommandWriteError)
}

/// 单条命令帧的写入状态机：按 maximumWriteValueLength 切片，尊重两种写入模式的背压。
/// 不持有 CoreBluetooth 对象，便于在单元测试里驱动。
public struct CommandWriteFlow: Equatable, Sendable {
    public let total: Int
    public let mtu: Int
    public let mode: CommandWriteMode
    public let timeout: TimeInterval
    public private(set) var offset: Int = 0
    private var startedAt: Date
    private var waitingForReady = false
    private var waitingForAck = false

    public init(total: Int, mtu: Int, mode: CommandWriteMode,
                timeout: TimeInterval = 8, now: Date = .now) {
        self.total = max(0, total)
        self.mtu = max(1, mtu)
        self.mode = mode
        self.timeout = timeout
        self.startedAt = now
    }

    public var isComplete: Bool { offset >= total && !waitingForAck }

    /// 请求下一步。`canSend` 只对无响应写入有意义。
    public mutating func next(canSend: Bool, now: Date = .now) -> CommandWriteStep {
        if now.timeIntervalSince(startedAt) > timeout {
            return .failed(.timedOut)
        }
        if waitingForAck { return .waitForAck }
        if offset >= total { return .finished }
        if mode == .withoutResponse, !canSend {
            waitingForReady = true
            return .waitForReady
        }
        waitingForReady = false
        let length = min(mtu, total - offset)
        return .write(offset: offset, length: length)
    }

    /// 调用方已经执行 writeValue。无响应写入没有回执，直接推进偏移；
    /// 有响应写入要停在 waitForAck，等 didWriteValueFor。
    public mutating func didWrite(length: Int, now: Date = .now) -> CommandWriteStep {
        guard length > 0 else { return .failed(.peripheral("写入长度无效")) }
        offset += length
        startedAt = now
        if mode == .withResponse {
            waitingForAck = true
            return .waitForAck
        }
        return offset >= total ? .finished : .write(offset: offset, length: min(mtu, total - offset))
    }

    /// peripheralIsReady(toSendWriteWithoutResponse:) 回来了。
    public mutating func ready(now: Date = .now) -> CommandWriteStep {
        guard waitingForReady else { return next(canSend: true, now: now) }
        waitingForReady = false
        startedAt = now
        return offset >= total ? .finished : .write(offset: offset, length: min(mtu, total - offset))
    }

    /// didWriteValueFor 回来了（只对 withResponse 有意义）。
    public mutating func acknowledge(error: CommandWriteError?, now: Date = .now) -> CommandWriteStep {
        if let error { return .failed(error) }
        waitingForAck = false
        startedAt = now
        return offset >= total ? .finished : .write(offset: offset, length: min(mtu, total - offset))
    }

    /// 定时检查一次超时；没有等待中的步骤就返回 nil，避免无意义的状态迁移。
    public mutating func tick(now: Date = .now) -> CommandWriteStep? {
        guard waitingForAck || waitingForReady || offset < total else { return nil }
        if now.timeIntervalSince(startedAt) > timeout { return .failed(.timedOut) }
        return nil
    }
}
