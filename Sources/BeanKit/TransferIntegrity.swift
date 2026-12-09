import Foundation

// MARK: - 阶段与结果

public enum TransferPauseReason: Equatable, Sendable {
    /// 连接断开：保留已收内容，等重新握手后再核对。
    case awaitingReconnect
    /// 连续停顿且没有新进展。
    case stalled(noProgressAttempts: Int)
    /// 设备说传完了，但从第 0 片起仍有缺口。
    case missingSlices(count: Int)
    /// 磁盘断点损坏且没有可回退的检查点；需要用户决定重下或放弃。
    case checkpointUnreadable
    /// 续传重叠片内容与已存片段不一致；不能混拼。
    case contentMismatch
    /// 用户主动暂停；保留片段，不自动重启。
    case userPaused
}

public enum TransferFailure: Equatable, Sendable {
    /// 文件头里的 fileID 不是当前任务。
    case fileHeadMismatch(expected: UInt32, got: UInt32)
    /// 文件头结果码不是 0（协议：1 文件不存在、2 文件读不了、3 已经传完）。
    case fileHeadRejected(code: UInt8)
    /// 密钥协商没完成，或文件密钥没解开：不允许开始收音频。
    case keyNotReady
    /// 结束通知里的 fileID 不是当前任务。
    case endMismatch(expected: UInt32, got: UInt32)
    /// 文件头还没到就来了结束通知。
    case endWithoutFileHead
    /// 从第 0 片起仍有缺口，不能当作收齐。
    case coverageIncomplete(missingSlices: Int)
    /// 既没有清单长度、也没有可用的结束时长，无法确认是否收齐。
    case unknownLength
    case decodeFailed(String)
    case saveFailed(String)
    /// 设备侧或链路侧的中断，具体原因由调用方给出。
    case other(String)
}

public enum TransferState: Equatable, Sendable {
    case queued
    case awaitingFileHead
    case receiving
    case paused(TransferPauseReason)
    case verifying
    case saving
    case completed
    case failed(TransferFailure)
    case cancelled

    public var isTerminal: Bool {
        switch self {
        case .completed, .failed, .cancelled: true
        default: false
        }
    }

    public var isSaving: Bool { self == .saving }
}

// MARK: - 代次

/// 每次连接、任务和续传尝试各有一个编号。异步解析结果必须带着代次回来核对，
/// 旧任务/旧连接的回调不能写进新任务。
public struct TransferGeneration: Equatable, Sendable {
    public var connection: UInt32
    public var task: UInt32
    public var attempt: UInt32

    public init(connection: UInt32, task: UInt32, attempt: UInt32 = 0) {
        self.connection = connection
        self.task = task
        self.attempt = attempt
    }

    public func nextAttempt() -> TransferGeneration {
        TransferGeneration(connection: connection, task: task, attempt: attempt &+ 1)
    }

    public func nextTask() -> TransferGeneration {
        TransferGeneration(connection: connection, task: task &+ 1, attempt: 0)
    }
}

// MARK: - 切片覆盖

public enum SliceAcceptance: Equatable, Sendable {
    case accepted(sequence: UInt32)
    case duplicate(sequence: UInt32)
    case conflict(sequence: UInt32)
    case outOfRange(sequence: UInt32)
    case notReady
    case staleGeneration
}

/// 按 sequence 跟踪覆盖情况。只有从第 0 片起连续的部分才算进度；
/// 后面的片可以先存着，但绝不能越过缺口把进度算大，也绝不能为缺口分配补零内存。
public struct SliceCoverage: Equatable, Sendable {
    /// 协议上限：8 小时、每片 20 ms。未知总长时用它挡住被解析坏的超大序号。
    public static let protocolMaximumSlices: UInt32 = 8 * 60 * 60 * 50

    /// 从第 0 片起连续的音频字节。
    private var contiguousBytes: [UInt8] = []
    /// 缺口之后先到的片。每片约 160 字节，不会因为序号大而扩容。
    private var ahead: [UInt32: [UInt8]] = [:]

    public private(set) var contiguousCount: UInt32 = 0
    public private(set) var duplicateCount = 0
    public private(set) var conflictCount = 0
    public private(set) var rejectedCount = 0
    public private(set) var highestSequence: UInt32?

    public init() {}

    /// 已知总长时预留连续缓冲区，避免 124 MB 量级逐片扩容反复搬移。
    /// 上限 512 MB：未知长度或异常大头不会在这里一次占满内存。
    public mutating func reserve(expectedBytes: Int) {
        guard expectedBytes > 0, expectedBytes <= 512 * 1024 * 1024 else { return }
        if contiguousBytes.capacity < expectedBytes {
            contiguousBytes.reserveCapacity(expectedBytes)
        }
    }

    /// 连续覆盖的音频字节数，也就是可信进度。
    public var bytes: Int { contiguousBytes.count }
    public var contiguousData: [UInt8] { contiguousBytes }
    public var aheadCount: Int { ahead.count }

    /// 覆盖区间：先把 `[0, contiguousCount)` 作为一段，再把缺口后的片合并成若干段。
    public func coveredRanges() -> [Range<UInt32>] {
        var ranges: [Range<UInt32>] = []
        if contiguousCount > 0 { ranges.append(0..<contiguousCount) }
        var start: UInt32?
        var previous: UInt32?
        for key in ahead.keys.sorted() {
            if let p = previous, key == p &+ 1 {
                previous = key
                continue
            }
            if let s = start, let p = previous { ranges.append(s..<(p &+ 1)) }
            start = key
            previous = key
        }
        if let s = start, let p = previous { ranges.append(s..<(p &+ 1)) }
        return ranges
    }

    /// 序号对应的音频字节位置（每片 160 字节）。
    public static func audioOffset(_ sequence: UInt32) -> Int { Int(sequence) * Slice.dataSize }

    /// 续传请求用的偏移：协议里一个单元 166 字节，音频只有 160 字节。
    public var resumeUnits: UInt32 { contiguousCount &* 166 }

    public mutating func offer(sequence: UInt32, bytes newBytes: [UInt8], expectedSlices: UInt32?) -> SliceAcceptance {
        if let expectedSlices {
            guard sequence < expectedSlices else {
                rejectedCount += 1
                return .outOfRange(sequence: sequence)
            }
        } else {
            guard sequence < Self.protocolMaximumSlices else {
                rejectedCount += 1
                return .outOfRange(sequence: sequence)
            }
        }

        if let existing = existingBytes(sequence) {
            if existing == newBytes {
                duplicateCount += 1
                return .duplicate(sequence: sequence)
            }
            // 重复但内容不同：保留先到的，记一次冲突，不静默覆盖。
            conflictCount += 1
            return .conflict(sequence: sequence)
        }

        if sequence == contiguousCount {
            contiguousBytes.append(contentsOf: newBytes)
            contiguousCount &+= 1
            while let next = ahead.removeValue(forKey: contiguousCount) {
                contiguousBytes.append(contentsOf: next)
                contiguousCount &+= 1
            }
        } else {
            ahead[sequence] = newBytes
        }
        if let highest = highestSequence {
            highestSequence = max(highest, sequence)
        } else {
            highestSequence = sequence
        }
        return .accepted(sequence: sequence)
    }

    /// 从持久化片段恢复连续前缀。长度必须是整片；返回 false 表示 sidecar 与片段对不上。
    public mutating func seedContiguous(_ bytes: [UInt8]) -> Bool {
        guard bytes.count % Slice.dataSize == 0 else { return false }
        contiguousBytes = bytes
        contiguousCount = UInt32(bytes.count / Slice.dataSize)
        ahead.removeAll()
        return true
    }

    private func existingBytes(_ sequence: UInt32) -> [UInt8]? {
        if sequence < contiguousCount {
            let start = Self.audioOffset(sequence)
            let end = start + Slice.dataSize
            guard end <= contiguousBytes.count else { return nil }
            return Array(contiguousBytes[start..<end])
        }
        return ahead[sequence]
    }
}

// MARK: - 单条文件的传输

public enum HeadAcceptance: Equatable, Sendable {
    case accepted(expectedBytes: Int?)
    case mismatchedFile(expected: UInt32, got: UInt32)
    case rejected(code: UInt8)
    case keyNotReady
    case staleGeneration
}

public enum EndAcceptance: Equatable, Sendable {
    case matched
    case mismatched(expected: UInt32, got: UInt32)
    /// 文件编号为 0：协议里明确不是真的传完。
    case unknownFileID
    case withoutFileHead
    case staleGeneration
}

public enum TransferReadiness: Equatable, Sendable {
    case notReceiving
    /// 还没收到本条的结束通知。
    case endNotReceived(missingSlices: Int)
    case waitingForMoreData(missingSlices: Int)
    case ready(slices: UInt32)
    /// 清单和文件头都没有长度，结束通知也没带可用时长。
    case unknownLength
}

public enum StallDecision: Equatable, Sendable {
    case keepObserving
    /// 接收队列还有积压：先让解析追上，不急着续传或收尾。
    case drainQueue
    case resumeFromGap(offset: UInt32)
    case finish
    case pause(TransferPauseReason)
}

/// 一条蓝牙录音的接收状态：文件头边界、切片覆盖、代次和停顿判断都在这里，
/// 不依赖界面，也不依赖真实日志。
public struct FileTransfer: Equatable, Sendable {
    public let fileID: UInt32
    public private(set) var generation: TransferGeneration
    public private(set) var state: TransferState
    public private(set) var expectedBytes: Int?
    public private(set) var expectedSlices: UInt32?
    public private(set) var head: FileHead?
    public private(set) var headAccepted = false
    public private(set) var endMatched = false
    public private(set) var coverage = SliceCoverage()
    public private(set) var packetCount = 0
    /// 最后收到切片的时间：重复片、冲突片、超范围片也会刷新它，只用于诊断。
    public private(set) var lastPacketReceived: Date
    /// 最后一次真正推进连续覆盖（或文件头/新尝试就绪）的时间。停顿判定只看这个。
    public private(set) var lastProgress: Date
    public private(set) var gapResumes = 0
    public private(set) var noProgressStalls = 0
    /// 这条任务是从磁盘检查点接着做的。续传的前几片要和已有内容比对。
    public private(set) var resumedFromCheckpoint = false

    /// 上次续传时连续覆盖到了多少片，用来判断这次停顿有没有进展。
    public private(set) var progressAtLastGapResume: UInt32 = 0

    public init(fileID: UInt32, expectedBytes: Int?, generation: TransferGeneration,
                now: Date = .now, resumingFrom persisted: [UInt8]? = nil) {
        self.fileID = fileID
        self.generation = generation
        self.state = .queued
        self.lastPacketReceived = now
        self.lastProgress = now
        if let expectedBytes, expectedBytes > 0 {
            self.expectedBytes = expectedBytes
            self.expectedSlices = Self.slices(forBytes: expectedBytes)
            coverage.reserve(expectedBytes: expectedBytes)
        }
        if let persisted, !persisted.isEmpty, coverage.seedContiguous(persisted) {
            resumedFromCheckpoint = true
            progressAtLastGapResume = coverage.contiguousCount
        }
    }

    /// 进度 = 从第 0 片起连续、已收下的音频字节。缺口之后的片不算。
    /// PR1 只统计内存里的连续范围；持久化检查点属于 PR2，不能把这里的数当成已落盘。
    public var progressBytes: Int { coverage.bytes }
    public var resumeOffsetUnits: UInt32 { coverage.resumeUnits }
    public var assembledData: Data { Data(coverage.contiguousData) }

    private static func slices(forBytes bytes: Int) -> UInt32 {
        UInt32((bytes + Slice.dataSize - 1) / Slice.dataSize)
    }

    /// 任务真正发出去时进入「等文件头」。续传也走这里，并带上新的尝试代次。
    public mutating func beginAttempt(_ newGeneration: TransferGeneration, now: Date = .now) {
        generation = newGeneration
        headAccepted = false
        head = nil
        endMatched = false
        state = .awaitingFileHead
        lastPacketReceived = now
        lastProgress = now
    }

    // MARK: 文件头

    public mutating func acceptHead(
        _ head: FileHead,
        statusCode: UInt8,
        keyAvailable: Bool,
        generation: TransferGeneration,
        now: Date = .now
    ) -> HeadAcceptance {
        guard generation == self.generation else { return .staleGeneration }
        guard head.fileID == fileID else {
            return .mismatchedFile(expected: fileID, got: head.fileID)
        }
        guard statusCode == 0 else { return .rejected(code: statusCode) }
        guard keyAvailable else { return .keyNotReady }

        self.head = head
        headAccepted = true
        endMatched = false
        if let bytes = head.audioBytes, bytes > 0 {
            expectedBytes = bytes
            expectedSlices = Self.slices(forBytes: bytes)
            coverage.reserve(expectedBytes: bytes)
        }
        state = .receiving
        lastPacketReceived = now
        lastProgress = now
        return .accepted(expectedBytes: expectedBytes)
    }

    // MARK: 切片

    public mutating func acceptSlice(
        sequence: UInt32,
        decrypted: [UInt8],
        generation: TransferGeneration,
        now: Date = .now
    ) -> SliceAcceptance {
        guard generation == self.generation else { return .staleGeneration }
        // 文件头没到、密钥没就绪时，任何切片都不收：那是上一条的尾巴。
        guard headAccepted, state == .receiving else { return .notReady }

        // 收到包本身不算进展：重复片、冲突片、超范围片和旧流也会持续送片。
        // 只有真正推进连续覆盖才刷新有效进展；否则“无进展”计时永远被无效片重置，
        // 任务会一直占着 job，既不续传也不进入可恢复暂停。
        packetCount += 1
        lastPacketReceived = now
        let before = coverage.contiguousCount
        let acceptance = coverage.offer(sequence: sequence, bytes: decrypted, expectedSlices: expectedSlices)
        if case .accepted = acceptance, coverage.contiguousCount > before {
            lastProgress = now
        }
        return acceptance
    }

    // MARK: 结束通知

    public mutating func acceptEnd(
        fileID doneID: UInt32,
        durationMs: UInt32?,
        generation: TransferGeneration,
        now: Date = .now
    ) -> EndAcceptance {
        guard generation == self.generation else { return .staleGeneration }
        guard doneID != 0 else { return .unknownFileID }
        guard doneID == fileID else { return .mismatched(expected: fileID, got: doneID) }
        guard headAccepted else { return .withoutFileHead }

        endMatched = true
        // 总长未知时，结束通知里的时长是唯一可用的长度依据：20 ms 一片。
        if expectedSlices == nil, let durationMs, durationMs > 0 {
            let slices = durationMs / 20
            if slices > 0 {
                expectedSlices = slices
                expectedBytes = Int(slices) * Slice.dataSize
            }
        }
        return .matched
    }

    // MARK: 收齐判断

    public var readiness: TransferReadiness {
        guard headAccepted else { return .notReceiving }
        guard let expectedSlices else {
            return endMatched ? .unknownLength : .endNotReceived(missingSlices: 0)
        }
        let missing = expectedSlices > coverage.contiguousCount ? Int(expectedSlices - coverage.contiguousCount) : 0
        if missing > 0 { return .waitingForMoreData(missingSlices: missing) }
        // 覆盖够了也要等本条的结束通知，防止把别的文件的结束当成本条结束。
        return endMatched ? .ready(slices: coverage.contiguousCount) : .endNotReceived(missingSlices: 0)
    }

    // MARK: 停顿观察

    /// 3 秒没数据不再直接当成传完：先看接收队列，再按缺口续传；
    /// 连续两次都没有新进展才进入可恢复暂停。
    ///
    /// `idle` 必须按「最后一次有效进展」（`lastProgress`）计算，不能用收包时间：
    /// 重复片、冲突片、超范围片和旧流会持续送片，按收包时间算永远不会停顿。
    public mutating func observe(idleFor idle: TimeInterval, backlog: Int, now: Date = .now) -> StallDecision {
        switch state {
        case .completed, .failed, .cancelled, .verifying, .saving:
            return .keepObserving
        case .paused:
            return .keepObserving
        case .queued, .awaitingFileHead, .receiving:
            break
        }

        if backlog > 0 { return .drainQueue }

        guard headAccepted else {
            guard idle >= 5 else { return .keepObserving }
            if gapResumes == 0 {
                gapResumes = 1
                progressAtLastGapResume = coverage.contiguousCount
                generation = generation.nextAttempt()
                lastProgress = now
                return .resumeFromGap(offset: coverage.resumeUnits)
            }
            noProgressStalls += 1
            state = .paused(.stalled(noProgressAttempts: noProgressStalls))
            return .pause(.stalled(noProgressAttempts: noProgressStalls))
        }

        guard idle >= 3 else { return .keepObserving }

        switch readiness {
        case .ready:
            return .finish
        case .unknownLength:
            state = .paused(.stalled(noProgressAttempts: noProgressStalls + 1))
            return .pause(.stalled(noProgressAttempts: noProgressStalls + 1))
        case .notReceiving:
            return .keepObserving
        case .endNotReceived, .waitingForMoreData:
            break
        }

        if coverage.contiguousCount > progressAtLastGapResume || gapResumes == 0 {
            gapResumes += 1
            progressAtLastGapResume = coverage.contiguousCount
            noProgressStalls = 0
            generation = generation.nextAttempt()
            headAccepted = false
            endMatched = false
            state = .awaitingFileHead
            lastProgress = now
            return .resumeFromGap(offset: coverage.resumeUnits)
        }

        noProgressStalls += 1
        if noProgressStalls < 2 {
            // 第一次没进展：再续一次，不立刻放弃。
            gapResumes += 1
            generation = generation.nextAttempt()
            headAccepted = false
            endMatched = false
            state = .awaitingFileHead
            lastProgress = now
            return .resumeFromGap(offset: coverage.resumeUnits)
        }
        let expected = expectedSlices ?? coverage.contiguousCount
        let missing = expected > coverage.contiguousCount ? Int(expected - coverage.contiguousCount) : 0
        let reason: TransferPauseReason = endMatched
            ? .missingSlices(count: missing)
            : .stalled(noProgressAttempts: noProgressStalls)
        state = .paused(reason)
        return .pause(reason)
    }

    // MARK: 状态迁移

    public mutating func markVerifying() {
        guard headAccepted else { return }
        state = .verifying
    }

    public mutating func markSaving() {
        state = .saving
    }

    public mutating func markCompleted() {
        state = .completed
    }

    public mutating func fail(_ failure: TransferFailure) {
        state = .failed(failure)
    }

    public mutating func pause(_ reason: TransferPauseReason) {
        state = .paused(reason)
    }

    public mutating func cancel() {
        state = .cancelled
    }
}
