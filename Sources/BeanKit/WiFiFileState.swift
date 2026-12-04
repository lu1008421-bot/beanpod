import Foundation

/// Wi‑Fi 单文件接收状态。和 BLE 管线共用检查点规则：连续范围、重叠校验、重点标记
/// 都从磁盘恢复，写完再随下一个检查点提交。放在 BeanKit 里是为了让跨通道恢复
/// （BLE → Wi‑Fi、Wi‑Fi 断线重连）能被行为测试直接覆盖。
public final class WiFiFileState {
    public private(set) var transfer: FileTransfer
    public private(set) var persistedBytes: Int
    public private(set) var marks: Set<UInt32>
    public var decryptMillis = 0.0
    public var checkpointMillis = 0.0
    public var lastPersistAt = Date.distantPast
    public var firstSliceAt: Date?
    public let startedAt = Date.now

    public init(fileID: UInt32, expectedBytes: Int?, stored: StoredTransfer?) {
        let generation = TransferGeneration(connection: 0, task: fileID)
        transfer = FileTransfer(fileID: fileID, expectedBytes: stored?.checkpoint.expectedBytes ?? expectedBytes,
                                generation: generation,
                                resumingFrom: stored.map { [UInt8]($0.data) })
        persistedBytes = stored?.data.count ?? 0
        // 旧版检查点没有 marks，只能得到空集；这条兼容边界由 committedMarks 统一处理。
        marks = stored?.checkpoint.committedMarks ?? []
        persistedMarksSnapshot = marks
    }

    public func recordMark(_ sequence: UInt32) {
        marks.insert(sequence)
    }

    public func acceptHead(_ head: FileHead, statusCode: UInt8,
                           keyAvailable: Bool) -> HeadAcceptance {
        transfer.acceptHead(head, statusCode: statusCode, keyAvailable: keyAvailable,
                            generation: transfer.generation)
    }

    public func acceptSlice(sequence: UInt32, decrypted: [UInt8]) -> SliceAcceptance {
        transfer.acceptSlice(sequence: sequence, decrypted: decrypted,
                             generation: transfer.generation)
    }

    public func acceptEnd(fileID: UInt32, durationMs: UInt32?) -> EndAcceptance {
        transfer.acceptEnd(fileID: fileID, durationMs: durationMs,
                           generation: transfer.generation)
    }

    public var readiness: TransferReadiness { transfer.readiness }

    public func persist(store: TransferStore, deviceID: String, durationMs: UInt32?,
                        createdAt: Date) async -> Bool {
        let contiguous = transfer.coverage.contiguousData
        let contiguousSlices = transfer.coverage.contiguousCount
        let committedMarks = marks.filter { $0 < contiguousSlices }
        // 没有新字节但收到已提交范围内的标记时也要落一次，避免恢复后丢标记。
        guard contiguous.count > persistedBytes || committedMarks != persistedMarksSnapshot else { return true }
        let update = CheckpointUpdate(
            deviceID: deviceID, fileID: transfer.fileID,
            expectedBytes: transfer.expectedBytes, expectedSlices: transfer.expectedSlices,
            durationMs: durationMs, createdAt: createdAt,
            startOffset: persistedBytes,
            contiguousSlices: contiguousSlices,
            newBytes: contiguous.count > persistedBytes ? Data(contiguous[persistedBytes...]) : Data(),
            marks: committedMarks.sorted()
        )
        do {
            let checkpoint = try await store.writeCheckpoint(update)
            persistedBytes = contiguous.count
            persistedMarksSnapshot = committedMarks
            checkpointMillis += checkpoint.writeMillis
            lastPersistAt = .now
            return true
        } catch {
            lastPersistAt = .now
            return false
        }
    }

    private var persistedMarksSnapshot: Set<UInt32> = []

    public func diagnostics(id: UInt32, deviceIDHash: String, build: String, sessionID: String,
                            decodeMillis: Double, totalMillis: Double, recovery: String,
                            outcome: String) -> TransferDiagnostics {
        let missing = transfer.expectedSlices.map { $0 > transfer.coverage.contiguousCount ? Int($0 - transfer.coverage.contiguousCount) : 0 } ?? 0
        let receiveMillis = max(0, Date.now.timeIntervalSince(startedAt) * 1000)
        let rate = receiveMillis > 0 ? Double(transfer.progressBytes) / (receiveMillis / 1000) : 0
        return TransferDiagnostics(
            build: build, sessionID: sessionID,
            deviceIDHash: deviceIDHash, fileID: id,
            expectedBytes: transfer.expectedBytes,
            uniqueAudioBytes: transfer.progressBytes,
            duplicateSlices: transfer.coverage.duplicateCount,
            missingSlices: missing,
            conflictSlices: transfer.coverage.conflictCount,
            rejectedSlices: transfer.coverage.rejectedCount,
            firstPacketWaitMillis: firstSliceAt.map { max(0, $0.timeIntervalSince(startedAt) * 1000) },
            notificationBytesPerSecondPeak: 0,
            notificationBytesPerSecondAverage: 0,
            uniqueAudioBytesPerSecond: rate,
            queueLatencyAverageMillis: 0,
            queueLatencyMaximumMillis: 0,
            decryptMillis: decryptMillis,
            checkpointWriteMillis: checkpointMillis,
            containerDecodeMillis: decodeMillis,
            totalDownloadMillis: totalMillis,
            recoveryReason: recovery,
            outcome: outcome,
            channel: "Wi‑Fi"
        )
    }
}
