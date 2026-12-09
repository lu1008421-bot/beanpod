import Foundation

/// 录音豆传输任务在磁盘上的状态。只记录任务身份和进度，不记录任何密钥或协议载荷。
public enum TransferTaskState: String, Codable, Sendable, Equatable {
    /// 用户选择、等待开始。
    case queued
    /// 正在接收。
    case receiving
    /// 连接断开，等待设备回来。
    case waitingForDevice
    /// 用户主动暂停。
    case pausedByUser
    /// 连续无进展，保留断点等待用户重试。
    case retryPaused
    /// 设备清单确认源文件已不存在。
    case sourceMissing
    /// 源文件长度/时长和断点记录不一致。
    case sourceChanged
    /// 用户主动取消；不会自动重启。
    case cancelled
}

public struct TransferTaskRecord: Codable, Equatable, Sendable, Identifiable {
    public var deviceID: String
    public var fileID: UInt32
    public var expectedBytes: Int?
    public var durationMs: UInt32?
    public var protocolVersion: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var queueIndex: Int
    public var state: TransferTaskState
    /// 连续无进展的次数；有新有效片时归零。
    public var noProgressAttempts: Int
    /// 为什么停在当前状态。只放稳定的原因代码，不放本地化文案或设备载荷。
    public var reason: String?

    public var id: String { "\(deviceID)-\(fileID)" }

    public init(
        deviceID: String,
        fileID: UInt32,
        expectedBytes: Int?,
        durationMs: UInt32?,
        protocolVersion: Int = TransferProtocol.version,
        createdAt: Date,
        updatedAt: Date = .now,
        queueIndex: Int,
        state: TransferTaskState,
        noProgressAttempts: Int = 0,
        reason: String? = nil
    ) {
        self.deviceID = deviceID
        self.fileID = fileID
        self.expectedBytes = expectedBytes
        self.durationMs = durationMs
        self.protocolVersion = protocolVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.queueIndex = queueIndex
        self.state = state
        self.noProgressAttempts = noProgressAttempts
        self.reason = reason
    }

    /// 重启后会自动接着做的状态。主动取消、用户暂停、连续失败和源文件异常都不在其中。
    public var isResumable: Bool {
        switch state {
        case .queued, .receiving, .waitingForDevice: true
        case .pausedByUser, .retryPaused, .sourceMissing, .sourceChanged, .cancelled: false
        }
    }
}

public enum TransferProtocol {
    public static let version = 1
}

public struct TransferCheckpoint: Codable, Equatable, Sendable {
    public var deviceID: String
    public var fileID: UInt32
    public var expectedBytes: Int?
    public var expectedSlices: UInt32?
    public var durationMs: UInt32?
    public var protocolVersion: Int
    public var createdAt: Date
    public var updatedAt: Date
    /// 从第 0 片起连续、已落盘的片数。只有这个数能当断点。
    public var contiguousSlices: UInt32
    /// 与 contiguousSlices × 160 一致；加载时会核对，不一致就回退或拒绝。
    public var contiguousBytes: Int
    /// 本次检查点的耗时（毫秒），用于观察 1 秒间隔是否合适：包含片段追加与 fsync，
    /// 不含随后这次 sidecar 自身的原子替换（它要把这个值写进文件，无法自我计时）。
    public var writeMillis: Double
    /// 每次成功提交加一，用来判断 current/prev 的先后。
    public var generation: UInt64
    /// 与连续范围一起提交的重点标记（片序号）。旧版检查点写盘时没有这个字段，
    /// 解码为 nil；此时只能从后续重发的重叠片重新收集，不能凭空恢复。
    public var marks: [UInt32]?

    public init(
        deviceID: String,
        fileID: UInt32,
        expectedBytes: Int?,
        expectedSlices: UInt32?,
        durationMs: UInt32?,
        protocolVersion: Int = TransferProtocol.version,
        createdAt: Date,
        updatedAt: Date,
        contiguousSlices: UInt32,
        contiguousBytes: Int,
        writeMillis: Double,
        generation: UInt64,
        marks: [UInt32] = []
    ) {
        self.deviceID = deviceID
        self.fileID = fileID
        self.expectedBytes = expectedBytes
        self.expectedSlices = expectedSlices
        self.durationMs = durationMs
        self.protocolVersion = protocolVersion
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.contiguousSlices = contiguousSlices
        self.contiguousBytes = contiguousBytes
        self.writeMillis = writeMillis
        self.generation = generation
        self.marks = marks
    }
}

public struct StoredTransfer: Equatable, Sendable {
    public let checkpoint: TransferCheckpoint
    /// 正好是 checkpoint.contiguousBytes 长的连续音频。
    public let data: Data
    /// 当前检查点损坏、从 prev 恢复时为 true。
    public let recoveredFromPrevious: Bool

    public init(checkpoint: TransferCheckpoint, data: Data, recoveredFromPrevious: Bool = false) {
        self.checkpoint = checkpoint
        self.data = data
        self.recoveredFromPrevious = recoveredFromPrevious
    }
}

public struct CheckpointUpdate: Sendable {
    public let deviceID: String
    public let fileID: UInt32
    public let expectedBytes: Int?
    public let expectedSlices: UInt32?
    public let durationMs: UInt32?
    public let createdAt: Date
    /// 已经落盘的连续字节数；新数据必须从这一位置追加。
    public let startOffset: Int
    public let contiguousSlices: UInt32
    public let newBytes: Data
    /// 落在本次连续范围里的重点标记，和片段一起提交，恢复时才能不依赖重发。
    public let marks: [UInt32]

    public init(
        deviceID: String,
        fileID: UInt32,
        expectedBytes: Int?,
        expectedSlices: UInt32?,
        durationMs: UInt32?,
        createdAt: Date,
        startOffset: Int,
        contiguousSlices: UInt32,
        newBytes: Data,
        marks: [UInt32] = []
    ) {
        self.deviceID = deviceID
        self.fileID = fileID
        self.expectedBytes = expectedBytes
        self.expectedSlices = expectedSlices
        self.durationMs = durationMs
        self.createdAt = createdAt
        self.startOffset = startOffset
        self.contiguousSlices = contiguousSlices
        self.newBytes = newBytes
        self.marks = marks
    }
}

/// 独立的串行落盘组件：`Transfers/queue.json` + 每个任务的 `data.part` / `checkpoint.json`。
/// 检查点先追加并 fsync 片段，再原子替换 checkpoint；current 损坏时用 prev 回退。
public final class TransferStore: @unchecked Sendable {
    public let root: URL
    private let io = DispatchQueue(label: "com.beanpod.transfer-store", qos: .utility)
    private let fm = FileManager.default

    public init(root: URL) {
        self.root = root
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    // MARK: 队列

    /// 队列文件很小，启动时同步读，保证在第一次列文件前就拿到用户原有任务。
    public func loadQueue() -> [TransferTaskRecord] {
        io.sync {
            let url = queueURL
            if let tasks: [TransferTaskRecord] = readJSON(at: url) {
                return tasks.sorted { ($0.queueIndex, $0.createdAt) < ($1.queueIndex, $1.createdAt) }
            }
            let previous = previousURL(for: url)
            if let tasks: [TransferTaskRecord] = readJSON(at: previous) {
                return tasks.sorted { ($0.queueIndex, $0.createdAt) < ($1.queueIndex, $1.createdAt) }
            }
            return []
        }
    }

    /// 从主线程连续调用时，串行队列保证写入顺序与调用顺序一致。
    public func saveQueue(_ tasks: [TransferTaskRecord]) {
        io.async { [self] in
            guard let data = try? Self.encoder.encode(tasks) else { return }
            try? writeAtomically(data, to: queueURL, keepingPrevious: true)
        }
    }

    // MARK: 检查点

    public func load(deviceID: String, fileID: UInt32) async -> StoredTransfer? {
        await withCheckedContinuation { continuation in
            io.async { [self] in
                continuation.resume(returning: loadSync(deviceID: deviceID, fileID: fileID))
            }
        }
    }

    @discardableResult
    public func writeCheckpoint(_ update: CheckpointUpdate) async throws -> TransferCheckpoint {
        try await withCheckedThrowingContinuation { continuation in
            io.async { [self] in
                do {
                    continuation.resume(returning: try writeCheckpointSync(update))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// 正常退出时用：同步写最后一个检查点（调用方在进程结束前等待）。
    @discardableResult
    public func writeCheckpointSynchronously(_ update: CheckpointUpdate) throws -> TransferCheckpoint {
        try io.sync { try writeCheckpointSync(update) }
    }

    /// 正常退出时用：同步写队列。
    public func saveQueueSynchronously(_ tasks: [TransferTaskRecord]) {
        io.sync { [self] in
            guard let data = try? Self.encoder.encode(tasks) else { return }
            try? writeAtomically(data, to: queueURL, keepingPrevious: true)
        }
    }

    /// 只清理指定任务的片段，不碰其他任务或原始录音。
    public func discard(deviceID: String, fileID: UInt32) {
        io.async { [self] in
            try? fm.removeItem(at: taskDirectory(deviceID: deviceID, fileID: fileID))
        }
    }

    /// 片段文件当前多大。用来区分「没有断点」和「有片段但 sidecar 不可用」。
    public func partialByteCount(deviceID: String, fileID: UInt32) -> Int {
        io.sync {
            let attributes = try? fm.attributesOfItem(atPath: partURL(deviceID: deviceID, fileID: fileID).path)
            return (attributes?[.size] as? NSNumber)?.intValue ?? 0
        }
    }

    /// 设备身份从广播 MAC/系统 UUID 切换到序列号时，把同一批任务和断点目录迁到新身份下。
    /// 目标目录已存在时保留两份现场，不覆盖已有断点。
    @discardableResult
    public func migrateDevice(from oldID: String, to newID: String, fileIDs: [UInt32]) -> Set<UInt32> {
        guard oldID != newID else { return Set(fileIDs) }
        return io.sync {
            var migrated: Set<UInt32> = []
            for fileID in Set(fileIDs) {
                let oldDirectory = taskDirectory(deviceID: oldID, fileID: fileID)
                let newDirectory = taskDirectory(deviceID: newID, fileID: fileID)
                if fm.fileExists(atPath: oldDirectory.path) {
                    guard !fm.fileExists(atPath: newDirectory.path) else { continue }
                    do {
                        try fm.moveItem(at: oldDirectory, to: newDirectory)
                    } catch {
                        continue
                    }
                }
                rewriteCheckpointDeviceID(in: newDirectory, deviceID: newID)
                migrated.insert(fileID)
            }
            return migrated
        }
    }

    // MARK: 路径

    public func taskDirectory(deviceID: String, fileID: UInt32) -> URL {
        root.appendingPathComponent("\(safe(deviceID))-\(fileID)", isDirectory: true)
    }

    public func partURL(deviceID: String, fileID: UInt32) -> URL {
        taskDirectory(deviceID: deviceID, fileID: fileID).appendingPathComponent("data.part")
    }

    public func checkpointURL(deviceID: String, fileID: UInt32) -> URL {
        taskDirectory(deviceID: deviceID, fileID: fileID).appendingPathComponent("checkpoint.json")
    }

    var queueURL: URL { root.appendingPathComponent("queue.json") }

    // MARK: 内部

    private func loadSync(deviceID: String, fileID: UInt32) -> StoredTransfer? {
        let directory = taskDirectory(deviceID: deviceID, fileID: fileID)
        let part = directory.appendingPathComponent("data.part")
        let current = directory.appendingPathComponent("checkpoint.json")
        let previous = directory.appendingPathComponent("checkpoint.prev.json")
        let attributes = try? fm.attributesOfItem(atPath: part.path)
        let partSize = (attributes?[.size] as? NSNumber)?.intValue ?? 0

        if let checkpoint: TransferCheckpoint = readJSON(at: current), checkpoint.isConsistent, checkpoint.contiguousBytes <= partSize {
            if partSize > checkpoint.contiguousBytes { truncate(part, to: checkpoint.contiguousBytes) }
            if let data = readPrefix(part, count: checkpoint.contiguousBytes) {
                return StoredTransfer(checkpoint: checkpoint, data: data)
            }
        }
        // current 半写/损坏：退回上一个完整提交。
        if let checkpoint: TransferCheckpoint = readJSON(at: previous), checkpoint.isConsistent, checkpoint.contiguousBytes <= partSize {
            truncate(part, to: checkpoint.contiguousBytes)
            if let data = readPrefix(part, count: checkpoint.contiguousBytes) {
                // 把 prev 恢复成 current，后面继续写时仍以它为基线。
                if let encoded = try? Self.encoder.encode(checkpoint) {
                    try? writeAtomically(encoded, to: current, keepingPrevious: false)
                }
                return StoredTransfer(checkpoint: checkpoint, data: data, recoveredFromPrevious: true)
            }
        }
        return nil
    }

    private func writeCheckpointSync(_ update: CheckpointUpdate) throws -> TransferCheckpoint {
        let started = Date.now
        let directory = taskDirectory(deviceID: update.deviceID, fileID: update.fileID)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let part = directory.appendingPathComponent("data.part")
        let current = directory.appendingPathComponent("checkpoint.json")
        let previous = directory.appendingPathComponent("checkpoint.prev.json")

        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        let handle = try FileHandle(forUpdating: part)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        if size > update.startOffset {
            // 上次检查点之后写了但没提交 commit：只信任已提交范围。
            try handle.truncate(atOffset: UInt64(update.startOffset))
            try handle.seek(toOffset: UInt64(update.startOffset))
        } else if size < update.startOffset {
            throw TransferStoreError.partShorterThanCheckpoint(part: size, checkpoint: update.startOffset)
        }
        if !update.newBytes.isEmpty {
            try handle.write(contentsOf: update.newBytes)
            try handle.synchronize()
        }
        let contiguousBytes = update.startOffset + update.newBytes.count
        let previousCheckpoint: TransferCheckpoint? = readJSON(at: current)
        // 只保存落在已提交连续范围内的标记；超出范围的片还没落盘，不能当恢复数据。
        let committedMarks = Array(Set(update.marks.filter { $0 < update.contiguousSlices })).sorted()
        let checkpoint = TransferCheckpoint(
            deviceID: update.deviceID,
            fileID: update.fileID,
            expectedBytes: update.expectedBytes,
            expectedSlices: update.expectedSlices,
            durationMs: update.durationMs,
            createdAt: update.createdAt,
            updatedAt: .now,
            contiguousSlices: update.contiguousSlices,
            contiguousBytes: contiguousBytes,
            writeMillis: 0,
            generation: (previousCheckpoint?.generation ?? 0) &+ 1,
            marks: committedMarks
        )
        var finalized = checkpoint
        // 计时到写 sidecar 之前：包含片段追加与 fsync（本次最常见的开销），
        // 不含紧随其后的 sidecar 原子替换/目录 fsync；这几步的耗时只能在下一次提交里观察。
        finalized.writeMillis = Date.now.timeIntervalSince(started) * 1000
        let data = try Self.encoder.encode(finalized)
        try writeAtomically(data, to: current, keepingPrevious: true, previousOverride: previous)
        return finalized
    }

    private func writeAtomically(_ data: Data, to url: URL, keepingPrevious: Bool,
                                 previousOverride: URL? = nil) throws {
        let directory = url.deletingLastPathComponent()
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        let tmp = directory.appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
        try data.write(to: tmp)
        fsyncFile(tmp)
        if keepingPrevious, fm.fileExists(atPath: url.path) {
            let previous = previousOverride ?? previousURL(for: url)
            try? fm.removeItem(at: previous)
            try fm.moveItem(at: url, to: previous)
        }
        if !keepingPrevious, fm.fileExists(atPath: url.path) {
            _ = try fm.replaceItemAt(url, withItemAt: tmp)
            fsyncDirectory(directory)
            return
        }
        try fm.moveItem(at: tmp, to: url)
        fsyncDirectory(directory)
    }

    private func truncate(_ url: URL, to count: Int) {
        guard let handle = try? FileHandle(forUpdating: url) else { return }
        defer { try? handle.close() }
        try? handle.truncate(atOffset: UInt64(count))
        try? handle.synchronize()
    }

    private func readPrefix(_ url: URL, count: Int) -> Data? {
        guard count >= 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: 0)
            let data = try handle.read(upToCount: count) ?? Data()
            return data.count == count ? data : nil
        } catch {
            return nil
        }
    }

    private func readJSON<T: Decodable>(at url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder.decode(T.self, from: data)
    }

    private func rewriteCheckpointDeviceID(in directory: URL, deviceID: String) {
        for name in ["checkpoint.json", "checkpoint.prev.json"] {
            let url = directory.appendingPathComponent(name)
            guard var checkpoint: TransferCheckpoint = readJSON(at: url),
                  checkpoint.deviceID != deviceID else { continue }
            checkpoint.deviceID = deviceID
            guard let data = try? Self.encoder.encode(checkpoint) else { continue }
            try? writeAtomically(data, to: url, keepingPrevious: false)
        }
    }

    private func previousURL(for url: URL) -> URL {
        let name = url.deletingPathExtension().lastPathComponent
        return url.deletingLastPathComponent()
            .appendingPathComponent("\(name).prev")
            .appendingPathExtension(url.pathExtension)
    }

    private func safe(_ text: String) -> String {
        String(text.map { $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" ? $0 : "_" })
    }

    private func fsyncFile(_ url: URL) {
        let fd = open(url.path, O_RDONLY)
        if fd >= 0 { fsync(fd); close(fd) }
    }

    private func fsyncDirectory(_ url: URL) {
        let fd = open(url.path, O_RDONLY)
        if fd >= 0 { fsync(fd); close(fd) }
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .secondsSince1970
        e.outputFormatting = [.sortedKeys]
        return e
    }()

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .secondsSince1970
        return d
    }()
}

public enum TransferStoreError: Error, Equatable {
    case partShorterThanCheckpoint(part: Int, checkpoint: Int)
}

public extension TransferCheckpoint {
    /// 长度字段必须自洽，否则这个检查点不可信。
    var isConsistent: Bool {
        contiguousBytes >= 0
            && contiguousBytes % Slice.dataSize == 0
            && UInt32(contiguousBytes / Slice.dataSize) == contiguousSlices
    }

    /// 只认已提交连续范围里的标记。旧版检查点没有 marks 时为 nil，等价于没有可恢复标记。
    var committedMarks: Set<UInt32> {
        guard let marks else { return [] }
        return Set(marks.filter { $0 < contiguousSlices })
    }
}
