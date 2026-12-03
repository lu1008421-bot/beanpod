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

    @Test("BeanStore 已接入断线保留与有界重排")
    func beanStoreUsesThePolicies() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let text = try String(contentsOf: root.appendingPathComponent("Shared/BeanStore.swift"), encoding: .utf8)
        #expect(text.contains("RecordingRetention.shouldRemoveOnDisconnect"))
        #expect(text.contains("requeueForRetry("))
        #expect(text.contains("TransferRetryPolicy.afterStall"))
        #expect(text.contains("TransferRetryPolicy.afterFailure"))
        // 完成后释放上一条管线的缓冲
        #expect(text.contains("self.lastPipeline = nil"))
    }
}

private extension TransferRetryAction {
    var isPause: Bool {
        if case .pause = self { return true }
        return false
    }
}
