import Foundation
import Testing
@testable import BeanKit

/// 用真实的启动顺序和队列收尾判断，在可控挂起点模拟用户操作；不复制 BeanStore 的门禁逻辑。
@MainActor
private final class StartScenario {
    var environment: TransferStartEnvironment
    var queue: [UInt32]
    var started: [UInt32] = []
    var results: [UInt32: TransferStartResult] = [:]
    var loadedIDs: [UInt32] = []
    var checkpoint: StoredTransfer?
    var faultID: UInt32?
    var faultPoint: TransferStartSuspensionPoint?
    var mutation: (@MainActor (StartScenario) -> Void)?

    init(environment: TransferStartEnvironment, queue: [UInt32]) {
        self.environment = environment
        self.queue = queue
    }

    func driveNext() async {
        guard !queue.isEmpty else { return }
        let id = queue.removeFirst()
        let result = await TransferStartSequence.awaitStart(
            id: id,
            environment: { self.environment },
            drain: {},
            stopBarrierPending: { true },
            consumeStopBarrier: {},
            stopBarrierWait: {},
            loadCheckpoint: {
                self.loadedIDs.append(id)
                return self.checkpoint
            },
            suspension: { point in
                if id == self.faultID, point == self.faultPoint { self.mutation?(self) }
            }
        )
        results[id] = result
        if case .ready = result {
            started.append(id)
            return
        }
        // BeanStore 在门禁中止后清启动标记，再走同一套收尾判断。
        guard TransferQueueAdvance.canAdvance(queueEmpty: queue.isEmpty,
                                              environment: environment),
              !queue.isEmpty else { return }
        environment.recordState = .receiving
        await driveNext()
    }
}

private func runtime(recordState: TransferTaskState?) -> TransferStartEnvironment {
    TransferStartEnvironment(hasActiveJob: false, linkReady: true, encryptionReady: true,
                             wifiActive: false, recordState: recordState)
}

private func checkpointFor(_ id: UInt32, slices: UInt32 = 3) -> StoredTransfer {
    let data = Data(repeating: 7, count: Int(slices) * Slice.dataSize)
    return StoredTransfer(
        checkpoint: TransferCheckpoint(
            deviceID: "qa-device",
            fileID: id,
            expectedBytes: data.count,
            expectedSlices: slices,
            durationMs: slices * 20,
            createdAt: Date(timeIntervalSinceReferenceDate: 0),
            updatedAt: Date(timeIntervalSinceReferenceDate: 0),
            contiguousSlices: slices,
            contiguousBytes: data.count,
            writeMillis: 1,
            generation: 1
        ),
        data: data
    )
}

@Test @MainActor func pausedStartingDownloadDoesNotStartButNextOneDoes() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [100, 200])
    scenario.faultID = 100
    scenario.faultPoint = .afterDrain
    // 用户在上一条管线排空期间点了暂停。
    scenario.mutation = { $0.environment.recordState = .pausedByUser }

    await scenario.driveNext()

    #expect(scenario.results[100] == .aborted)
    #expect(!scenario.loadedIDs.contains(100))
    #expect(scenario.started == [200])
    #expect(scenario.results[200] == .ready(checkpoint: nil))
}

@Test @MainActor func cancelledStartingDownloadDoesNotStartButNextOneDoes() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [101, 201])
    scenario.faultID = 101
    scenario.faultPoint = .beforeStopBarrier
    // 单条取消（放弃）A：记录被删掉/取消，B 还在队列里。
    scenario.mutation = { $0.environment.recordState = .cancelled }

    await scenario.driveNext()

    #expect(scenario.results[101] == .aborted)
    #expect(scenario.started == [201])
}

@Test @MainActor func cancelAllDuringStartDoesNotLaunchAnything() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [102, 202])
    scenario.faultID = 102
    scenario.faultPoint = .afterDrain
    scenario.mutation = {
        $0.environment.recordState = .cancelled
        $0.queue.removeAll()
    }

    await scenario.driveNext()

    #expect(scenario.results[102] == .aborted)
    #expect(scenario.started.isEmpty)
}

@Test @MainActor func disconnectDuringStartWaitsForDeviceAndDoesNotStartNext() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [103, 203])
    scenario.faultID = 103
    scenario.faultPoint = .afterDrain
    scenario.mutation = {
        $0.environment.linkReady = false
        $0.environment.encryptionReady = false
    }

    await scenario.driveNext()

    #expect(scenario.results[103] == .waitingForDevice)
    #expect(!scenario.loadedIDs.contains(103))
    #expect(scenario.started.isEmpty)
}

@Test @MainActor func sessionResetPendingWaitsForDeviceThenResumesCheckpoint() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [107, 207])
    scenario.environment.sessionResetPending = true

    await scenario.driveNext()

    #expect(scenario.results[107] == .waitingForDevice)
    #expect(!scenario.loadedIDs.contains(107))
    #expect(scenario.started.isEmpty)
    #expect(scenario.queue == [207])

    let checkpoint = checkpointFor(207)
    scenario.checkpoint = checkpoint
    scenario.environment.sessionResetPending = false
    await scenario.driveNext()

    #expect(scenario.results[207] == .ready(checkpoint: checkpoint))
    #expect(scenario.loadedIDs.contains(207))
    #expect(scenario.started == [207])
}

@Test @MainActor func pausedTransferWithSessionResetHoldsQueueUntilDeviceReturns() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [108, 208, 308])
    scenario.faultID = 108
    scenario.faultPoint = .afterDrain
    scenario.mutation = {
        $0.environment.recordState = .pausedByUser
        $0.environment.sessionResetPending = true
    }

    await scenario.driveNext()

    #expect(scenario.results[108] == .aborted)
    #expect(scenario.started.isEmpty)
    #expect(scenario.queue == [208, 308])

    let checkpoint = checkpointFor(208)
    scenario.checkpoint = checkpoint
    scenario.environment.recordState = .receiving
    scenario.environment.sessionResetPending = false
    await scenario.driveNext()

    #expect(scenario.results[208] == .ready(checkpoint: checkpoint))
    #expect(scenario.started == [208])
    #expect(scenario.queue == [308])
}

@Test @MainActor func wifiSwitchDuringStartDoesNotLaunchBleDownload() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [104, 204])
    scenario.faultID = 104
    scenario.faultPoint = .afterDrain
    scenario.mutation = { $0.environment.wifiActive = true }

    await scenario.driveNext()

    #expect(scenario.results[104] == .aborted)
    #expect(scenario.started.isEmpty)
}

@Test @MainActor func completedStartLeavesTheNextQueuedTaskForFinishPath() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [105, 205])

    await scenario.driveNext()

    #expect(scenario.results[105] == .ready(checkpoint: nil))
    #expect(scenario.loadedIDs == [105])
    #expect(scenario.started == [105])
    #expect(scenario.queue == [205])
}

@Test @MainActor func abortedStartWithoutQueuedWorkJustStops() async {
    let scenario = StartScenario(environment: runtime(recordState: .receiving), queue: [106])
    scenario.faultID = 106
    scenario.faultPoint = .afterDrain
    scenario.mutation = { $0.environment.recordState = .pausedByUser }

    await scenario.driveNext()

    #expect(scenario.results[106] == .aborted)
    #expect(scenario.started.isEmpty)
}

@Test func queueAdvanceBlocksWhenLinkWifiOrEncryptionIsNotReady() {
    let ready = runtime(recordState: nil)
    #expect(TransferQueueAdvance.canAdvance(queueEmpty: false, environment: ready))

    var noLink = ready; noLink.linkReady = false
    var noKey = ready; noKey.encryptionReady = false
    var wifi = ready; wifi.wifiActive = true
    var active = ready; active.hasActiveJob = true
    var resetting = ready; resetting.sessionResetPending = true

    #expect(!TransferQueueAdvance.canAdvance(queueEmpty: false, environment: noLink))
    #expect(!TransferQueueAdvance.canAdvance(queueEmpty: false, environment: noKey))
    #expect(!TransferQueueAdvance.canAdvance(queueEmpty: false, environment: wifi))
    #expect(!TransferQueueAdvance.canAdvance(queueEmpty: false, environment: active))
    #expect(!TransferQueueAdvance.canAdvance(queueEmpty: false, environment: resetting))
    #expect(!TransferQueueAdvance.canAdvance(queueEmpty: true, environment: ready))
}
