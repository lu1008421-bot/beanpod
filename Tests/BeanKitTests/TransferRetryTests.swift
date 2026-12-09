import Foundation
import Testing
@testable import BeanKit

@Suite("传输重试与断线保留")
struct TransferRetryTests {
    @Test("断线时保留正在保存的录音，其余未下载的仍可清掉")
    func savingRecordingSurvivesDisconnect() {
        #expect(!RecordingRetention.shouldRemoveOnDisconnect(downloaded: false, id: 7, savingID: 7))
        #expect(RecordingRetention.shouldRemoveOnDisconnect(downloaded: false, id: 8, savingID: 7))
        #expect(!RecordingRetention.shouldRemoveOnDisconnect(downloaded: true, id: 9, savingID: nil))
        #expect(RecordingRetention.shouldRemoveOnDisconnect(downloaded: false, id: 9, savingID: nil))
    }

    @Test("停顿在预算内真的重排，第 3 次才停下")
    func stallRetriesAreBoundedThenPause() {
        var budget = RetryBudget()
        var actions: [TransferRetryAction] = []
        for _ in 0..<RetryBudget.limit {
            actions.append(TransferRetryPolicy.afterStall(budget: &budget, reason: "stalled"))
        }
        #expect(actions == [
            .requeue(state: .queued, reason: "stalled"),
            .requeue(state: .queued, reason: "stalled"),
            .pause(state: .retryPaused, reason: "stalled"),
        ])
        #expect(budget.shouldPause)
    }

    @Test("只有重新握手/补片可能好转的失败才自动重排")
    func failureRetryIsNarrow() {
        var keyBudget = RetryBudget()
        #expect(TransferRetryPolicy.afterFailure(.keyNotReady, budget: &keyBudget)
            == .requeue(state: .queued, reason: "keyNotReady"))
        #expect(TransferRetryPolicy.afterFailure(.keyNotReady, budget: &keyBudget)
            == .requeue(state: .queued, reason: "keyNotReady"))
        #expect(TransferRetryPolicy.afterFailure(.keyNotReady, budget: &keyBudget)
            == .pause(state: .retryPaused, reason: "keyNotReady"))

        var coverageBudget = RetryBudget()
        #expect(TransferRetryPolicy.afterFailure(.coverageIncomplete(missingSlices: 3), budget: &coverageBudget)
            == .requeue(state: .queued, reason: "coverageIncomplete"))

        // 解码/保存/内容不一致不自动重启，也不写 .queued 假装还会继续。
        for failure: TransferFailure in [.decodeFailed("x"), .saveFailed("y"), .other("empty")] {
            var fresh = RetryBudget()
            #expect(TransferRetryPolicy.afterFailure(failure, budget: &fresh)
                == .pause(state: .retryPaused, reason: "failed"))
        }
        var fresh = RetryBudget()
        #expect(TransferRetryPolicy.afterFailure(.fileHeadMismatch(expected: 1, got: 2), budget: &fresh)
            == .pause(state: .sourceChanged, reason: "fileHeadMismatch"))
        #expect(TransferRetryPolicy.afterFailure(.unknownLength, budget: &fresh)
            == .pause(state: .retryPaused, reason: "unknownLength"))
        #expect(TransferRetryPolicy.afterFailure(.fileHeadRejected(code: 1), budget: &fresh)
            == .pause(state: .sourceMissing, reason: "fileHeadRejected:1"))
    }

    @Test("新的有效进展会把重试预算清零")
    func progressResetsBudget() {
        var budget = RetryBudget()
        _ = budget.record(progressed: false)
        _ = budget.record(progressed: false)
        #expect(budget.consecutiveNoProgress == 2)
        _ = budget.record(progressed: true)
        #expect(budget.consecutiveNoProgress == 0)
        #expect(!TransferRetryPolicy.afterStall(budget: &budget, reason: "stalled").isPause)
    }

    @Test("带检查点恢复且无新增字节时不误清零重试预算，收到新字节才清零")
    func resumedCheckpointWithoutNewBytesDoesNotResetRetryBudget() {
        var progressBudget = TransferProgressBudget(
            baselineBytes: 16_000,
            retryBudget: RetryBudget(consecutiveNoProgress: 2)
        )
        // 管线汇报等于断点基线的字节数：不能重置预算。
        let sameAsBaseline = progressBudget.observe(receivedBytes: 16_000)
        let lowerThanBaseline = progressBudget.observe(receivedBytes: 15_840)
        #expect(!sameAsBaseline)
        #expect(!lowerThanBaseline)
        #expect(progressBudget.retryBudget.consecutiveNoProgress == 2)

        // 再次无进展停顿，第 3 次必须进入 retryPaused，而不是无限重试。
        var budget = progressBudget.retryBudget
        #expect(TransferRetryPolicy.afterStall(budget: &budget, reason: "stalled")
            == .pause(state: .retryPaused, reason: "stalled"))

        // 真正跨过断点基线收到新片才清零。
        let advanced = progressBudget.observe(receivedBytes: 16_160)
        #expect(advanced)
        #expect(progressBudget.baselineBytes == 16_160)
        #expect(progressBudget.retryBudget.consecutiveNoProgress == 0)
    }

    @Test("异步启动门禁在断线、取消、暂停、切 Wi-Fi 或已有任务时阻断启动")
    func startGateBlocksRaceAfterDisconnectCancelPauseOrWiFi() {
        #expect(TransferStartGate.evaluate(
            hasActiveJob: false, linkReady: true, encryptionReady: true,
            wifiActive: false, recordState: .receiving
        ) == .proceed)

        // 断线或握手未就绪：记为等待设备回来。
        #expect(TransferStartGate.evaluate(
            hasActiveJob: false, linkReady: false, encryptionReady: true,
            wifiActive: false, recordState: .receiving
        ) == .markWaitingForDevice)
        #expect(TransferStartGate.evaluate(
            hasActiveJob: false, linkReady: true, encryptionReady: false,
            wifiActive: false, recordState: .receiving
        ) == .markWaitingForDevice)
        #expect(TransferStartGate.evaluate(
            hasActiveJob: false, linkReady: true, encryptionReady: true,
            wifiActive: false, recordState: .receiving, sessionResetPending: true
        ) == .markWaitingForDevice)

        // 取消、用户暂停、放弃（nil）、切换 Wi-Fi 或已有活动任务：直接中止。
        for stoppedState: TransferTaskState? in [.cancelled, .pausedByUser, .retryPaused, nil] {
            #expect(TransferStartGate.evaluate(
                hasActiveJob: false, linkReady: true, encryptionReady: true,
                wifiActive: false, recordState: stoppedState
            ) == .abort)
        }
        #expect(TransferStartGate.evaluate(
            hasActiveJob: false, linkReady: true, encryptionReady: true,
            wifiActive: true, recordState: .receiving
        ) == .abort)
        #expect(TransferStartGate.evaluate(
            hasActiveJob: true, linkReady: true, encryptionReady: true,
            wifiActive: false, recordState: .receiving
        ) == .abort)
    }

    @Test("BeanStore 已接入断线保留与有界重排")
    func beanStoreUsesThePolicies() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Shared/BeanStore.swift"), encoding: .utf8)
        #expect(text.contains("RecordingRetention.shouldRemoveOnDisconnect"))
        #expect(text.contains("requeueForRetry("))
        #expect(text.contains("TransferRetryPolicy.afterStall"))
        #expect(text.contains("TransferRetryPolicy.afterFailure"))
        #expect(text.contains("TransferProgressBudget"))
        #expect(text.contains("TransferStartSequence.awaitStart"))
        #expect(text.contains("TransferQueueAdvance.canAdvance"))
        #expect(text.contains("prepareTransferSessionReset("))
        #expect(text.contains("beginTransferSessionReconnect()"))
        #expect(text.contains("let metrics = await pipeline.currentMetrics()"))
        // -data-dir 必须在运行期解析，录音库不能提前固化到正式目录
        #expect(text.contains("nonisolated static var dataDir: URL?"))
        #expect(text.contains("lazy var folder: URL"))
        #expect(text.contains("dataRoot.appendingPathComponent(\"Recordings\""))
        // 完成后释放上一条管线的缓冲
        #expect(text.contains("self.lastPipeline = nil"))
        #expect(text.contains("func disconnect(forget: Bool = true)"))
    }

    @Test("Wi‑Fi 快传声明本地网络用途")
    func wifiSyncDeclaresLocalNetworkUsage() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for path in ["App/Info.plist", "Mobile/Info.plist"] {
            let text = try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
            #expect(text.contains("<key>NSLocalNetworkUsageDescription</key>"))
        }
    }
}

private extension TransferRetryAction {
    var isPause: Bool {
        if case .pause = self { return true }
        return false
    }
}
