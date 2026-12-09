import Foundation
import Testing
@testable import BeanKit

private final class ThroughputBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func with<R>(_ body: (inout T) -> R) -> R {
        lock.lock(); defer { lock.unlock() }
        return body(&value)
    }
}

private final class MainHeartbeat: @unchecked Sendable {
    private let lock = NSLock()
    private var running = true
    private var last = Date.now
    private var maximumGap: Double = 0

    func start() {
        DispatchQueue.main.async { [weak self] in self?.tick() }
    }

    private func tick() {
        let now = Date.now
        lock.lock()
        if running {
            maximumGap = max(maximumGap, now.timeIntervalSince(last) * 1000)
            last = now
        }
        let keepGoing = running
        lock.unlock()
        if keepGoing {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.005) { [weak self] in self?.tick() }
        }
    }

    func stop() -> Double {
        lock.lock(); defer { lock.unlock() }
        running = false
        return maximumGap
    }
}

private func benchReply(_ type: UInt8, _ id: UInt8, _ payload: [UInt8]) -> Packet {
    let total = 9 + payload.count + 1
    var raw: [UInt8] = [0x09, 0xFF, 0x00, 0x00, 0x01, type, id,
                        UInt8(total & 0xFF), UInt8((total >> 8) & 0xFF)]
    raw += payload
    raw.append(Frame.checksum(raw[...]))
    return Packet(raw: raw)
}

@Suite("大文件接收吞吐")
struct TransferThroughputTests {
    /// 需要显式开启：BEANPOD_RUN_LARGE_TRANSFER_BENCH=1 swift test --filter TransferThroughput
    @Test(.enabled(if: ProcessInfo.processInfo.environment["BEANPOD_RUN_LARGE_TRANSFER_BENCH"] == "1"))
    func synthetic124MegabyteTransfer() async throws {
        let sliceCount: UInt32 = 812_647          // 812647 × 160 B ≈ 124.0 MiB
        let sessionKey = [UInt8](repeating: 0x42, count: 32)
        let fileKey = [UInt8](repeating: 0x11, count: 32)
        let fileNonce = [UInt8](repeating: 0x22, count: 16)
        let sessionNonce = [UInt8](repeating: 0x33, count: 16)
        let decryptor = FileDecryptor(key: fileKey, nonce: fileNonce)
        let plain = [UInt8](repeating: 0x5A, count: Slice.dataSize)
        let variants = (0..<256).map { decryptor.decrypt(plain, sequence: UInt32($0)) }
        let generation = TransferGeneration(connection: 1, task: 1, attempt: 0)

        var pipelineTimes: [Double] = []
        var wallMillis: [Double] = []
        var throughputs: [Double] = []
        var mainStalls: [Double] = []

        for run in 1...3 {
            let root = FileManager.default.temporaryDirectory
                .appendingPathComponent("beanpod-bench-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: root) }
            let store = TransferStore(root: root)

            let pipeline = TransferReceivePipeline(
                fileID: 1,
                expectedBytes: Int(sliceCount) * Slice.dataSize,
                generation: generation,
                decryptorFactory: FileKeyFactory(sessionKey: sessionKey),
                context: TransferReceiveContext(deviceID: "bench", durationMs: 0, createdAt: .now),
                checkpointWriter: { update in
                    try store.writeCheckpointSynchronously(update)
                }
            )
            pipeline.start()

            let (stream, continuation) = AsyncStream.makeStream(of: TransferReceiveCompletion.self)
            pipeline.onReady = { completion in
                continuation.yield(completion)
                continuation.finish()
            }

            var headPayload = le32(1) + le32(sliceCount * 166)
            headPayload += fileNonce
            let plainKey: [UInt8] = Array("soundcored3200".utf8) + fileKey
            headPayload += aesCTR(key: sessionKey, iv: sessionNonce, data: plainKey) ?? []
            headPayload += sessionNonce
            headPayload += [0]
            pipeline.ingest(benchReply(0x1A, 0x07, headPayload))

            let heartbeat = MainHeartbeat()
            heartbeat.start()
            let wallStart = Date()
            let chunk = 2048
            var sequence: UInt32 = 0
            var chunksSinceBarrier = 0
            while sequence < sliceCount {
                let end = min(sliceCount, sequence + UInt32(chunk))
                var packets: [Packet] = []
                packets.reserveCapacity(Int(end - sequence))
                while sequence < end {
                    let payload = le32(sequence) + [0] + variants[Int(sequence % 256)] + [0]
                    packets.append(benchReply(0x1A, 0x08, payload))
                    sequence += 1
                }
                pipeline.ingest(packets)
                chunksSinceBarrier += 1
                // 每 32 块做一次队列屏障，限制回放自身的内存峰值，同时给管线背压。
                if chunksSinceBarrier >= 32, sequence < sliceCount {
                    chunksSinceBarrier = 0
                    _ = await pipeline.currentMetrics()
                }
            }
            pipeline.ingest(benchReply(0x1A, 0x0A, [0] + le32(0) + le32(1)))

            var completion: TransferReceiveCompletion?
            for await value in stream {
                completion = value
                break
            }
            let wall = Date().timeIntervalSince(wallStart) * 1000
            let stall = heartbeat.stop()
            let completionValue = try #require(completion)
            let pipelineMillis = completionValue.metrics.receiveMillis
            let throughput = pipelineMillis > 0
                ? Double(completionValue.metrics.uniqueAudioBytes) / (pipelineMillis / 1000) / 1_048_576
                : 0
            print(String(format: "BENCH run=%d bytes=%d pipeline_ms=%.1f throughput_MiBps=%.3f wall_ms=%.1f main_max_gap_ms=%.1f decrypt_ms=%.1f checkpoint_ms=%.1f first_packet_ms=%.1f dup=%d conflict=%d missing=%d",
                         run, completionValue.metrics.uniqueAudioBytes, pipelineMillis, throughput, wall, stall,
                         completionValue.metrics.decryptMillis, completionValue.metrics.checkpointWriteMillis,
                         completionValue.metrics.firstPacketWaitMillis ?? -1,
                         completionValue.metrics.duplicateSlices,
                         completionValue.metrics.conflictSlices,
                         completionValue.metrics.missingSlices))
            pipelineTimes.append(pipelineMillis)
            wallMillis.append(wall)
            throughputs.append(throughput)
            mainStalls.append(stall)
        }

        func summary(_ values: [Double]) -> (Double, Double, Double) {
            let sorted = values.sorted()
            return (sorted.first ?? 0, sorted[sorted.count / 2], sorted.last ?? 0)
        }
        let tp = summary(throughputs)
        let pm = summary(pipelineTimes)
        let wm = summary(wallMillis)
        let ms = summary(mainStalls)
        print(String(format: "BENCH summary throughput_MiBps min=%.3f median=%.3f max=%.3f | pipeline_ms min=%.1f median=%.1f max=%.1f | wall_ms min=%.1f median=%.1f max=%.1f | main_max_gap_ms min=%.1f median=%.1f max=%.1f",
                     tp.0, tp.1, tp.2, pm.0, pm.1, pm.2, wm.0, wm.1, wm.2, ms.0, ms.1, ms.2))
        #expect(throughputs.allSatisfy { $0 > 0 })
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["BEANPOD_RUN_LARGE_TRANSFER_BENCH"] == "1"))
    func bufferAndCopyOnWriteCost() {
        let bytes = 812_647 * Slice.dataSize
        let slice = [UInt8](repeating: 0x5A, count: Slice.dataSize)
        let clock = ContinuousClock()

        func measure(_ body: () -> Void) -> Double {
            let start = clock.now
            body()
            return BeanStoreBenchmarkClock.millis(start.duration(to: clock.now))
        }

        var grow: [Double] = []
        var reserved: [Double] = []
        var finalCopy: [Double] = []
        var cowCopy: [Double] = []

        for _ in 0..<3 {
            grow.append(measure {
                var buffer: [UInt8] = []
                for _ in 0..<(bytes / Slice.dataSize) { buffer.append(contentsOf: slice) }
            })
            reserved.append(measure {
                var buffer: [UInt8] = []
                buffer.reserveCapacity(bytes)
                for _ in 0..<(bytes / Slice.dataSize) { buffer.append(contentsOf: slice) }
            })
            finalCopy.append(measure {
                let buffer = [UInt8](repeating: 0x5A, count: bytes)
                _ = Data(buffer)
            })
            cowCopy.append(measure {
                let buffer = Data(count: bytes)
                var copy = buffer          // 只是引用计数，不复制
                copy.append(0)             // 触发写时复制
                _ = copy.count
            })
        }

        func summary(_ values: [Double]) -> (Double, Double, Double) {
            let sorted = values.sorted()
            return (sorted.first ?? 0, sorted[sorted.count / 2], sorted.last ?? 0)
        }
        let g = summary(grow), r = summary(reserved), f = summary(finalCopy), c = summary(cowCopy)
        print(String(format: "BUFFER bytes=%d grow_ms min=%.2f median=%.2f max=%.2f | reserve_ms min=%.2f median=%.2f max=%.2f | final_Data_copy_ms min=%.2f median=%.2f max=%.2f | COW_copy_ms min=%.2f median=%.2f max=%.2f",
                     bytes, g.0, g.1, g.2, r.0, r.1, r.2, f.0, f.1, f.2, c.0, c.1, c.2))
        #expect(grow.allSatisfy { $0 > 0 })
    }
}

private enum BeanStoreBenchmarkClock {
    static func millis(_ duration: Duration) -> Double {
        Double(duration.components.seconds) * 1000
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }
}
