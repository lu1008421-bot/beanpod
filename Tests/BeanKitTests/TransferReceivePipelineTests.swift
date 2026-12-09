import Foundation
import Testing
@testable import BeanKit

private let sessionKey = [UInt8](repeating: 0x42, count: 32)
private let fileKey = [UInt8](repeating: 0x11, count: 32)
private let fileNonce = [UInt8](repeating: 0x22, count: 16)
private let sessionNonce = [UInt8](repeating: 0x33, count: 16)
private let generation = TransferGeneration(connection: 1, task: 7, attempt: 0)

private func reply(_ type: UInt8, _ id: UInt8, status: UInt8 = 1, _ payload: [UInt8]) -> Packet {
    let total = 9 + payload.count + 1
    var raw: [UInt8] = [0x09, 0xFF, 0x00, 0x00, status, type, id,
                        UInt8(total & 0xFF), UInt8((total >> 8) & 0xFF)]
    raw += payload
    raw.append(Frame.checksum(raw[...]))
    return Packet(raw: raw)
}

private func headPacket(fileID: UInt32, slices: UInt32, keyAvailable: Bool = true) -> Packet {
    let plain: [UInt8] = Array("soundcored3200".utf8) + fileKey
    let encrypted = keyAvailable
        ? (aesCTR(key: sessionKey, iv: sessionNonce, data: plain) ?? [])
        : [UInt8](repeating: 0, count: 46)
    var payload = le32(fileID) + le32(slices * 166)
    payload += fileNonce
    payload += encrypted
    payload += sessionNonce
    payload += [0]
    return reply(0x1A, 0x07, payload)
}

private func plainSlice(_ sequence: UInt32, fill: UInt8? = nil) -> [UInt8] {
    let value = fill ?? UInt8(truncatingIfNeeded: sequence)
    return [UInt8](repeating: value, count: Slice.dataSize)
}

private func slicePacket(_ sequence: UInt32, plain: [UInt8]) -> Packet {
    let decryptor = FileDecryptor(key: fileKey, nonce: fileNonce)
    let encrypted = decryptor.decrypt(plain, sequence: sequence)
    let payload = le32(sequence) + [0] + encrypted + [0]
    return reply(0x1A, 0x08, payload)
}

private func donePacket(fileID: UInt32) -> Packet {
    reply(0x1A, 0x0A, [0] + le32(UInt32(0)) + le32(fileID))
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T

    init(_ value: T) { self.value = value }

    func with<R>(_ body: (inout T) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

private struct Context {
    let pipeline: TransferReceivePipeline
    let checkpoints: LockedBox<[CheckpointUpdate]>
    let progressTimes: LockedBox<[Date]>

    init(fileID: UInt32 = 900, slices: UInt32, keyAvailable: Bool = true,
         writer: (@Sendable (CheckpointUpdate) throws -> TransferCheckpoint)? = nil) {
        let checkpoints = LockedBox<[CheckpointUpdate]>([])
        let progressTimes = LockedBox<[Date]>([])
        let pipeline = TransferReceivePipeline(
            fileID: fileID,
            expectedBytes: Int(slices) * Slice.dataSize,
            generation: generation,
            decryptorFactory: keyAvailable ? FileKeyFactory(sessionKey: sessionKey) : nil,
            context: TransferReceiveContext(deviceID: "dev", durationMs: 0, createdAt: .now),
            checkpointWriter: writer ?? { update in
                checkpoints.with { $0.append(update) }
                return TransferCheckpoint(
                    deviceID: update.deviceID, fileID: update.fileID,
                    expectedBytes: update.expectedBytes, expectedSlices: update.expectedSlices,
                    durationMs: update.durationMs, createdAt: update.createdAt, updatedAt: .now,
                    contiguousSlices: update.contiguousSlices,
                    contiguousBytes: update.startOffset + update.newBytes.count,
                    writeMillis: 1.5, generation: 1
                )
            }
        )
        pipeline.onProgress = { _ in progressTimes.with { $0.append(.now) } }
        pipeline.start()
        self.pipeline = pipeline
        self.checkpoints = checkpoints
        self.progressTimes = progressTimes
    }
}

@Suite("串行接收管线")
struct TransferReceivePipelineTests {
    @Test("头/切片/结束按序处理，完成数据与检查点一致")
    func orderedCompletion() async {
        let count: UInt32 = 40
        let context = Context(slices: count)
        let completion: TransferReceiveCompletion = await withCheckedContinuation { continuation in
            context.pipeline.onReady = { continuation.resume(returning: $0) }
            context.pipeline.ingest(headPacket(fileID: 900, slices: count))
            let slices = (0..<count).map { slicePacket($0, plain: plainSlice($0)) }
            context.pipeline.ingest(slices)
            context.pipeline.ingest(donePacket(fileID: 900))
        }

        var expected = [UInt8]()
        for sequence in 0..<count { expected += plainSlice(sequence) }
        #expect(Array(completion.data) == expected)
        #expect(completion.metrics.uniqueAudioBytes == Int(count) * Slice.dataSize)
        #expect(completion.metrics.missingSlices == 0)
        #expect(completion.metrics.duplicateSlices == 0)
        #expect(completion.metrics.conflictSlices == 0)
        #expect(completion.persistedBytes == expected.count)
        let progressCount = context.progressTimes.with { $0.count }
        #expect(progressCount <= 4)

        let written = context.checkpoints.with { $0 }
        #expect(!written.isEmpty)
        let bytes = written.reduce(into: [UInt8]()) { $0 += $1.newBytes }
        #expect(bytes == expected)
    }

    @Test("重复、冲突、缺片与唯一字节计数")
    func metricsCountDuplicateConflictAndMissing() async throws {
        let context = Context(slices: 4)
        context.pipeline.ingest(headPacket(fileID: 900, slices: 4))
        context.pipeline.ingest(slicePacket(0, plain: plainSlice(0, fill: 0xA0)))
        context.pipeline.ingest(slicePacket(0, plain: plainSlice(0, fill: 0xA0)))
        context.pipeline.ingest(slicePacket(1, plain: plainSlice(1, fill: 0xB0)))
        context.pipeline.ingest(slicePacket(1, plain: plainSlice(1, fill: 0xBF)))
        context.pipeline.ingest(slicePacket(3, plain: plainSlice(3, fill: 0xD0)))
        context.pipeline.ingest(donePacket(fileID: 900))

        // 结束帧到了但缺 #2：先记一次缺口续传，不完成。
        var waited = 0
        while await context.pipeline.currentMetrics().resumeCount == 0, waited < 200 {
            try await Task.sleep(for: .milliseconds(10))
            waited += 1
        }
        let partial = await context.pipeline.currentMetrics()
        #expect(partial.missingSlices == 2)
        #expect(partial.duplicateSlices == 1)
        #expect(partial.conflictSlices == 1)
        #expect(partial.uniqueAudioBytes == 3 * Slice.dataSize)

        let completion: TransferReceiveCompletion = await withCheckedContinuation { continuation in
            context.pipeline.onReady = { continuation.resume(returning: $0) }
            // 模拟续传：设备重新发文件头后补齐 #2，再发结束帧。
            context.pipeline.ingest(headPacket(fileID: 900, slices: 4))
            context.pipeline.ingest(slicePacket(2, plain: plainSlice(2, fill: 0xC0)))
            context.pipeline.ingest(donePacket(fileID: 900))
        }
        #expect(completion.metrics.missingSlices == 0)
        #expect(completion.metrics.duplicateSlices == 1)
        #expect(completion.metrics.conflictSlices == 1)
        #expect(completion.metrics.uniqueAudioBytes == 4 * Slice.dataSize)
        #expect(completion.data.count == 4 * Slice.dataSize)
    }

    @Test("错文件头回传为文件不匹配，不写入切片")
    func mismatchedHeadFails() async {
        let context = Context(slices: 8)
        let failure: TransferFailure = await withCheckedContinuation { continuation in
            context.pipeline.onFailure = { failure, _, _ in continuation.resume(returning: failure) }
            context.pipeline.ingest(headPacket(fileID: 901, slices: 8))
            context.pipeline.ingest(slicePacket(0, plain: plainSlice(0)))
        }
        #expect(failure == .fileHeadMismatch(expected: 900, got: 901))
    }

    @Test("密钥没就绪时拒绝开始")
    func missingKeyFails() async {
        let context = Context(slices: 8, keyAvailable: false)
        let failure: TransferFailure = await withCheckedContinuation { continuation in
            context.pipeline.onFailure = { failure, _, _ in continuation.resume(returning: failure) }
            context.pipeline.ingest(headPacket(fileID: 900, slices: 8, keyAvailable: false))
        }
        #expect(failure == .keyNotReady)
    }

    @Test("检查点写盘失败只记录日志，不丢已完成数据")
    func checkpointFailureDoesNotBlockCompletion() async {
        struct WriteError: Error {}
        let context = Context(slices: 2, writer: { _ in throw WriteError() })
        let logs = LockedBox<[String]>([])
        context.pipeline.onLog = { text in logs.with { $0.append(text) } }
        let completion: TransferReceiveCompletion = await withCheckedContinuation { continuation in
            context.pipeline.onReady = { continuation.resume(returning: $0) }
            context.pipeline.ingest(headPacket(fileID: 900, slices: 2))
            context.pipeline.ingest([slicePacket(0, plain: plainSlice(0)), slicePacket(1, plain: plainSlice(1))])
            context.pipeline.ingest(donePacket(fileID: 900))
        }
        #expect(completion.data.count == 2 * Slice.dataSize)
        #expect(logs.with { $0.contains { $0.contains("检查点写入失败") } })
    }

    @Test("缺片时连续 3 轮收到结束通知按预算暂停，不再永久挂起")
    func missingSlicesEndExhaustionEmitsPauseInsteadOfHanging() async {
        let context = Context(slices: 4)
        let resumes = LockedBox<Int>(0)

        let pausedReason: TransferPauseReason = await withCheckedContinuation { continuation in
            context.pipeline.onResume = { _, _ in
                resumes.with { $0 += 1 }
                // 模拟设备重试仍没补齐第 2 片，直接再次发文件头和结束帧。
                context.pipeline.ingest(headPacket(fileID: 900, slices: 4))
                context.pipeline.ingest(donePacket(fileID: 900))
            }
            context.pipeline.onPause = { reason, _, _, _ in
                continuation.resume(returning: reason)
            }
            context.pipeline.ingest(headPacket(fileID: 900, slices: 4))
            context.pipeline.ingest([
                slicePacket(0, plain: plainSlice(0)),
                slicePacket(1, plain: plainSlice(1)),
                slicePacket(3, plain: plainSlice(3)),
            ])
            context.pipeline.ingest(donePacket(fileID: 900))
        }

        #expect(resumes.with { $0 } == 2)
        #expect(pausedReason == .missingSlices(count: 2))
    }
}
