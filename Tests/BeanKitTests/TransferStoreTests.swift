import AVFoundation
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

private func markedSlicePacket(sequence: UInt32, fill: UInt8, marked: Bool) -> Packet {
    let payload = le32(sequence) + [marked ? 1 : 0] + [UInt8](repeating: fill, count: Slice.dataSize) + [0]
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

@Test func transferIdentityPrefersNormalizedSerialAndRemembersEitherBLEKey() {
    let serialID = DeviceIdentity.transferID(serial: " ABC123 ", legacyKey: "MAC-1")
    #expect(serialID == DeviceIdentity.transferID(serial: "abc123", legacyKey: "MAC-2"))
    #expect(serialID != DeviceIdentity.transferID(serial: nil, legacyKey: "MAC-1"))
    #expect(DeviceIdentity.transferID(serial: " ", legacyKey: "MAC-1")
            == DeviceIdentity.hash("MAC-1"))
    #expect(DeviceIdentity.hasRememberedPeripheral(mac: "AA:BB", uuid: nil))
    #expect(DeviceIdentity.hasRememberedPeripheral(mac: nil, uuid: "UUID"))
    #expect(!DeviceIdentity.hasRememberedPeripheral(mac: nil, uuid: " "))
}

@Test func deviceMigrationMovesCheckpointAndRewritesItsIdentity() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }
    _ = try await store.writeCheckpoint(CheckpointUpdate(
        deviceID: "old-device", fileID: 42, expectedBytes: 320, expectedSlices: 2,
        durationMs: 2000, createdAt: .now, startOffset: 0, contiguousSlices: 1,
        newBytes: Data(repeating: 7, count: Slice.dataSize), marks: [0]
    ))

    let migrated = store.migrateDevice(from: "old-device", to: "serial-device", fileIDs: [42])
    #expect(migrated == [42])
    #expect(store.partialByteCount(deviceID: "old-device", fileID: 42) == 0)
    let loaded = await store.load(deviceID: "serial-device", fileID: 42)
    #expect(loaded?.checkpoint.deviceID == "serial-device")
    #expect(loaded?.checkpoint.contiguousSlices == 1)
    #expect(loaded?.checkpoint.marks == [0])
    #expect(loaded?.data.count == Slice.dataSize)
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

@Test func marksSurviveBLEWiFiHandoffAndWiFiReconnect() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let total = 100
    let fileID: UInt32 = 66
    let expectedBytes = total * Slice.dataSize
    let fill: (Int) -> UInt8 = { UInt8(($0 * 7 + 3) % 251) }

    // 蓝牙先收到 40%：1 和 20 两处是用户点的重点标记，随连续范围一起提交。
    var ble = FileTransfer(fileID: fileID, expectedBytes: expectedBytes, generation: gen)
    ble.beginAttempt(gen)
    _ = ble.acceptHead(head(headPacket(fileID: fileID, sizeUnits: UInt32(total * 166))),
                       statusCode: 0, keyAvailable: true, generation: gen)
    for s in 0..<40 {
        _ = feed(&ble, markedSlicePacket(sequence: UInt32(s), fill: fill(s), marked: s == 1 || s == 20))
    }
    _ = try await store.writeCheckpoint(CheckpointUpdate(
        deviceID: "device-abc", fileID: fileID, expectedBytes: expectedBytes,
        expectedSlices: UInt32(total), durationMs: UInt32(total * 20), createdAt: .now,
        startOffset: 0, contiguousSlices: 40,
        newBytes: Data(ble.coverage.contiguousData), marks: [1, 20]
    ))

    let bleCheckpoint = try #require(await store.load(deviceID: "device-abc", fileID: fileID))
    #expect(bleCheckpoint.checkpoint.committedMarks == [1, 20])

    // 切到 Wi‑Fi：新通道必须从同一个检查点恢复标记，而不是从空集开始。
    let wifi = WiFiFileState(fileID: fileID, expectedBytes: expectedBytes, stored: bleCheckpoint)
    #expect(wifi.marks == [1, 20])
    _ = wifi.acceptHead(head(headPacket(fileID: fileID, sizeUnits: UInt32(total * 166))),
                        statusCode: 0, keyAvailable: true)
    for s in ResumeOverlap.firstSequence(contiguousSlices: 40)..<70 {
        let acceptance = wifi.acceptSlice(sequence: s,
                                          decrypted: [UInt8](repeating: fill(Int(s)), count: Slice.dataSize))
        if case .accepted = acceptance, s == 65 { wifi.recordMark(s) }
    }
    let wifiPersisted = await wifi.persist(store: store, deviceID: "device-abc",
                                           durationMs: UInt32(total * 20), createdAt: .now)
    #expect(wifiPersisted)
    #expect(wifi.marks == [1, 20, 65])

    // Wi‑Fi 中途断线再连：第二次建状态仍要恢复早/中标记，再补到 100%。
    let wifiCheckpoint = try #require(await store.load(deviceID: "device-abc", fileID: fileID))
    #expect(wifiCheckpoint.checkpoint.committedMarks == [1, 20, 65])
    let resumed = WiFiFileState(fileID: fileID, expectedBytes: expectedBytes, stored: wifiCheckpoint)
    #expect(resumed.marks == [1, 20, 65])
    _ = resumed.acceptHead(head(headPacket(fileID: fileID, sizeUnits: UInt32(total * 166))),
                           statusCode: 0, keyAvailable: true)
    for s in ResumeOverlap.firstSequence(contiguousSlices: 70)..<UInt32(total) {
        let acceptance = resumed.acceptSlice(sequence: s,
                                             decrypted: [UInt8](repeating: fill(Int(s)), count: Slice.dataSize))
        if case .accepted = acceptance, s == 96 { resumed.recordMark(s) }
    }
    _ = resumed.acceptEnd(fileID: fileID, durationMs: UInt32(total * 20))
    #expect(resumed.marks == [1, 20, 65, 96])
    #expect(resumed.readiness == .ready(slices: UInt32(total)))
    let resumedPersisted = await resumed.persist(store: store, deviceID: "device-abc",
                                                 durationMs: UInt32(total * 20), createdAt: .now)
    #expect(resumedPersisted)
    let final = try #require(await store.load(deviceID: "device-abc", fileID: fileID))
    #expect(final.checkpoint.committedMarks == [1, 20, 65, 96])
}

@Test func legacyCheckpointWithoutMarksStillResumes() async throws {
    let (store, root) = try makeStore()
    defer { try? FileManager.default.removeItem(at: root) }

    let fileID: UInt32 = 67
    var t = FileTransfer(fileID: fileID, expectedBytes: 10 * Slice.dataSize, generation: gen)
    t.beginAttempt(gen)
    _ = t.acceptHead(head(headPacket(fileID: fileID, sizeUnits: UInt32(10 * 166))),
                     statusCode: 0, keyAvailable: true, generation: gen)
    for s in 0..<5 { _ = feed(&t, slicePacket(sequence: UInt32(s), fill: UInt8(s))) }
    _ = try await checkpoint(store, t, from: 0)

    // 模拟旧版 sidecar：没有 marks 字段。解码不能失败，恢复标记为空。
    let url = store.checkpointURL(deviceID: "device-abc", fileID: fileID)
    let data = try Data(contentsOf: url)
    var object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    object.removeValue(forKey: "marks")
    try JSONSerialization.data(withJSONObject: object).write(to: url)

    let loaded = try #require(await store.load(deviceID: "device-abc", fileID: fileID))
    #expect(loaded.checkpoint.marks == nil)
    #expect(loaded.checkpoint.committedMarks.isEmpty)
    #expect(loaded.checkpoint.contiguousSlices == 5)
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

// MARK: - 真实 Opus 音频续传与解码失败保护

private func encodePadded160ByteOpusSlices(seconds: Int = 2) throws -> [[UInt8]] {
    let pcm = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 1, interleaved: false)!
    let opus = try #require(OpusDecoder.opusFormat())
    let encoder = try #require(AVAudioConverter(from: pcm, to: opus))
    encoder.bitRate = 32_000
    let src = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(48000 * seconds))!
    src.frameLength = src.frameCapacity
    for i in 0..<Int(src.frameLength) {
        src.floatChannelData![0][i] = 0.5 * sin(Float(i) * 2 * .pi * 440 / 48000)
    }

    var rawPackets: [Data] = []
    nonisolated(unsafe) var pending: AVAudioPCMBuffer? = src
    while true {
        let out = AVAudioCompressedBuffer(format: opus, packetCapacity: 8, maximumPacketSize: 1500)
        var err: NSError?
        let status = encoder.convert(to: out, error: &err) { _, st in
            if let b = pending { pending = nil; st.pointee = .haveData; return b }
            st.pointee = .endOfStream; return nil
        }
        for n in 0..<Int(out.packetCount) {
            let d = out.packetDescriptions![n]
            rawPackets.append(Data(bytes: out.data.advanced(by: Int(d.mStartOffset)), count: Int(d.mDataByteSize)))
        }
        if status != .haveData { break }
    }
    #expect(rawPackets.count >= 95)

    // RFC 6716 Code 3 单帧带 padding 封装为严格 160 字节切片，供 OggOpus 与 OpusDecoder 真实解码。
    return try rawPackets.map { packet in
        let bytes = Array(packet)
        try #require(bytes.count >= 2 && bytes.count <= 157 && (bytes[0] & 0x03) == 0)
        let padLen = 158 - bytes.count
        var padded = [UInt8]()
        padded.reserveCapacity(Slice.dataSize)
        padded.append((bytes[0] & 0xFC) | 0x03)
        padded.append(0x41)
        padded.append(UInt8(padLen))
        padded.append(contentsOf: bytes.dropFirst())
        padded.append(contentsOf: repeatElement(0, count: padLen))
        #expect(padded.count == Slice.dataSize)
        return padded
    }
}

private func opusHeadPacket(fileID: UInt32, slices: UInt32, sessionKey: [UInt8],
                            fileKey: [UInt8], fileNonce: [UInt8], sessionNonce: [UInt8]) -> Packet {
    let plainKey: [UInt8] = Array("soundcored3200".utf8) + fileKey
    let encrypted = aesCTR(key: sessionKey, iv: sessionNonce, data: plainKey) ?? []
    var payload = le32(fileID) + le32(slices * 166)
    payload += fileNonce
    payload += encrypted
    payload += sessionNonce
    payload += [0]
    return Packet(raw: reply(0x1A, 0x07, status: 1, payload))
}

private func opusEncryptedSlicePacket(sequence: UInt32, plain: [UInt8], marked: Bool,
                                      fileKey: [UInt8], fileNonce: [UInt8]) -> Packet {
    let decryptor = FileDecryptor(key: fileKey, nonce: fileNonce)
    let encrypted = decryptor.decrypt(plain, sequence: sequence)
    let payload = le32(sequence) + [marked ? 1 : 0] + encrypted + [0]
    return Packet(raw: reply(0x1A, 0x08, status: 1, payload))
}

private func opusDonePacket(fileID: UInt32, durationMs: UInt32) -> Packet {
    Packet(raw: reply(0x1A, 0x0A, status: 1, [0] + le32(durationMs) + le32(fileID)))
}

@Test func resumedRealOpusAudioMatchesUninterruptedWAVDurationAndMarks() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beankit-opus-resume-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let frames = try encodePadded160ByteOpusSlices(seconds: 2)
    let totalSlices = UInt32(frames.count)
    let expectedBytes = frames.count * Slice.dataSize
    let durationMs = totalSlices * 20
    let fileID: UInt32 = 808
    // 标在早/中/晚三段：断线前的标记必须从检查点恢复，不能只靠尾段重发。
    let markedSequences: Set<UInt32> = [1, totalSlices / 2, totalSlices - 5, totalSlices - 2]
    let fileKey = [UInt8](repeating: 0x3A, count: 32)
    let fileNonce = [UInt8](repeating: 0x71, count: 16)

    // 路径 A：无中断完整接收 → 封装 Ogg + 解码 WAV，作为参考真值。
    let refSessionKey = [UInt8](repeating: 0x11, count: 32)
    let refSessionNonce = [UInt8](repeating: 0x22, count: 16)
    let refPipeline = TransferReceivePipeline(
        fileID: fileID, expectedBytes: expectedBytes,
        generation: TransferGeneration(connection: 1, task: 1, attempt: 0),
        decryptorFactory: FileKeyFactory(sessionKey: refSessionKey),
        context: TransferReceiveContext(deviceID: "ref", durationMs: durationMs, createdAt: .now),
        checkpointWriter: nil
    )
    refPipeline.start()
    let refCompletion: TransferReceiveCompletion = await withCheckedContinuation { continuation in
        refPipeline.onReady = { continuation.resume(returning: $0) }
        refPipeline.ingest(opusHeadPacket(fileID: fileID, slices: totalSlices,
                                          sessionKey: refSessionKey, fileKey: fileKey,
                                          fileNonce: fileNonce, sessionNonce: refSessionNonce))
        let packets = (0..<totalSlices).map { seq in
            opusEncryptedSlicePacket(sequence: seq, plain: frames[Int(seq)],
                                     marked: markedSequences.contains(seq),
                                     fileKey: fileKey, fileNonce: fileNonce)
        }
        refPipeline.ingest(packets)
        refPipeline.ingest(opusDonePacket(fileID: fileID, durationMs: durationMs))
    }
    let refWAV = dir.appendingPathComponent("reference.wav")
    let refDuration = try OpusDecoder.writeWAV(packets: OggOpus.frames(fromRaw: refCompletion.data), to: refWAV)
    let refWAVBytes = try Data(contentsOf: refWAV)
    #expect(refCompletion.marks == markedSequences)

    // 路径 B：10% / 50% / 90% 断线，每段换新会话密钥并从 TransferStore 检查点 + 3 片重叠校验恢复。
    let store = TransferStore(root: dir.appendingPathComponent("Transfers", isDirectory: true))
    let cuts = [totalSlices / 10, totalSlices / 2, (totalSlices * 9) / 10]
    let created = Date.now

    for (round, cut) in cuts.enumerated() {
        let loaded = await store.load(deviceID: "dev-opus", fileID: fileID)
        let persisted = loaded.map { [UInt8]($0.data) }
        let startSlices = loaded?.checkpoint.contiguousSlices ?? 0
        let sessionKey = [UInt8](repeating: UInt8(0x40 + round), count: 32)
        let sessionNonce = [UInt8](repeating: UInt8(0x80 + round), count: 16)
        let pipeline = TransferReceivePipeline(
            fileID: fileID, expectedBytes: expectedBytes,
            generation: TransferGeneration(connection: UInt32(round + 1), task: 1, attempt: 0),
            resumingFrom: persisted,
            decryptorFactory: FileKeyFactory(sessionKey: sessionKey),
            context: TransferReceiveContext(deviceID: "dev-opus", durationMs: durationMs, createdAt: created),
            checkpointWriter: { try store.writeCheckpointSynchronously($0) },
            resumingMarks: loaded?.checkpoint.committedMarks ?? []
        )
        pipeline.start()
        pipeline.ingest(opusHeadPacket(fileID: fileID, slices: totalSlices,
                                       sessionKey: sessionKey, fileKey: fileKey,
                                       fileNonce: fileNonce, sessionNonce: sessionNonce))
        let firstSeq = startSlices > 0 ? ResumeOverlap.firstSequence(contiguousSlices: startSlices) : 0
        let batch = (firstSeq..<cut).map { seq in
            opusEncryptedSlicePacket(sequence: seq, plain: frames[Int(seq)],
                                     marked: markedSequences.contains(seq),
                                     fileKey: fileKey, fileNonce: fileNonce)
        }
        pipeline.ingest(batch)
        await pipeline.drain()
        pipeline.flushSynchronously()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            pipeline.stop(flush: false) { continuation.resume() }
        }
        let after = try #require(await store.load(deviceID: "dev-opus", fileID: fileID))
        #expect(after.checkpoint.contiguousSlices == cut)
        #expect(after.checkpoint.committedMarks == markedSequences.filter { $0 < cut })
    }

    // 90% → 100% 最终段：从最后一次检查点恢复并送入重叠片 + 剩余片 + 结束帧。
    let finalLoaded = try #require(await store.load(deviceID: "dev-opus", fileID: fileID))
    let finalStart = finalLoaded.checkpoint.contiguousSlices
    #expect(finalStart == cuts.last)
    // 断线前写入的早/中标记必须还在检查点里。
    #expect(finalLoaded.checkpoint.committedMarks.contains(1))
    #expect(finalLoaded.checkpoint.committedMarks.contains(totalSlices / 2))
    let finalSessionKey = [UInt8](repeating: 0x99, count: 32)
    let finalSessionNonce = [UInt8](repeating: 0xAA, count: 16)
    let finalPipeline = TransferReceivePipeline(
        fileID: fileID, expectedBytes: expectedBytes,
        generation: TransferGeneration(connection: 99, task: 1, attempt: 0),
        resumingFrom: [UInt8](finalLoaded.data),
        decryptorFactory: FileKeyFactory(sessionKey: finalSessionKey),
        context: TransferReceiveContext(deviceID: "dev-opus", durationMs: durationMs, createdAt: created),
        checkpointWriter: { try store.writeCheckpointSynchronously($0) },
        resumingMarks: finalLoaded.checkpoint.committedMarks
    )
    finalPipeline.start()
    let resumedCompletion: TransferReceiveCompletion = await withCheckedContinuation { continuation in
        finalPipeline.onReady = { continuation.resume(returning: $0) }
        finalPipeline.ingest(opusHeadPacket(fileID: fileID, slices: totalSlices,
                                            sessionKey: finalSessionKey, fileKey: fileKey,
                                            fileNonce: fileNonce, sessionNonce: finalSessionNonce))
        let firstSeq = ResumeOverlap.firstSequence(contiguousSlices: finalStart)
        let tailPackets = (firstSeq..<totalSlices).map { seq in
            opusEncryptedSlicePacket(sequence: seq, plain: frames[Int(seq)],
                                     marked: markedSequences.contains(seq),
                                     fileKey: fileKey, fileNonce: fileNonce)
        }
        finalPipeline.ingest(tailPackets)
        finalPipeline.ingest(opusDonePacket(fileID: fileID, durationMs: durationMs))
    }

    let resumedWAV = dir.appendingPathComponent("resumed.wav")
    let resumedOgg = dir.appendingPathComponent("resumed.ogg")
    let resumedPackets = OggOpus.frames(fromRaw: resumedCompletion.data)
    try OggOpus.mux(packets: resumedPackets).write(to: resumedOgg)
    let resumedDuration = try OpusDecoder.writeWAV(packets: resumedPackets, to: resumedWAV)
    let resumedWAVBytes = try Data(contentsOf: resumedWAV)

    #expect(resumedCompletion.data == refCompletion.data)
    #expect(resumedCompletion.marks == refCompletion.marks)
    #expect(resumedDuration == refDuration)
    #expect(resumedWAVBytes == refWAVBytes)
    #expect(OggOpus.packets(fromOgg: try Data(contentsOf: resumedOgg)).count == frames.count)
}

@Test func decodeFailureProtectsExistingValidAudioFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beankit-decode-fail-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let wav = dir.appendingPathComponent("42.wav")
    let ogg = dir.appendingPathComponent("42.ogg")
    let existingWAV = Data("valid-existing-wav".utf8)
    let existingOGG = Data("valid-existing-ogg".utf8)
    try existingWAV.write(to: wav)
    try existingOGG.write(to: ogg)

    let candidateOGG = dir.appendingPathComponent(".42.candidate.ogg")
    let candidateWAV = dir.appendingPathComponent(".42.candidate.wav")
    defer {
        try? FileManager.default.removeItem(at: candidateOGG)
        try? FileManager.default.removeItem(at: candidateWAV)
    }

    // 构造无法解出有效声音的损坏切片（160 字节全 0 非法长度/帧）。
    let corruptPackets = [Data](repeating: Data(repeating: 0x00, count: Slice.dataSize), count: 5)
    try OggOpus.mux(packets: corruptPackets).write(to: candidateOGG)

    // 先写候选并解码：必须抛错且不能执行替换提交。
    #expect(throws: (any Error).self) {
        _ = try OpusDecoder.writeWAV(packets: corruptPackets, to: candidateWAV)
        try AudioFileCommit.replace([
            .init(candidate: candidateWAV, destination: wav),
            .init(candidate: candidateOGG, destination: ogg),
        ])
    }

    #expect(try Data(contentsOf: wav) == existingWAV)
    #expect(try Data(contentsOf: ogg) == existingOGG)
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".bak") }
    #expect(leftovers.isEmpty)
}
