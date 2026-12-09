import Foundation

/// `startNextPull()` 在排空、等待和读检查点之间会挂起。每次恢复执行前都要重新看一次
/// 链路、密钥、Wi‑Fi 和任务状态；这些快照必须来自 BeanStore 的实时状态，不能只信进入时的一份。
public struct TransferStartEnvironment: Equatable, Sendable {
    public var hasActiveJob: Bool
    public var linkReady: Bool
    public var encryptionReady: Bool
    public var wifiActive: Bool
    public var recordState: TransferTaskState?
    /// 中止传输后正在重置蓝牙会话。重置完成前不能请求下一个文件，
    /// 否则设备会把残留会话当成“忙”，文件头返回 4。
    public var sessionResetPending: Bool

    public init(hasActiveJob: Bool, linkReady: Bool, encryptionReady: Bool,
                wifiActive: Bool, recordState: TransferTaskState?,
                sessionResetPending: Bool = false) {
        self.hasActiveJob = hasActiveJob
        self.linkReady = linkReady
        self.encryptionReady = encryptionReady
        self.wifiActive = wifiActive
        self.recordState = recordState
        self.sessionResetPending = sessionResetPending
    }
}

public enum TransferStartSuspensionPoint: Equatable, Sendable {
    case afterDrain
    case beforeStopBarrier
    case beforeCheckpointLoad
}

public enum TransferStartResult: Equatable, Sendable {
    /// 门禁全部通过，调用方可以建管线并请求文件。
    case ready(checkpoint: StoredTransfer?)
    /// 链路或密钥暂时不可用；任务应记为等待设备，不能启动。
    case waitingForDevice
    /// 已有活动任务、切到 Wi‑Fi，或这条任务已被取消/暂停/放弃。
    case aborted
}

/// 异步启动的完整顺序：排空上一条管线 → 复检门禁 → 等停止屏障 → 复检 → 读检查点 → 复检。
/// BeanStore 只负责在 `.ready` 后建管线；任何一次复检失败都由它清掉启动标记并推进队列。
/// `suspension` 是测试用的可控挂起点，生产调用不传，等价于没有额外等待。
@MainActor
public enum TransferStartSequence {
    public static func awaitStart(
        id: UInt32,
        environment: @MainActor @Sendable () async -> TransferStartEnvironment,
        drain: @MainActor @Sendable () async -> Void,
        stopBarrierPending: @MainActor @Sendable () -> Bool,
        consumeStopBarrier: @MainActor @Sendable () -> Void,
        stopBarrierWait: @MainActor @Sendable () async -> Void,
        loadCheckpoint: @MainActor @Sendable () async -> StoredTransfer?,
        suspension: @MainActor @Sendable (TransferStartSuspensionPoint) async -> Void = { _ in }
    ) async -> TransferStartResult {
        await drain()
        await suspension(.afterDrain)
        switch evaluate(await environment()) {
        case .abort: return .aborted
        case .markWaitingForDevice: return .waitingForDevice
        case .proceed: break
        }

        if stopBarrierPending() {
            consumeStopBarrier()
            await suspension(.beforeStopBarrier)
            await stopBarrierWait()
            switch evaluate(await environment()) {
            case .abort: return .aborted
            case .markWaitingForDevice: return .waitingForDevice
            case .proceed: break
            }
        }

        await suspension(.beforeCheckpointLoad)
        let checkpoint = await loadCheckpoint()
        switch evaluate(await environment()) {
        case .abort: return .aborted
        case .markWaitingForDevice: return .waitingForDevice
        case .proceed: return .ready(checkpoint: checkpoint)
        }
    }

    private static func evaluate(_ environment: TransferStartEnvironment) -> TransferStartGateDecision {
        TransferStartGate.evaluate(hasActiveJob: environment.hasActiveJob,
                                   linkReady: environment.linkReady,
                                   encryptionReady: environment.encryptionReady,
                                   wifiActive: environment.wifiActive,
                                   recordState: environment.recordState,
                                   sessionResetPending: environment.sessionResetPending)
    }
}

/// 异步启动被门禁中止后的收尾判断：只有链路仍可下载、没有活动任务、没切 Wi‑Fi
/// 且队列里还有后续任务时才继续调度。取消全部会清空队列，断线会关闭链路，
/// Wi‑Fi 切换会置 `wifiActive`，这三种情况都不能误启动下一条。
public enum TransferQueueAdvance {
    public static func canAdvance(queueEmpty: Bool,
                                  environment: TransferStartEnvironment) -> Bool {
        guard !queueEmpty, !environment.hasActiveJob, !environment.wifiActive,
              environment.linkReady, environment.encryptionReady,
              !environment.sessionResetPending else { return false }
        return true
    }
}
