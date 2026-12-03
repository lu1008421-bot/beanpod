import Foundation
import Testing
@testable import BeanKit

private let gen = TransferGeneration(connection: 1, task: 1, attempt: 0)

private func makeStore() throws -> (TransferStore, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("beankit-store-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (TransferStore(root: root), root)
}

private func headPacket(fileID: UInt32, sizeUnits: UInt32) -> Packet {
    var payload = le32(fileID) + le32(sizeUnits)
    payload += [UInt8](repeating: 7, count: 16)
    payload += [UInt8](repeating: 9, count: 46)
    payload += [UInt8](repeating: 3, count: 16)
    payload += [0]
    return Packet(raw: reply(0x1A, 0x07, status: 1, payload))
}

private func head(_ packet: Packet) -> FileHead { FileHead(packet: packet)! }

private func slicePacket(sequence: UInt32, fill: UInt8) -> Packet {
    let payload = le32(sequence) + [0] + [UInt8](repeating: fill, count: Slice.dataSize) + [0]
    return Packet(raw: reply(0x1A, 0x08, payload))
}

private func feed(_ t: inout FileTransfer, _ packet: Packet,
                  generation g: TransferGeneration = gen) -> [SliceAcceptance] {
    Slice.parse(packet).map {
        t.acceptSlice(sequence: $0.sequence, decrypted: $0.data, generation: g)
    }
}

private func checkpoint(_ store: TransferStore, _ transfer: FileTransfer, from start: Int,
                        createdAt: Date = .now) async throws -> TransferCheckpoint {
    let all = transfer.coverage.contiguousData
    let chunk = Data(all[start...])
    return try await store.writeCheckpoint(CheckpointUpdate(
        deviceID: "device-abc",
        fileID: transfer.fileID,
        expectedBytes: transfer.expectedBytes,
        expectedSlices: transfer.expectedSlices,
        durationMs: nil,
        createdAt: createdAt,
        startOffset: start,
        contiguousSlices: transfer.coverage.contiguousCount,
        newBytes: chunk
    ))
}

// MARK: - 队列

@Test func queueRoundTripsInUserOrder() throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    let tasks = [
        TransferTaskRecord(deviceID: "d1", fileID: 30, expectedBytes: 3200, durationMs: 400,
                           createdAt: t0, queueIndex: 2, state: .queued),
        TransferTaskRecord(deviceID: "d1", fileID: 10, expectedBytes: 1600, durationMs: 200,
                           createdAt: t0, queueIndex: 1, state: .waitingForDevice),
        TransferTaskRecord(deviceID: "d1", fileID: 20, expectedBytes: 1600, durationMs: 200,
                           createdAt: t0, queueIndex: 3, state: .cancelled),
    ]
    store.saveQueue(tasks)
    // 串行队列：先等一次空写，确保前面的 saveQueue 已经执行。
    let loaded = store.loadQueue()
    #expect(loaded.map(\.fileID) == [10, 30, 20])
    #expect(loaded.map(\.state) == [.waitingForDevice, .queued, .cancelled])
    #expect(loaded.filter(\.isResumable).map(\.fileID) == [10, 30])
}

@Test func cancelledAndUserPausedTasksAreNotAutoResumed() {
    let base = TransferTaskRecord(deviceID: "d", fileID: 1, expectedBytes: nil, durationMs: nil,
                                  createdAt: .now, queueIndex: 0, state: .queued)
    var cancelled = base; cancelled.state = .cancelled
    var userPaused = base; userPaused.state = .pausedByUser
    var retryPaused = base; retryPaused.state = .retryPaused
    var missing = base; missing.state = .sourceMissing
    var waiting = base; waiting.state = .waitingForDevice
    #expect(!cancelled.isResumable && !userPaused.isResumable && !retryPaused.isResumable && !missing.isResumable)
    #expect(waiting.isResumable)
}

// MARK: - 检查点

@Test func checkpointAppendsOnlyToTheCommittedRange() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    var t = FileTransfer(fileID: 7, expectedBytes: 10 * Slice.dataSize, generation: gen)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: 7, sizeUnits: 10 * 166)),
                     statusCode: 0, keyAvailable: true, generation: gen)
    for i in 0..<6 { _ = feed(&t, slicePacket(sequence: UInt32(i), fill: UInt8(i))) }

    let first = try await checkpoint(store, t, from: 0)
    #expect(first.contiguousSlices == 6)
    #expect(first.contiguousBytes == 6 * Slice.dataSize)

    for i in 6..<10 { _ = feed(&t, slicePacket(sequence: UInt32(i), fill: UInt8(i))) }
    let second = try await checkpoint(store, t, from: 6 * Slice.dataSize)
    #expect(second.contiguousSlices == 10)
    #expect(second.generation == first.generation + 1)

    // 模拟检查点之后写了但没提交的尾巴：加载时应截到最后提交的连续范围。
    let part = store.partURL(deviceID: "device-abc", fileID: 7)
    let handle = try FileHandle(forWritingTo: part)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data([0xFF, 0xEE, 0xDD]))
    try handle.close()

    let stored = await store.load(deviceID: "device-abc", fileID: 7)
    #expect(stored?.checkpoint.contiguousSlices == 10)
    #expect(stored?.data.count == 10 * Slice.dataSize)
    #expect(stored?.recoveredFromPrevious == false)
    let size = (try FileManager.default.attributesOfItem(atPath: part.path)[.size] as? NSNumber)?.intValue
    #expect(size == 10 * Slice.dataSize)
}

@Test func corruptCurrentCheckpointFallsBackToPrevious() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    var t = FileTransfer(fileID: 9, expectedBytes: 10 * Slice.dataSize, generation: gen)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: 9, sizeUnits: 10 * 166)),
                     statusCode: 0, keyAvailable: true, generation: gen)
    for i in 0..<4 { _ = feed(&t, slicePacket(sequence: UInt32(i), fill: UInt8(i))) }
    let first = try await checkpoint(store, t, from: 0)
    for i in 4..<8 { _ = feed(&t, slicePacket(sequence: UInt32(i), fill: UInt8(i))) }
    _ = try await checkpoint(store, t, from: 4 * Slice.dataSize)

    // current 半写：直接写坏。
    try Data("{not json".utf8).write(to: store.checkpointURL(deviceID: "device-abc", fileID: 9))
    let stored = await store.load(deviceID: "device-abc", fileID: 9)
    #expect(stored?.recoveredFromPrevious == true)
    #expect(stored?.checkpoint.generation == first.generation)
    #expect(stored?.checkpoint.contiguousSlices == 4)
    #expect(stored?.data.count == 4 * Slice.dataSize)
    #expect(Array(stored?.data.prefix(Slice.dataSize) ?? Data()) == [UInt8](repeating: 0, count: Slice.dataSize))
}

@Test func missingOrUnreadableCheckpointYieldsNoResumePoint() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    var t = FileTransfer(fileID: 11, expectedBytes: 2 * Slice.dataSize, generation: gen)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: 11, sizeUnits: 2 * 166)),
                     statusCode: 0, keyAvailable: true, generation: gen)
    _ = feed(&t, slicePacket(sequence: 0, fill: 1))
    _ = try await checkpoint(store, t, from: 0)
    try Data("broken".utf8).write(to: store.checkpointURL(deviceID: "device-abc", fileID: 11))

    // 没有 prev 可用：不把损坏的 sidecar 当断点。
    let stored = await store.load(deviceID: "device-abc", fileID: 11)
    #expect(stored == nil)
}

@Test func discardRemovesOnlyTheRequestedTask() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    for id: UInt32 in [1, 2] {
        try await store.writeCheckpoint(CheckpointUpdate(deviceID: "d", fileID: id, expectedBytes: nil,
                                                         expectedSlices: nil, durationMs: nil,
                                                         createdAt: .now, startOffset: 0,
                                                         contiguousSlices: 1,
                                                         newBytes: Data(repeating: 0, count: Slice.dataSize)))
    }
    store.discard(deviceID: "d", fileID: 1)
    let first = await store.load(deviceID: "d", fileID: 1)
    let second = await store.load(deviceID: "d", fileID: 2)
    #expect(first == nil)
    #expect(second != nil)
}

// MARK: - 偏移与重试

@Test func retryBudgetOnlyCountsConsecutiveNoProgress() {
    var budget = RetryBudget()
    #expect(budget.record(progressed: false) == false)
    #expect(budget.record(progressed: false) == false)
    #expect(budget.shouldPause == false)
    #expect(budget.record(progressed: true) == false)   // 有新片：归零
    #expect(budget.consecutiveNoProgress == 0)
    #expect(budget.record(progressed: false) == false)
    #expect(budget.record(progressed: false) == false)
    #expect(budget.record(progressed: false) == true)   // 连续三次
    #expect(budget.shouldPause)
}

@Test func resumeOverlapUses166ByteUnitsAndKeepsThreeSlices() {
    #expect(ResumeOverlap.firstSequence(contiguousSlices: 10) == 7)
    #expect(ResumeOverlap.requestUnits(contiguousSlices: 10) == 7 * 166)
    #expect(ResumeOverlap.requestedSequences(contiguousSlices: 10) == 7..<10)
    #expect(ResumeOverlap.requestUnits(contiguousSlices: 2) == 0)
    #expect(ResumeOverlap.requestedSequences(contiguousSlices: 2) == 0..<2)
    // 音频位置仍是片数 × 160。
    #expect(SliceCoverage.audioOffset(7) == 7 * 160)
}

@Test func seededOverlapIsDuplicateWhenEqualAndConflictWhenDifferent() throws {
    let reference = (0..<4).map { [UInt8](repeating: UInt8($0 + 1), count: Slice.dataSize) }
    let flat = reference.flatMap { $0 }
    var t = FileTransfer(fileID: 12, expectedBytes: 8 * Slice.dataSize, generation: gen, resumingFrom: flat)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: 12, sizeUnits: 8 * 166)),
                     statusCode: 0, keyAvailable: true, generation: gen)
    #expect(t.resumedFromCheckpoint)
    #expect(t.coverage.contiguousCount == 4)

    #expect(feed(&t, slicePacket(sequence: 1, fill: 2)) == [.duplicate(sequence: 1)])
    #expect(feed(&t, slicePacket(sequence: 2, fill: 99)) == [.conflict(sequence: 2)])
    #expect(t.coverage.contiguousCount == 4)
    #expect(t.coverage.conflictCount == 1)
}

// MARK: - 10% / 50% / 90% 断点续传回放

@Test func resumeAtTenFiftyNinetyPercentProducesIdenticalAudio() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let total = 100
    let reference = (0..<total).map { [UInt8](repeating: UInt8(($0 * 7 + 3) % 251), count: Slice.dataSize) }
    let referenceData = Data(reference.flatMap { $0 })
    var resumePoints: [(slices: Int, offsetUnits: UInt32)] = []
    var storedData = Data()
    var start = 0

    for mark in [10, 50, 90] {
        // 首次或上一轮重启：从磁盘检查点恢复连续前缀。
        var t = FileTransfer(fileID: 21, expectedBytes: total * Slice.dataSize, generation: gen,
                             resumingFrom: storedData.isEmpty ? nil : [UInt8](storedData))
        t.beginAttempt(gen)
        _ = t.acceptHead(head(headPacket(fileID: 21, sizeUnits: UInt32(total * 166))),
                         statusCode: 0, keyAvailable: true, generation: gen)
        let startSlices = t.coverage.contiguousCount
        if startSlices > 0 {
            resumePoints.append((Int(startSlices), ResumeOverlap.requestUnits(contiguousSlices: startSlices)))
            // 设备先在请求偏移处重发少量重叠片：内容应完全相同。
            for s in ResumeOverlap.requestedSequences(contiguousSlices: startSlices) {
                #expect(feed(&t, slicePacket(sequence: s, fill: UInt8((Int(s) * 7 + 3) % 251)))
                        == [.duplicate(sequence: s)])
            }
        }
        for s in Int(startSlices)..<mark {
            #expect(feed(&t, slicePacket(sequence: UInt32(s), fill: UInt8((s * 7 + 3) % 251)))
                    == [.accepted(sequence: UInt32(s))])
        }
        _ = try await checkpoint(store, t, from: start)
        start = mark * Slice.dataSize
        // 模拟进程被杀：重新从磁盘读，而不是继续用内存。
        guard let loaded = await store.load(deviceID: "device-abc", fileID: 21) else {
            Issue.record("检查点应当在 \(mark)% 可读")
            return
        }
        #expect(loaded.checkpoint.contiguousSlices == UInt32(mark))
        storedData = loaded.data
    }

    // 最后一次从 90% 续到 100%，再核对完整内容。
    var final = FileTransfer(fileID: 21, expectedBytes: total * Slice.dataSize, generation: gen,
                             resumingFrom: [UInt8](storedData))
    final.beginAttempt(gen)
    _ = final.acceptHead(head(headPacket(fileID: 21, sizeUnits: UInt32(total * 166))),
                         statusCode: 0, keyAvailable: true, generation: gen)
    for s in 90..<total {
        #expect(feed(&final, slicePacket(sequence: UInt32(s), fill: UInt8((s * 7 + 3) % 251)))
                == [.accepted(sequence: UInt32(s))])
    }
    #expect(final.coverage.contiguousCount == UInt32(total))
    #expect(final.assembledData == referenceData)
    #expect(resumePoints.map(\.offsetUnits) == [7 * 166, 47 * 166])
}

@Test func deviceUsingRelativeSequenceAfterResumeIsDetectedAsConflict() throws {
    let persisted = (0..<10).map { [UInt8](repeating: UInt8($0 + 1), count: Slice.dataSize) }.flatMap { $0 }
    var t = FileTransfer(fileID: 31, expectedBytes: 20 * Slice.dataSize, generation: gen, resumingFrom: persisted)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: 31, sizeUnits: 20 * 166)),
                     statusCode: 0, keyAvailable: true, generation: gen)
    // 设备若把序号重新从 0 开始，第一片就会和已存内容冲突；不能混拼。
    #expect(feed(&t, slicePacket(sequence: 0, fill: 200)) == [.conflict(sequence: 0)])
    #expect(t.coverage.contiguousCount == 10)
    #expect(t.coverage.conflictCount == 1)
}

@Test func inconsistentCheckpointMetadataIsIgnored() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    var t = FileTransfer(fileID: 41, expectedBytes: 4 * Slice.dataSize, generation: gen)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: 41, sizeUnits: 4 * 166)),
                     statusCode: 0, keyAvailable: true, generation: gen)
    for i in 0..<2 { _ = feed(&t, slicePacket(sequence: UInt32(i), fill: UInt8(i))) }
    var cp = try await checkpoint(store, t, from: 0)
    cp.contiguousSlices = 99   // 和 contiguousBytes 对不上
    let encoder = JSONEncoder()
    encoder.dateEncodingStrategy = .secondsSince1970
    encoder.outputFormatting = [.sortedKeys]
    try encoder.encode(cp).write(to: store.checkpointURL(deviceID: "device-abc", fileID: 41))

    let stored = await store.load(deviceID: "device-abc", fileID: 41)
    #expect(stored == nil)
}

@Test func checkpointRefusesToWritePastATruncatedPart() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    var t = FileTransfer(fileID: 42, expectedBytes: 4 * Slice.dataSize, generation: gen)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: 42, sizeUnits: 4 * 166)),
                     statusCode: 0, keyAvailable: true, generation: gen)
    for i in 0..<4 { _ = feed(&t, slicePacket(sequence: UInt32(i), fill: UInt8(i))) }
    let first = try await checkpoint(store, t, from: 0)

    let part = store.partURL(deviceID: "device-abc", fileID: 42)
    let handle = try FileHandle(forUpdating: part)
    try handle.truncate(atOffset: 100)
    try handle.close()

    // 已提交 640 字节，但片段只剩 100 字节：不能装作还能从 640 续写。
    await #expect(throws: TransferStoreError.self) {
        try await store.writeCheckpoint(CheckpointUpdate(
            deviceID: "device-abc", fileID: 42,
            expectedBytes: first.expectedBytes, expectedSlices: first.expectedSlices,
            durationMs: nil, createdAt: first.createdAt,
            startOffset: 4 * Slice.dataSize, contiguousSlices: 4,
            newBytes: Data()))
    }
    // 原来的 sidecar 仍在，便于用 prev 回退。
    #expect((await store.load(deviceID: "device-abc", fileID: 42)) == nil)
}

// MARK: - 回连恢复策略

private func task(_ id: UInt32, index: Int, state: TransferTaskState,
                  device: String = "d", durationMs: UInt32? = 200,
                  protocolVersion: Int = TransferProtocol.version) -> TransferTaskRecord {
    TransferTaskRecord(deviceID: device, fileID: id, expectedBytes: 1600, durationMs: durationMs,
                       protocolVersion: protocolVersion, createdAt: .now, queueIndex: index,
                       state: state)
}

@Test func restorePlanKeepsUserOrderAndSkipsStoppedTasks() {
    let records = [
        task(30, index: 3, state: .queued),
        task(10, index: 1, state: .waitingForDevice),
        task(20, index: 2, state: .cancelled),
        task(40, index: 4, state: .pausedByUser),
        task(50, index: 5, state: .retryPaused),
    ]
    let remote = Dictionary(uniqueKeysWithValues: [10, 20, 30, 40, 50].map {
        (UInt32($0), RemoteFileIdentity(fileID: UInt32($0), durationMs: 200, audioBytes: 1600))
    })
    let plan = TransferRestorePolicy.plan(records: records, deviceID: "d", remote: remote, activeFileID: 0)
    // 用户原来的顺序（10 在 30 前），取消/暂停/连续失败都不自动恢复。
    #expect(plan.resumeOrder == [10, 30])
}

@Test func restorePlanFlagsMissingChangedAndProtocolMismatch() {
    let records = [
        task(1, index: 1, state: .queued),                       // 源文件不存在
        task(2, index: 2, state: .queued, durationMs: 5_000),    // 时长变了
        task(3, index: 3, state: .queued, protocolVersion: 0),   // 协议版本变了
        task(4, index: 4, state: .queued),                       // 还在录
        task(5, index: 5, state: .queued),                       // 正常
    ]
    let remote: [UInt32: RemoteFileIdentity] = [
        2: .init(fileID: 2, durationMs: 8_000, audioBytes: 64_000),
        3: .init(fileID: 3, durationMs: 200, audioBytes: 1_600),
        4: .init(fileID: 4, durationMs: 200, audioBytes: 1_600),
        5: .init(fileID: 5, durationMs: 200, audioBytes: 1_600),
    ]
    let plan = TransferRestorePolicy.plan(records: records, deviceID: "d", remote: remote, activeFileID: 4)
    #expect(plan.resumeOrder == [5])
    #expect(plan.records.first { $0.fileID == 1 }?.state == .sourceMissing)
    #expect(plan.records.first { $0.fileID == 2 }?.state == .sourceChanged)
    #expect(plan.records.first { $0.fileID == 3 }?.state == .sourceChanged)
    #expect(plan.records.first { $0.fileID == 3 }?.reason == "protocolVersion")
    // 还在录的那条保持等待，不误报「文件不存在」。
    #expect(plan.records.first { $0.fileID == 4 }?.state == .queued)
}

@Test func restorePlanIgnoresAnotherDeviceAndSupportsManualQueueWithoutAutoDownloadFlag() {
    let records = [
        task(1, index: 1, state: .queued, device: "other"),
        task(2, index: 2, state: .queued, device: "d"),
    ]
    let remote = Dictionary(uniqueKeysWithValues: [1, 2].map {
        (UInt32($0), RemoteFileIdentity(fileID: UInt32($0), durationMs: 200, audioBytes: 1600))
    })
    let plan = TransferRestorePolicy.plan(records: records, deviceID: "d", remote: remote, activeFileID: 0)
    #expect(plan.resumeOrder == [2])
}

@Test func synchronousCheckpointAndQueueSupportNormalExit() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let record = TransferTaskRecord(deviceID: "d", fileID: 51, expectedBytes: 320,
                                    durationMs: 40, createdAt: .now, queueIndex: 1, state: .receiving)
    store.saveQueueSynchronously([record])
    let checkpoint = try store.writeCheckpointSynchronously(CheckpointUpdate(
        deviceID: "device-abc", fileID: 51, expectedBytes: 320, expectedSlices: 2,
        durationMs: 40, createdAt: record.createdAt, startOffset: 0, contiguousSlices: 2,
        newBytes: Data(repeating: 0x5A, count: 2 * Slice.dataSize)))
    #expect(checkpoint.contiguousSlices == 2)

    let loadedQueue = store.loadQueue()
    #expect(loadedQueue.map(\.fileID) == [51])
    let stored = await store.load(deviceID: "device-abc", fileID: 51)
    #expect(stored?.data.count == 2 * Slice.dataSize)
}
