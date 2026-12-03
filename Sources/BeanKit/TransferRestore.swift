import Foundation

/// 设备清单里能用来核对断点任务的字段。只需要身份，不需要音频内容。
public struct RemoteFileIdentity: Equatable, Sendable {
    public let fileID: UInt32
    public let durationMs: UInt32
    public let audioBytes: Int?

    public init(fileID: UInt32, durationMs: UInt32, audioBytes: Int?) {
        self.fileID = fileID
        self.durationMs = durationMs
        self.audioBytes = audioBytes
    }
}

public struct TransferRestorePlan: Equatable, Sendable {
    public let records: [TransferTaskRecord]
    /// 按用户原来的顺序恢复的任务；主动取消、用户暂停、连续失败等不在其中。
    public let resumeOrder: [UInt32]

    public init(records: [TransferTaskRecord], resumeOrder: [UInt32]) {
        self.records = records
        self.resumeOrder = resumeOrder
    }
}

/// 回连后核对源文件身份并决定恢复顺序。这里没有「自动下载开关」参数：
/// 用户原来选过的任务不依赖全局设置；只排除用户明确停止或源文件异常的任务。
public enum TransferRestorePolicy {
    public static func plan(
        records: [TransferTaskRecord],
        deviceID: String,
        remote: [UInt32: RemoteFileIdentity],
        activeFileID: UInt32
    ) -> TransferRestorePlan {
        var updated = records
        var resumed: [(index: Int, id: UInt32)] = []

        for i in updated.indices {
            guard updated[i].deviceID == deviceID, updated[i].isResumable else { continue }
            let id = updated[i].fileID
            // 还在录的那条设备不让下载：保持等待，不误报「文件不存在」。
            if activeFileID == id { continue }
            guard let file = remote[id] else {
                if updated[i].state != .sourceMissing {
                    updated[i].state = .sourceMissing
                    updated[i].reason = "sourceMissing"
                    updated[i].updatedAt = .now
                }
                continue
            }
            if updated[i].protocolVersion != TransferProtocol.version {
                updated[i].state = .sourceChanged
                updated[i].reason = "protocolVersion"
                updated[i].updatedAt = .now
                continue
            }
            if let recorded = updated[i].expectedBytes, recorded > 0, let actual = file.audioBytes, actual > 0,
               abs(recorded - actual) > Slice.dataSize * 2 {
                updated[i].state = .sourceChanged
                updated[i].reason = "sizeChanged"
                updated[i].updatedAt = .now
                continue
            }
            if let recorded = updated[i].durationMs, recorded > 0, file.durationMs > 0 {
                let tolerance = max(1000, Int(Double(recorded) * 0.02))
                if abs(Int(recorded) - Int(file.durationMs)) > tolerance {
                    updated[i].state = .sourceChanged
                    updated[i].reason = "durationChanged"
                    updated[i].updatedAt = .now
                    continue
                }
            }
            updated[i].state = .queued
            resumed.append((updated[i].queueIndex, id))
        }

        let order = resumed.sorted { ($0.index, $0.id) < ($1.index, $1.id) }.map(\.id)
        return TransferRestorePlan(records: updated, resumeOrder: order)
    }
}
