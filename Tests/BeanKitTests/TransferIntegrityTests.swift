import Foundation
import Testing
@testable import BeanKit

// MARK: - 合成包

private let generation = TransferGeneration(connection: 1, task: 1, attempt: 0)

/// 文件头：fileID u32 | 传输总长（166 字节单元）u32 | nonce 16 | 加密密钥 46 | 会话 nonce 16 | 结果码。
private func headPacket(fileID: UInt32, sizeUnits: UInt32, code: UInt8 = 0, status: UInt8 = 1) -> Packet {
    var payload = le32(fileID) + le32(sizeUnits)
    payload += [UInt8](repeating: 7, count: 16)
    payload += [UInt8](repeating: 9, count: 46)
    payload += [UInt8](repeating: 3, count: 16)
    payload += [code]
    return Packet(raw: reply(0x1A, 0x07, status: status, payload))
}

/// 切片：sequence u32 | 标志 | 160 字节 | 1 字节。
private func slicePacket(sequence: UInt32, fill: UInt8 = 0xAA) -> Packet {
    let payload = le32(sequence) + [0] + [UInt8](repeating: fill, count: Slice.dataSize) + [0]
    return Packet(raw: reply(0x1A, 0x08, payload))
}

/// 结束：1 字节 | 时长毫秒 u32 | fileID u32。
private func donePacket(fileID: UInt32, durationMs: UInt32 = 0) -> Packet {
    Packet(raw: reply(0x1A, 0x0A, [0] + le32(durationMs) + le32(fileID)))
}

private func head(_ packet: Packet) -> FileHead { FileHead(packet: packet)! }

/// 已经等到文件头、正在接收的一条任务。
private func receivingTransfer(
    fileID: UInt32 = 100,
    expectedSlices: UInt32 = 4,
    sizeUnits: UInt32? = nil,
    keyAvailable: Bool = true
) -> FileTransfer {
    var t = FileTransfer(fileID: fileID, expectedBytes: Int(expectedSlices) * Slice.dataSize, generation: generation)
    t.beginAttempt(generation)
    let units = sizeUnits ?? expectedSlices * 166
    let result = t.acceptHead(head(headPacket(fileID: fileID, sizeUnits: units)),
                              statusCode: 0, keyAvailable: keyAvailable, generation: generation)
    #expect(result == .accepted(expectedBytes: Int(expectedSlices) * Slice.dataSize))
    return t
}

private func feed(_ t: inout FileTransfer, _ packet: Packet,
                  generation g: TransferGeneration = generation,
                  now: Date = .now) -> [SliceAcceptance] {
    Slice.parse(packet).map { slice in
        t.acceptSlice(sequence: slice.sequence, decrypted: slice.data, generation: g, now: now)
    }
}

// MARK: - 阶段、失败与取消

@Test func keepsFailureAndCancellationSeparate() {
    var t = FileTransfer(fileID: 10, expectedBytes: nil, generation: generation)
    #expect(t.state == .queued)
    t.beginAttempt(generation)
    #expect(t.state == .awaitingFileHead)
    _ = t.acceptHead(head(headPacket(fileID: 10, sizeUnits: 166)), statusCode: 0, keyAvailable: true, generation: generation)
    #expect(t.state == .receiving)
    t.markVerifying()
    #expect(t.state == .verifying)
    t.markSaving()
    #expect(t.state == .saving)
    t.markCompleted()
    #expect(t.state == .completed)

    var cancelled = receivingTransfer()
    cancelled.cancel()
    #expect(cancelled.state == .cancelled)

    var failed = receivingTransfer()
    failed.fail(.keyNotReady)
    #expect(failed.state == .failed(.keyNotReady))
    #expect(failed.state != cancelled.state)
}

// MARK: - 文件边界

@Test func rejectsHeadForAnotherFileAndKeepsWaiting() {
    var t = FileTransfer(fileID: 100, expectedBytes: nil, generation: generation)
    t.beginAttempt(generation)
    let wrong = head(headPacket(fileID: 200, sizeUnits: 166))
    #expect(t.acceptHead(wrong, statusCode: 0, keyAvailable: true, generation: generation)
        == .mismatchedFile(expected: 100, got: 200))
    #expect(t.state == .awaitingFileHead)
    #expect(!t.headAccepted)

    let right = head(headPacket(fileID: 100, sizeUnits: 166))
    #expect(t.acceptHead(right, statusCode: 0, keyAvailable: true, generation: generation).isAccepted)
    #expect(t.state == .receiving)
}

@Test func rejectsNonZeroStatusCodeAndMissingKey() {
    var t = FileTransfer(fileID: 100, expectedBytes: nil, generation: generation)
    t.beginAttempt(generation)
    #expect(t.acceptHead(head(headPacket(fileID: 100, sizeUnits: 166, code: 1)),
                         statusCode: 1, keyAvailable: true, generation: generation) == .rejected(code: 1))
    #expect(t.acceptHead(head(headPacket(fileID: 100, sizeUnits: 166, code: 2)),
                         statusCode: 2, keyAvailable: true, generation: generation) == .rejected(code: 2))
    #expect(t.acceptHead(head(headPacket(fileID: 100, sizeUnits: 166)),
                         statusCode: 0, keyAvailable: false, generation: generation) == .keyNotReady)
    #expect(!t.headAccepted)
    #expect(feed(&t, slicePacket(sequence: 0)) == [.notReady])
}

@Test func rejectsSlicesBeforeTheCurrentFileHead() {
    var t = FileTransfer(fileID: 100, expectedBytes: 640, generation: generation)
    t.beginAttempt(generation)
    #expect(feed(&t, slicePacket(sequence: 0)) == [.notReady])
    #expect(t.coverage.bytes == 0)
}

@Test func onlyMatchingEndNotificationCanFinish() {
    var t = receivingTransfer(expectedSlices: 2)
    _ = feed(&t, slicePacket(sequence: 0))
    _ = feed(&t, slicePacket(sequence: 1))

    // 别的文件的结束帧不能结束本条。
    #expect(t.acceptEnd(fileID: 200, durationMs: 40, generation: generation) == .mismatched(expected: 100, got: 200))
    #expect(!t.endMatched)
    #expect(t.readiness == .endNotReceived(missingSlices: 0))

    // 文件编号 0 不是真的传完。
    #expect(t.acceptEnd(fileID: 0, durationMs: 40, generation: generation) == .unknownFileID)
    #expect(!t.endMatched)

    #expect(t.acceptEnd(fileID: 100, durationMs: 40, generation: generation) == .matched)
    #expect(t.readiness == .ready(slices: 2))
}

@Test func rejectsEndNotificationBeforeHead() {
    var t = FileTransfer(fileID: 100, expectedBytes: 640, generation: generation)
    t.beginAttempt(generation)
    #expect(t.acceptEnd(fileID: 100, durationMs: 40, generation: generation) == .withoutFileHead)
}

// MARK: - 代次

@Test func staleGenerationCallbacksCannotWriteTheNewTask() {
    var t = receivingTransfer(expectedSlices: 4)
    let attempt2 = generation.nextAttempt()
    t.beginAttempt(attempt2)
    #expect(t.state == .awaitingFileHead)

    // 旧尝试的切片、文件头、结束帧都进不来。
    #expect(feed(&t, slicePacket(sequence: 0), generation: generation) == [.staleGeneration])
    #expect(t.acceptHead(head(headPacket(fileID: 100, sizeUnits: 664)), statusCode: 0,
                         keyAvailable: true, generation: generation) == .staleGeneration)
    #expect(t.acceptEnd(fileID: 100, durationMs: 40, generation: generation) == .staleGeneration)
    #expect(t.coverage.bytes == 0)

    // 新尝试的同一批数据可以进来。
    #expect(t.acceptHead(head(headPacket(fileID: 100, sizeUnits: 664)), statusCode: 0,
                         keyAvailable: true, generation: attempt2) == .accepted(expectedBytes: 640))
    #expect(feed(&t, slicePacket(sequence: 0), generation: attempt2) == [.accepted(sequence: 0)])
    #expect(t.coverage.contiguousCount == 1)
}

// MARK: - 切片去重、冲突与覆盖

@Test func dedupesIdenticalSlicesAndReportsConflictsWithoutOverwriting() {
    var t = receivingTransfer(expectedSlices: 4)
    #expect(feed(&t, slicePacket(sequence: 0, fill: 0xAA)) == [.accepted(sequence: 0)])
    #expect(feed(&t, slicePacket(sequence: 0, fill: 0xAA)) == [.duplicate(sequence: 0)])
    #expect(feed(&t, slicePacket(sequence: 0, fill: 0xBB)) == [.conflict(sequence: 0)])
    #expect(t.coverage.contiguousCount == 1)
    #expect(t.coverage.bytes == Slice.dataSize)
    #expect(t.coverage.duplicateCount == 1)
    #expect(t.coverage.conflictCount == 1)
    #expect(Array(t.coverage.contiguousData) == [UInt8](repeating: 0xAA, count: Slice.dataSize))
}

@Test func rejectsSequencesBeyondExpectedRangeWithoutAllocatingPadding() {
    var t = receivingTransfer(expectedSlices: 4)
    // 今天日志里的形态：单个切片带着超大序号，旧实现会补出 78 MB 的零。
    #expect(feed(&t, slicePacket(sequence: 487_825)) == [.outOfRange(sequence: 487_825)])
    #expect(t.coverage.bytes == 0)
    #expect(t.coverage.aheadCount == 0)
    #expect(t.coverage.rejectedCount == 1)

    // 总长未知时也不按序号补内存：只存这一片本身。
    var unknown = FileTransfer(fileID: 101, expectedBytes: nil, generation: generation)
    unknown.beginAttempt(generation)
    _ = unknown.acceptHead(head(headPacket(fileID: 101, sizeUnits: 0xFFFF_FFFF)),
                           statusCode: 0, keyAvailable: true, generation: generation)
    #expect(unknown.expectedSlices == nil)
    #expect(feed(&unknown, slicePacket(sequence: 487_825)) == [.accepted(sequence: 487_825)])
    #expect(unknown.coverage.bytes == 0)
    #expect(unknown.coverage.aheadCount == 1)
}

@Test func progressAndResumePointFollowContiguousSlicesOnly() {
    var t = receivingTransfer(expectedSlices: 4)
    #expect(feed(&t, slicePacket(sequence: 0)) == [.accepted(sequence: 0)])
    #expect(feed(&t, slicePacket(sequence: 1)) == [.accepted(sequence: 1)])
    #expect(feed(&t, slicePacket(sequence: 3)) == [.accepted(sequence: 3)])

    // 第 3 片到了也不能越过第 2 片的缺口。
    #expect(t.coverage.contiguousCount == 2)
    #expect(t.progressBytes == 2 * Slice.dataSize)
    #expect(t.resumeOffsetUnits == 2 * 166)
    #expect(t.coverage.coveredRanges() == [0..<2, 3..<4])
    #expect(t.readiness == .waitingForMoreData(missingSlices: 2))

    #expect(feed(&t, slicePacket(sequence: 2)) == [.accepted(sequence: 2)])
    #expect(t.coverage.contiguousCount == 4)
    #expect(t.readiness == .endNotReceived(missingSlices: 0))
}

@Test func readinessWaitsForCoverageAndMatchingEndTogether() {
    var t = receivingTransfer(expectedSlices: 4)
    _ = feed(&t, slicePacket(sequence: 0))
    _ = feed(&t, slicePacket(sequence: 1))
    _ = feed(&t, slicePacket(sequence: 3))
    _ = t.acceptEnd(fileID: 100, durationMs: 80, generation: generation)

    // 结束通知到了、长度对得上，但缺第 2 片：继续补传，不能按 95%/98% 收尾。
    #expect(t.readiness == .waitingForMoreData(missingSlices: 2))
    _ = feed(&t, slicePacket(sequence: 2))
    #expect(t.readiness == .ready(slices: 4))
}

// MARK: - 停顿观察

@Test func stallObservationDrainsQueueThenResumesByGap() {
    var t = receivingTransfer(expectedSlices: 4)
    _ = feed(&t, slicePacket(sequence: 0))
    _ = feed(&t, slicePacket(sequence: 1))
    let before = t.generation

    // 队列还有积压：先排空，不当成传完。
    #expect(t.observe(idleFor: 4, backlog: 3) == .drainQueue)
    #expect(t.state == .receiving)
    #expect(t.generation == before)

    // 队列空了才按缺口续传，并换新的尝试代次。
    #expect(t.observe(idleFor: 4, backlog: 0) == .resumeFromGap(offset: 2 * 166))
    #expect(t.state == .awaitingFileHead)
    #expect(t.generation == before.nextAttempt())
    #expect(t.generation != before)

    // 续传后一直没进展：进入可恢复暂停，而不是宣告成功。
    #expect(t.observe(idleFor: 6, backlog: 0) == .pause(.stalled(noProgressAttempts: 1)))
    #expect(t.state == .paused(.stalled(noProgressAttempts: 1)))
    #expect(t.observe(idleFor: 30, backlog: 0) == .keepObserving)
}

/// 验收 N1：旧流/坏流持续送重复片和超大序号时，不能把「无进展」计时一直刷新成 0。
@Test func invalidSliceFloodCannotHoldTheJobOpen() {
    var t = receivingTransfer(expectedSlices: 4)
    let start = Date.now
    #expect(feed(&t, slicePacket(sequence: 0), now: start) == [.accepted(sequence: 0)])
    let progressed = t.lastProgress

    // 每秒都有片进来，但一条有效进展都没有。
    var clock = start
    for _ in 0..<6 {
        clock = clock.addingTimeInterval(1)
        #expect(feed(&t, slicePacket(sequence: 487_825), now: clock) == [.outOfRange(sequence: 487_825)])
        #expect(feed(&t, slicePacket(sequence: 0), now: clock) == [.duplicate(sequence: 0)])
        #expect(t.lastPacketReceived == clock)      // 包确实在到
        #expect(t.lastProgress == progressed)       // 但有效进展没动
    }
    #expect(t.coverage.contiguousCount == 1)

    // 按有效进展算已经静默 6 秒：先按缺口续传；预算用尽后进入可恢复暂停，不能无限挂着。
    let idle = clock.timeIntervalSince(t.lastProgress)
    #expect(idle >= 3)
    #expect(t.observe(idleFor: idle, backlog: 0) == .resumeFromGap(offset: 1 * 166))
    #expect(t.state == .awaitingFileHead)

    // 续传之后仍然没有文件头/有效片：按 5 秒窗口进入可恢复暂停，不会静默挂着。
    #expect(t.observe(idleFor: 5.5, backlog: 0) == .pause(.stalled(noProgressAttempts: 1)))
    #expect(t.state == .paused(.stalled(noProgressAttempts: 1)))
}

@Test func stallObservationFinishesOnlyWhenReady() {
    var t = receivingTransfer(expectedSlices: 2)
    _ = feed(&t, slicePacket(sequence: 0))
    _ = feed(&t, slicePacket(sequence: 1))
    _ = t.acceptEnd(fileID: 100, durationMs: 40, generation: generation)
    #expect(t.readiness == .ready(slices: 2))
    #expect(t.observe(idleFor: 4, backlog: 0) == .finish)
}

@Test func stallFourAndTenSecondsRecoversCompleteAudio() {
    let totalSlices: UInt32 = 6
    let reference = (0..<totalSlices).map { [UInt8](repeating: UInt8(0x30 + $0), count: Slice.dataSize) }
    var t = receivingTransfer(expectedSlices: totalSlices)
    let t0 = Date.now

    // 先收第 0、1 片，随后模拟 4 秒停顿。
    #expect(feed(&t, slicePacket(sequence: 0, fill: 0x30), now: t0) == [.accepted(sequence: 0)])
    #expect(feed(&t, slicePacket(sequence: 1, fill: 0x31), now: t0) == [.accepted(sequence: 1)])
    let t4 = t0.addingTimeInterval(4)
    #expect(t.observe(idleFor: t4.timeIntervalSince(t.lastProgress), backlog: 0, now: t4)
        == .resumeFromGap(offset: 2 * 166))
    #expect(t.state == .awaitingFileHead)

    // 第一次按缺口续传后收到第 2、3 片，再模拟 10 秒停顿。
    let g2 = t.generation
    #expect(t.acceptHead(head(headPacket(fileID: 100, sizeUnits: totalSlices * 166)),
                         statusCode: 0, keyAvailable: true, generation: g2, now: t4).isAccepted)
    #expect(feed(&t, slicePacket(sequence: 2, fill: 0x32), generation: g2, now: t4) == [.accepted(sequence: 2)])
    #expect(feed(&t, slicePacket(sequence: 3, fill: 0x33), generation: g2, now: t4) == [.accepted(sequence: 3)])
    let t14 = t4.addingTimeInterval(10)
    #expect(t.observe(idleFor: t14.timeIntervalSince(t.lastProgress), backlog: 0, now: t14)
        == .resumeFromGap(offset: 4 * 166))

    // 第二次续传收齐剩余第 4、5 片及结束通知。
    let g3 = t.generation
    #expect(t.acceptHead(head(headPacket(fileID: 100, sizeUnits: totalSlices * 166)),
                         statusCode: 0, keyAvailable: true, generation: g3, now: t14).isAccepted)
    #expect(feed(&t, slicePacket(sequence: 4, fill: 0x34), generation: g3, now: t14) == [.accepted(sequence: 4)])
    #expect(feed(&t, slicePacket(sequence: 5, fill: 0x35), generation: g3, now: t14) == [.accepted(sequence: 5)])
    #expect(t.acceptEnd(fileID: 100, durationMs: 120, generation: g3, now: t14) == .matched)
    #expect(t.readiness == .ready(slices: totalSlices))
    #expect(t.assembledData == Data(reference.flatMap { $0 }))
}

// MARK: - 未知总长

@Test func unknownLengthNeedsMatchedEndAndDuration() {
    var t = FileTransfer(fileID: 100, expectedBytes: nil, generation: generation)
    t.beginAttempt(generation)
    _ = t.acceptHead(head(headPacket(fileID: 100, sizeUnits: 0xFFFF_FFFF)),
                     statusCode: 0, keyAvailable: true, generation: generation)
    #expect(t.expectedSlices == nil)
    for s in 0..<4 { _ = feed(&t, slicePacket(sequence: UInt32(s))) }
    #expect(t.readiness == .endNotReceived(missingSlices: 0))

    // 结束通知没有时长：不能确认，保留待验证。
    #expect(t.acceptEnd(fileID: 100, durationMs: 0, generation: generation) == .matched)
    #expect(t.expectedSlices == nil)
    #expect(t.readiness == .unknownLength)

    // 结束通知带时长，可以据此定长度并核对连续覆盖。
    #expect(t.acceptEnd(fileID: 100, durationMs: 80, generation: generation) == .matched)
    #expect(t.expectedSlices == 4)
    #expect(t.readiness == .ready(slices: 4))
}

// MARK: - 今天异常的脱敏回放

/// 单个切片不可能承载 78 MB / 96 MB 音频；大序号来自旧流或解析错误。
/// 用合成包回放：超大序号被拒收，不补零、不把缓冲区算大、不因别的文件的结束帧收尾。
@Test(arguments: [78_052_000, 96_887_200, 96_899_040])
func replayHugeSingleSliceCannotFakeCompletion(reportedBytes: Int) {
    let fileID: UInt32 = 0x6AF5_1FD4
    let expectedSlices: UInt32 = 3_000          // 480 KB，远小于日志里的“已收”字节数
    var t = receivingTransfer(fileID: fileID, expectedSlices: expectedSlices)

    let sequence = UInt32(reportedBytes / Slice.dataSize)
    #expect(feed(&t, slicePacket(sequence: sequence)) == [.outOfRange(sequence: sequence)])

    #expect(t.coverage.bytes == 0)
    #expect(t.coverage.rejectedCount == 1)
    #expect(t.progressBytes < 4 * Slice.dataSize)
    #expect(t.readiness == .waitingForMoreData(missingSlices: Int(expectedSlices)))

    // 迟到的是别的文件的结束帧：不能结束当前文件。
    #expect(t.acceptEnd(fileID: fileID &+ 7, durationMs: 60_000, generation: generation)
        == .mismatched(expected: fileID, got: fileID &+ 7))
    #expect(t.readiness != .ready(slices: t.coverage.contiguousCount))
    #expect(!t.endMatched)
    #expect(t.state == .receiving)
}

/// 请求 ID 与文件头 ID 不一致：文件头不能套用到当前任务上，密钥也不该拿来解密。
@Test func replayMismatchedHeadDoesNotBecomeTheCurrentFile() {
    let requested: UInt32 = 0x6AF5_1FD4
    var t = FileTransfer(fileID: requested, expectedBytes: 480_000, generation: generation)
    t.beginAttempt(generation)
    let stale = head(headPacket(fileID: requested &- 60, sizeUnits: 2_892))
    #expect(t.acceptHead(stale, statusCode: 0, keyAvailable: true, generation: generation)
        == .mismatchedFile(expected: requested, got: requested &- 60))
    #expect(!t.headAccepted)
    #expect(t.expectedBytes == 480_000)
    #expect(feed(&t, slicePacket(sequence: 0)) == [.notReady])
    #expect(t.coverage.bytes == 0)
}

/// 切片本身没有 fileID：换文件时能证明的只有「旧代次的回调和旧文件头之后的切片被拒绝」。
/// 设备流是否真的切换，必须真机验证；这里固定本地隔离的行为。
@Test func fileSwitchRejectsOldGenerationAndSlicesBeforeNewHead() {
    let a = TransferGeneration(connection: 1, task: 1, attempt: 0)
    var first = FileTransfer(fileID: 100, expectedBytes: 320, generation: a)
    first.beginAttempt(a)
    _ = first.acceptHead(head(headPacket(fileID: 100, sizeUnits: 332)), statusCode: 0, keyAvailable: true, generation: a)
    _ = feed(&first, slicePacket(sequence: 0, fill: 0x11), generation: a)

    // 新文件：新任务代次。
    let b = a.nextTask()
    var second = FileTransfer(fileID: 200, expectedBytes: 320, generation: b)
    second.beginAttempt(b)
    // 旧任务迟到的切片不能写进新任务。
    #expect(feed(&second, slicePacket(sequence: 1, fill: 0x11), generation: a) == [.staleGeneration])
    // 新任务的文件头还没到：即便是新代次，切片也不收。
    #expect(feed(&second, slicePacket(sequence: 0, fill: 0x22), generation: b) == [.notReady])
    #expect(second.coverage.bytes == 0)

    // 新文件头到了才开始收。
    _ = second.acceptHead(head(headPacket(fileID: 200, sizeUnits: 332)), statusCode: 0, keyAvailable: true, generation: b)
    #expect(feed(&second, slicePacket(sequence: 0, fill: 0x22), generation: b) == [.accepted(sequence: 0)])
    #expect(second.coverage.contiguousCount == 1)
}

private extension HeadAcceptance {
    var isAccepted: Bool {
        if case .accepted = self { return true }
        return false
    }
}

// MARK: - 落盘提交

@Test func audioCommitReplacesThePairOnlyAfterEverythingIsReady() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beankit-commit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let wav = dir.appendingPathComponent("1.wav")
    let ogg = dir.appendingPathComponent("1.ogg")
    let candidateWav = dir.appendingPathComponent(".1.candidate.wav")
    let candidateOgg = dir.appendingPathComponent(".1.candidate.ogg")
    try Data("old-wav".utf8).write(to: wav)
    try Data("old-ogg".utf8).write(to: ogg)
    try Data("new-wav".utf8).write(to: candidateWav)
    try Data("new-ogg".utf8).write(to: candidateOgg)

    try AudioFileCommit.replace([
        .init(candidate: candidateWav, destination: wav),
        .init(candidate: candidateOgg, destination: ogg),
    ])
    #expect(try Data(contentsOf: wav) == Data("new-wav".utf8))
    #expect(try Data(contentsOf: ogg) == Data("new-ogg".utf8))
    #expect(!FileManager.default.fileExists(atPath: candidateWav.path))
}

@Test func audioCommitFailureRestoresTheExistingFiles() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("beankit-commit-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }

    let wav = dir.appendingPathComponent("1.wav")
    let ogg = dir.appendingPathComponent("1.ogg")
    let candidateWav = dir.appendingPathComponent(".1.candidate.wav")
    try Data("old-wav".utf8).write(to: wav)
    try Data("old-ogg".utf8).write(to: ogg)
    try Data("new-wav".utf8).write(to: candidateWav)

    // 第二个候选文件不存在：第一个已经换上去的必须退回旧文件。
    #expect(throws: (any Error).self) {
        try AudioFileCommit.replace([
            .init(candidate: candidateWav, destination: wav),
            .init(candidate: dir.appendingPathComponent("missing.ogg"), destination: ogg),
        ])
    }
    #expect(try Data(contentsOf: wav) == Data("old-wav".utf8))
    #expect(try Data(contentsOf: ogg) == Data("old-ogg".utf8))
    let leftovers = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasSuffix(".bak") }
    #expect(leftovers.isEmpty)
}
