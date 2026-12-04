import Foundation

// MARK: - 对外快照

public struct TransferProgress: Equatable, Sendable {
    public let fileID: UInt32
    public let receivedBytes: Int
    public let expectedBytes: Int?
    public let contiguousSlices: UInt32
    public let packetCount: Int
    public let duplicateSlices: Int
    public let conflictSlices: Int
    public let rejectedSlices: Int

    public init(fileID: UInt32, receivedBytes: Int, expectedBytes: Int?,
                contiguousSlices: UInt32, packetCount: Int,
                duplicateSlices: Int, conflictSlices: Int, rejectedSlices: Int) {
        self.fileID = fileID
        self.receivedBytes = receivedBytes
        self.expectedBytes = expectedBytes
        self.contiguousSlices = contiguousSlices
        self.packetCount = packetCount
        self.duplicateSlices = duplicateSlices
        self.conflictSlices = conflictSlices
        self.rejectedSlices = rejectedSlices
    }
}

public struct TransferReceiveMetrics: Equatable, Sendable {
    public var expectedBytes: Int?
    public var uniqueAudioBytes = 0
    public var duplicateSlices = 0
    public var conflictSlices = 0
    public var rejectedSlices = 0
    public var missingSlices = 0
    public var packetCount = 0
    public var firstPacketWaitMillis: Double?
    public var receiveMillis: Double = 0
    public var decryptMillis: Double = 0
    public var checkpointWriteMillis: Double = 0
    public var checkpointCount = 0
    public var resumeCount = 0

    public init() {}
}

public struct TransferReceiveCompletion: Sendable {
    /// 从第 0 片起连续的完整音频，只在这里做一次大块复制。
    public let data: Data
    public let marks: Set<UInt32>
    public let metrics: TransferReceiveMetrics
    public let persistedBytes: Int

    public init(data: Data, marks: Set<UInt32>, metrics: TransferReceiveMetrics, persistedBytes: Int) {
        self.data = data
        self.marks = marks
        self.metrics = metrics
        self.persistedBytes = persistedBytes
    }
}

public struct TransferReceiveContext: Sendable {
    public var deviceID: String
    public var durationMs: UInt32?
    public var createdAt: Date

    public init(deviceID: String, durationMs: UInt32?, createdAt: Date) {
        self.deviceID = deviceID
        self.durationMs = durationMs
        self.createdAt = createdAt
    }
}

// MARK: - 串行接收管线

/// 文件事件（头/切片/结束）、解密、覆盖合并、检查点写盘和完成屏障都在同一条串行队列上；
/// 主线程只收到节流后的进度和最终结果，不参与逐片合并。
public final class TransferReceivePipeline: @unchecked Sendable {
    public typealias CheckpointWriter = @Sendable (CheckpointUpdate) throws -> TransferCheckpoint

    public let fileID: UInt32
    public let startedAt: Date
    private let requestedAt: Date
    private let queue: DispatchQueue
    private let context: TransferReceiveContext
    private let decryptorFactory: FileKeyFactory?
    private let checkpointWriter: CheckpointWriter?

    private var transfer: FileTransfer
    private var decryptor: FileDecryptor?
    private var persistedBytes: Int
    private var marks: Set<UInt32> = []
    private var persistedMarks: Set<UInt32> = []
    private var metrics = TransferReceiveMetrics()
    private var firstSliceAt: Date?
    private var lastCheckpointAt = Date.distantPast
    private var progressThrottle = ProgressThrottle(maxPerSecond: 4)
    private var timer: DispatchSourceTimer?
    private var stopped = false
    private var readyEmitted = false

    // 以下回调在 start() 前由主线程赋值，之后只读。
    public var onHead: @Sendable (Int?) -> Void = { _ in }
    public var onProgress: @Sendable (TransferProgress) -> Void = { _ in }
    public var onLog: @Sendable (String) -> Void = { _ in }
    public var onCheckpoint: @Sendable (UInt32, Double) -> Void = { _, _ in }
    public var onResume: @Sendable (UInt32, UInt32) -> Void = { _, _ in }
    public var onReady: @Sendable (TransferReceiveCompletion) -> Void = { _ in }
    public var onPause: @Sendable (TransferPauseReason, TransferProgress, Int, TransferReceiveMetrics) -> Void = { _, _, _, _ in }
    public var onFailure: @Sendable (TransferFailure, TransferProgress, TransferReceiveMetrics) -> Void = { _, _, _ in }

    public init(
        fileID: UInt32,
        expectedBytes: Int?,
        generation: TransferGeneration,
        resumingFrom persisted: [UInt8]? = nil,
        decryptorFactory: FileKeyFactory?,
        context: TransferReceiveContext,
        checkpointWriter: CheckpointWriter?,
        requestedAt: Date = .now,
        resumingMarks: Set<UInt32> = []
    ) {
        self.fileID = fileID
        self.requestedAt = requestedAt
        self.startedAt = requestedAt
        self.context = context
        self.decryptorFactory = decryptorFactory
        self.checkpointWriter = checkpointWriter
        self.persistedBytes = persisted?.count ?? 0
        self.transfer = FileTransfer(fileID: fileID, expectedBytes: expectedBytes,
                                     generation: generation, resumingFrom: persisted)
        // 检查点里的标记只覆盖已落盘的连续片；超出的序号不能当作已恢复。
        let persistedSlices = UInt32(self.persistedBytes / Slice.dataSize)
        self.marks = resumingMarks.filter { $0 < persistedSlices }
        self.persistedMarks = self.marks
        self.queue = DispatchQueue(label: "com.beanpod.transfer.receive.\(fileID)", qos: .userInitiated)
        self.metrics.expectedBytes = expectedBytes
    }

    public static func handles(_ packet: Packet) -> Bool {
        packet.matches(0x1A, 0x07)
            || packet.matches(0x1A, 0x08)
            || packet.matches(0x1A, 0x12)
            || packet.matches(0x1A, 0x0A)
    }

    public func start() {
        queue.async { [weak self] in
            guard let self else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + 1, repeating: 1)
            timer.setEventHandler { [weak self] in self?.observeTick() }
            self.timer = timer
            timer.resume()
        }
    }

    public func ingest(_ packet: Packet) {
        queue.async { [weak self] in self?.handle(packet) }
    }

    /// 批量入口：大文件回放时按块投递，避免为每个包单独入队。
    public func ingest(_ packets: [Packet]) {
        queue.async { [weak self] in
            guard let self else { return }
            for packet in packets { self.handle(packet) }
        }
    }

    /// 当前指标快照（诊断/测试用，不影响完成判断）。
    public func currentMetrics() async -> TransferReceiveMetrics {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.metrics) }
        }
    }

    /// 主线程退出/放弃前用：同步把最后一段连续字节写进检查点。
    public func flushSynchronously() {
        queue.sync {
            guard !stopped else { return }
            persistIfNeeded(force: true)
        }
    }

    /// 换文件前的接收屏障：等这条管线已经排队的包全部处理完。
    public func drain() async {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume() }
        }
    }

    /// 停止；flush 为 true 时先在接收队列上写完最后一个检查点，再回调主线程。
    public func stop(flush: Bool = true, completion: (@Sendable () -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self else {
                DispatchQueue.main.async { completion?() }
                return
            }
            if flush, !self.stopped { self.persistIfNeeded(force: true) }
            self.stopped = true
            self.stopTimer()
            DispatchQueue.main.async { completion?() }
        }
    }

    /// 当前连续范围（用于诊断/日志；不用于完成判断）。
    public func snapshot() async -> TransferProgress {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: self.progressSnapshot()) }
        }
    }

    // MARK: 队列内

    private func handle(_ packet: Packet) {
        guard !stopped, !readyEmitted else { return }
        switch (packet.type, packet.id) {
        case (0x1A, 0x07):
            handleHead(packet)
        case (0x1A, 0x08), (0x1A, 0x12):
            handleSlices(packet)
        case (0x1A, 0x0A):
            handleEnd(packet)
        default:
            break
        }
    }

    private func handleHead(_ packet: Packet) {
        guard let head = FileHead(packet: packet) else { return }
        let code = packet.raw.count > 95 ? packet.raw[95] : 0
        let decryptor = decryptorFactory?.decryptor(for: head)
        let generation = transfer.generation
        switch transfer.acceptHead(head, statusCode: code, keyAvailable: decryptor != nil,
                                   generation: generation) {
        case .accepted:
            self.decryptor = decryptor
            metrics.expectedBytes = transfer.expectedBytes
            let expected = transfer.expectedBytes
            deliver { self.onHead(expected) }
            deliver {
                self.onLog("收到文件头：文件 \(head.fileID)，预期 \(expected.map(String.init) ?? "未知") 字节")
            }
        case .mismatchedFile(let expected, let got):
            metrics.expectedBytes = transfer.expectedBytes
            fail(.fileHeadMismatch(expected: expected, got: got))
        case .rejected(let code):
            fail(.fileHeadRejected(code: code))
        case .keyNotReady:
            fail(.keyNotReady)
        case .staleGeneration:
            break
        }
    }

    private func handleSlices(_ packet: Packet) {
        guard !stopped, !readyEmitted, transfer.headAccepted, transfer.state == .receiving else { return }
        metrics.packetCount += 1
        let beforeSlices = transfer.coverage.contiguousCount
        let beforeConflicts = transfer.coverage.conflictCount
        var accepted = 0

        for slice in Slice.parse(packet) {
            let started = DispatchTime.now().uptimeNanoseconds
            let decrypted = decryptor?.decrypt(slice.data, sequence: slice.sequence) ?? slice.data
            let elapsed = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
            metrics.decryptMillis += elapsed
            switch transfer.acceptSlice(sequence: slice.sequence, decrypted: decrypted,
                                        generation: transfer.generation) {
            case .accepted:
                accepted += 1
                if slice.marked { marks.insert(slice.sequence) }
            case .duplicate:
                metrics.duplicateSlices += 1
            case .conflict:
                metrics.conflictSlices += 1
            case .outOfRange:
                metrics.rejectedSlices += 1
            case .notReady, .staleGeneration:
                return
            }
        }

        if accepted > 0 {
            metrics.uniqueAudioBytes += accepted * Slice.dataSize
            if firstSliceAt == nil { firstSliceAt = .now }
        }
        metrics.duplicateSlices = transfer.coverage.duplicateCount
        metrics.conflictSlices = transfer.coverage.conflictCount
        metrics.rejectedSlices = transfer.coverage.rejectedCount
        metrics.missingSlices = missingSlices

        // 续传时和已落盘内容重叠的片内容不一致：不混拼，立即暂停。
        if transfer.resumedFromCheckpoint, transfer.coverage.conflictCount > beforeConflicts {
            pause(.contentMismatch)
            return
        }
        // 有连续新进展才需要写检查点；缺口后的片不写。
        if transfer.coverage.contiguousCount > beforeSlices {
            persistIfNeeded(force: false)
        }
        publishProgress(force: false)
        if case .ready = transfer.readiness { complete() }
    }

    private func handleEnd(_ packet: Packet) {
        guard !stopped, !readyEmitted else { return }
        let doneID = packet.raw.count >= 18 ? packet.raw.u32le(14) : 0
        let durationMs = packet.raw.count >= 14 ? packet.raw.u32le(10) : 0
        switch transfer.acceptEnd(fileID: doneID, durationMs: durationMs, generation: transfer.generation) {
        case .matched:
            publishProgress(force: true)
            switch transfer.readiness {
            case .ready:
                complete()
            case .unknownLength:
                fail(.unknownLength)
            case .waitingForMoreData(let missing):
                let decision = transfer.observe(idleFor: 3, backlog: 0)
                switch decision {
                case .resumeFromGap(let offset):
                    metrics.resumeCount += 1
                    let contiguous = transfer.coverage.contiguousCount
                    deliver {
                        self.onLog("结束通知到了但还缺 \(missing) 片，从缺口续传（偏移 \(offset)）")
                    }
                    publishProgress(force: true)
                    deliver { self.onResume(offset, contiguous) }
                case .finish:
                    complete()
                case .pause(let reason):
                    pause(reason)
                case .keepObserving, .drainQueue:
                    break
                }
            case .endNotReceived, .notReceiving:
                break
            }
        case .mismatched(let expected, let got):
            deliver { self.onLog("忽略不属于当前文件的结束帧：当前 \(expected)，收到 \(got)") }
        case .unknownFileID:
            deliver { self.onLog("忽略文件编号为 0 的结束帧（不是真的传完）") }
        case .withoutFileHead:
            deliver { self.onLog("文件头还没到，忽略结束帧") }
        case .staleGeneration:
            break
        }
    }

    private func observeTick() {
        guard !stopped, !readyEmitted else { return }
        persistIfNeeded(force: false)
        // 停顿按「最后一次有效进展」算：无效片（重复/冲突/超范围/旧流）不算进展。
        let idle = Date.now.timeIntervalSince(transfer.lastProgress)
        switch transfer.observe(idleFor: idle, backlog: 0) {
        case .keepObserving, .drainQueue:
            break
        case .resumeFromGap(let offset):
            metrics.resumeCount += 1
            let contiguous = transfer.coverage.contiguousCount
            deliver {
                self.onLog("停顿观察：\(Int(idle)) 秒没有新数据，按缺口续传（偏移 \(offset)，连续 \(contiguous) 片）")
            }
            publishProgress(force: true)
            deliver { self.onResume(offset, contiguous) }
        case .finish:
            complete()
        case .pause(let reason):
            pause(reason)
        }
    }

    private func complete() {
        guard !readyEmitted, case .ready = transfer.readiness else { return }
        readyEmitted = true
        stopTimer()
        let now = Date.now
        metrics.missingSlices = missingSlices
        finalizeReceiveTiming(now: now)
        // 最后一段落盘发生在接收计时结束之后；写盘耗时单独累计。
        persistIfNeeded(force: true)
        let data = Data(transfer.coverage.contiguousData)
        let slices = transfer.coverage.contiguousCount
        let expected = transfer.expectedBytes ?? 0
        let completion = TransferReceiveCompletion(data: data, marks: marks,
                                                   metrics: metrics, persistedBytes: persistedBytes)
        transfer.markVerifying()
        transfer.markSaving()
        publishProgress(force: true)
        deliver { self.onLog("收齐：连续 \(slices) 片，\(data.count) / \(expected) 字节，结束通知已核对") }
        deliver { self.onReady(completion) }
    }

    private func pause(_ reason: TransferPauseReason) {
        guard !stopped, !readyEmitted else { return }
        readyEmitted = true
        stopTimer()
        finalizeReceiveTiming(now: .now)
        persistIfNeeded(force: true)
        let snapshot = progressSnapshot()
        let recovered = persistedBytes
        let collected = metrics
        deliver { self.onPause(reason, snapshot, recovered, collected) }
    }

    private func fail(_ failure: TransferFailure) {
        guard !stopped, !readyEmitted else { return }
        readyEmitted = true
        stopTimer()
        finalizeReceiveTiming(now: .now)
        persistIfNeeded(force: true)
        let snapshot = progressSnapshot()
        let collected = metrics
        deliver { self.onFailure(failure, snapshot, collected) }
    }

    private func finalizeReceiveTiming(now: Date) {
        metrics.receiveMillis = max(0, now.timeIntervalSince(requestedAt) * 1000)
        if let firstSliceAt {
            metrics.firstPacketWaitMillis = max(0, firstSliceAt.timeIntervalSince(requestedAt) * 1000)
        }
    }

    private func persistIfNeeded(force: Bool) {
        guard let checkpointWriter else { return }
        let now = Date.now
        if !force, now.timeIntervalSince(lastCheckpointAt) < 1 { return }
        let contiguous = transfer.coverage.contiguousData
        let contiguousSlices = transfer.coverage.contiguousCount
        // 标记和连续范围必须一起提交。已经提交过的片再收到标记时没有新字节，
        // 也要单独写一次 sidecar，否则恢复后这条标记会丢。
        let committedMarks = marks.filter { $0 < contiguousSlices }
        let hasNewBytes = contiguous.count > persistedBytes
        guard (!contiguous.isEmpty && hasNewBytes) || committedMarks != persistedMarks else { return }
        let newBytes = hasNewBytes ? Data(contiguous[persistedBytes...]) : Data()
        let update = CheckpointUpdate(
            deviceID: context.deviceID,
            fileID: fileID,
            expectedBytes: transfer.expectedBytes,
            expectedSlices: transfer.expectedSlices,
            durationMs: context.durationMs,
            createdAt: context.createdAt,
            startOffset: persistedBytes,
            contiguousSlices: contiguousSlices,
            newBytes: newBytes,
            marks: committedMarks.sorted()
        )
        do {
            let checkpoint = try checkpointWriter(update)
            persistedBytes = contiguous.count
            persistedMarks = committedMarks
            metrics.checkpointWriteMillis += checkpoint.writeMillis
            metrics.checkpointCount += 1
            lastCheckpointAt = now
            let slices = checkpoint.contiguousSlices
            let writeMillis = checkpoint.writeMillis
            deliver { self.onCheckpoint(slices, writeMillis) }
        } catch {
            // 每秒最多一次，避免失败时刷屏；下一次从同一偏移重试。
            lastCheckpointAt = now
            deliver { self.onLog("检查点写入失败，保留断点稍后重试：\(error.localizedDescription)") }
        }
    }

    private func publishProgress(force: Bool) {
        // force 只表示“现在有值得更新的节点”，但仍然受每秒 4 次上限约束；
        // 完成时界面马上会清空进度，不靠强制刷新。
        let now = Date.now
        guard progressThrottle.shouldPublish(now: now) else { return }
        let progress = progressSnapshot()
        deliver { self.onProgress(progress) }
    }

    private func progressSnapshot() -> TransferProgress {
        TransferProgress(
            fileID: fileID,
            receivedBytes: transfer.progressBytes,
            expectedBytes: transfer.expectedBytes,
            contiguousSlices: transfer.coverage.contiguousCount,
            packetCount: transfer.packetCount,
            duplicateSlices: transfer.coverage.duplicateCount,
            conflictSlices: transfer.coverage.conflictCount,
            rejectedSlices: transfer.coverage.rejectedCount
        )
    }

    private var missingSlices: Int {
        guard let expected = transfer.expectedSlices else { return 0 }
        return expected > transfer.coverage.contiguousCount
            ? Int(expected - transfer.coverage.contiguousCount) : 0
    }

    private func stopTimer() {
        timer?.setEventHandler {}
        timer?.cancel()
        timer = nil
    }

    private func deliver(_ block: @escaping @Sendable () -> Void) {
        DispatchQueue.main.async(execute: block)
    }
}

/// 让 BLE 回调把完整帧直接送进串行接收管线；没有活动管线时交回主线程。
public final class TransferReceiveSlot: @unchecked Sendable {
    private let lock = NSLock()
    private var pipeline: TransferReceivePipeline?

    public init() {}

    public func activate(_ pipeline: TransferReceivePipeline) {
        lock.lock()
        self.pipeline = pipeline
        lock.unlock()
    }

    public func deactivate(_ pipeline: TransferReceivePipeline) {
        lock.lock()
        if self.pipeline === pipeline { self.pipeline = nil }
        lock.unlock()
    }

    /// true 表示这帧已由接收管线接管，调用方不要再送主线程。
    public func ingest(_ packet: Packet) -> Bool {
        lock.lock()
        let pipeline = self.pipeline
        lock.unlock()
        guard let pipeline, TransferReceivePipeline.handles(packet) else { return false }
        pipeline.ingest(packet)
        return true
    }
}
