import Foundation

/// 设备清单里能用来核对断点任务的字段。只需要身份，不需要音频内容。
public struct RemoteFileIdentity: Equatable, Sendable {
    public let fileID: UInt32
    public let durationMs: UInt32
    public let audioBytes: Int?

    public init(fileID: UInt32, durationMs: UInt32, audioBytes: Int?) {
        self.fileID = fileID
        self.durationMs = durationMs
        self.audioBytes = audioBytes
    }
}

public struct TransferRestorePlan: Equatable, Sendable {
    public let records: [TransferTaskRecord]
    /// 按用户原来的顺序恢复的任务；主动取消、用户暂停、连续失败等不在其中。
    public let resumeOrder: [UInt32]

    public init(records: [TransferTaskRecord], resumeOrder: [UInt32]) {
        self.records = records
        self.resumeOrder = resumeOrder
    }
}

/// 回连后核对源文件身份并决定恢复顺序。这里没有「自动下载开关」参数：
/// 用户原来选过的任务不依赖全局设置；只排除用户明确停止或源文件异常的任务。
public enum TransferRestorePolicy {
    public static func plan(
        records: [TransferTaskRecord],
        deviceID: String,
        remote: [UInt32: RemoteFileIdentity],
        activeFileID: UInt32
    ) -> TransferRestorePlan {
        var updated = records
        var resumed: [(index: Int, id: UInt32)] = []

        for i in updated.indices {
            guard updated[i].deviceID == deviceID, updated[i].isResumable else { continue }
            let id = updated[i].fileID
            // 还在录的那条设备不让下载：保持等待，不误报「文件不存在」。
            if activeFileID == id { continue }
            guard let file = remote[id] else {
                if updated[i].state != .sourceMissing {
                    updated[i].state = .sourceMissing
                    updated[i].reason = "sourceMissing"
                    updated[i].updatedAt = .now
                }
                continue
            }
            if updated[i].protocolVersion != TransferProtocol.version {
                updated[i].state = .sourceChanged
                updated[i].reason = "protocolVersion"
                updated[i].updatedAt = .now
                continue
            }
            if let recorded = updated[i].expectedBytes, recorded > 0, let actual = file.audioBytes, actual > 0,
               abs(recorded - actual) > Slice.dataSize * 2 {
                updated[i].state = .sourceChanged
                updated[i].reason = "sizeChanged"
                updated[i].updatedAt = .now
                continue
            }
            if let recorded = updated[i].durationMs, recorded > 0, file.durationMs > 0 {
                let tolerance = max(1000, Int(Double(recorded) * 0.02))
                if abs(Int(recorded) - Int(file.durationMs)) > tolerance {
                    updated[i].state = .sourceChanged
                    updated[i].reason = "durationChanged"
                    updated[i].updatedAt = .now
                    continue
                }
            }
            updated[i].state = .queued
            resumed.append((updated[i].queueIndex, id))
        }

        let order = resumed.sorted { ($0.index, $0.id) < ($1.index, $1.id) }.map(\.id)
        return TransferRestorePlan(records: updated, resumeOrder: order)
    }
}

// MARK: - 断线时保留正在保存的录音

/// 断线时设备列表会被清空，只能从内存录音列表里移除「还没下载、也不在保存」的条目。
/// 正在保存的那条 `downloaded` 还是 false，但文件已经收齐、落盘不依赖蓝牙；
/// 提前移除会让保存成功后找不到记录，library.json 里也就没有它。
public enum RecordingRetention {
    public static func shouldRemoveOnDisconnect(downloaded: Bool, id: UInt32, savingID: UInt32?) -> Bool {
        !downloaded && id != savingID
    }
}

// MARK: - 停顿/失败后的去向

public enum TransferRetryAction: Equatable, Sendable {
    /// 放回队尾，用同一个任务（不新建）再试；只有预算内才会走到这里。
    case requeue(state: TransferTaskState, reason: String)
    /// 停在可恢复暂停，等用户重试。
    case pause(state: TransferTaskState, reason: String)
}

/// 重试预算只统计「连续没有新有效片」的次数。自动重排只用于重新握手/补片可能好转的原因；
/// 解码、保存、内容不一致和源文件变化都停下来交给用户，不写 `.queued` 假装还会自己继续。
public enum TransferRetryPolicy {
    public static func afterStall(budget: inout RetryBudget, reason: String) -> TransferRetryAction {
        if budget.record(progressed: false) {
            return .pause(state: .retryPaused, reason: reason)
        }
        return .requeue(state: .queued, reason: reason)
    }

    public static func afterFailure(_ failure: TransferFailure, budget: inout RetryBudget) -> TransferRetryAction {
        switch failure {
        case .keyNotReady:
            return retryAfterHandshake(budget: &budget, reason: "keyNotReady")
        case .coverageIncomplete:
            return retryAfterHandshake(budget: &budget, reason: "coverageIncomplete")
        case .fileHeadMismatch:
            return .pause(state: .sourceChanged, reason: "fileHeadMismatch")
        case .fileHeadRejected(let code):
            return .pause(state: code == 1 ? .sourceMissing : .retryPaused,
                          reason: "fileHeadRejected:\(code)")
        case .endMismatch, .endWithoutFileHead:
            return .pause(state: .retryPaused, reason: "endMismatch")
        case .unknownLength:
            return .pause(state: .retryPaused, reason: "unknownLength")
        case .decodeFailed, .saveFailed, .other:
            return .pause(state: .retryPaused, reason: "failed")
        }
    }

    private static func retryAfterHandshake(budget: inout RetryBudget, reason: String) -> TransferRetryAction {
        if budget.record(progressed: false) {
            return .pause(state: .retryPaused, reason: reason)
        }
        return .requeue(state: .queued, reason: reason)
    }
}

// MARK: - 断点进度与重连预算防清零

/// 从断点恢复时，进度从磁盘基线开始；只有比基线真正多出新字节才重置连续无进展计数，
/// 避免管线汇报“当前连续字节 == 断点字节”时反复把预算清零。
public struct TransferProgressBudget: Equatable, Sendable {
    public private(set) var baselineBytes: Int
    public var retryBudget: RetryBudget

    public init(baselineBytes: Int, retryBudget: RetryBudget = RetryBudget()) {
        self.baselineBytes = max(0, baselineBytes)
        self.retryBudget = retryBudget
    }

    @discardableResult
    public mutating func observe(receivedBytes: Int) -> Bool {
        guard receivedBytes > baselineBytes else { return false }
        baselineBytes = receivedBytes
        retryBudget.reset()
        return true
    }
}

// MARK: - 异步启动门禁

public enum TransferStartGateDecision: Equatable, Sendable {
    case proceed
    case markWaitingForDevice
    case abort
}

/// `startNextPull()` 在 `await` 排空、等待或加载检查点之后必须再次校验启动门禁，
/// 防止等待期间发生的断线、取消、暂停、放弃或切到 Wi‑Fi 仍启动幽灵接收任务。
public enum TransferStartGate {
    public static func evaluate(
        hasActiveJob: Bool,
        linkReady: Bool,
        encryptionReady: Bool,
        wifiActive: Bool,
        recordState: TransferTaskState?,
        sessionResetPending: Bool = false
    ) -> TransferStartGateDecision {
        if hasActiveJob || wifiActive || recordState != .receiving {
            return .abort
        }
        if !linkReady || !encryptionReady || sessionResetPending {
            return .markWaitingForDevice
        }
        return .proceed
    }
}
