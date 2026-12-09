import CryptoKit
import Foundation

/// 设备稳定标识只以哈希形式进入 sidecar 和日志，避免把完整 MAC / 系统标识写出去。
public enum DeviceIdentity {
    public static func hash(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    public static func transferID(serial: String?, legacyKey: String?) -> String {
        if let serial {
            let normalized = serial.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !normalized.isEmpty { return hash("serial:\(normalized)") }
        }
        if let legacyKey, !legacyKey.isEmpty { return hash(legacyKey) }
        return hash("unknown-device")
    }

    public static func hasRememberedPeripheral(mac: String?, uuid: String?) -> Bool {
        [mac, uuid].contains { value in
            guard let value else { return false }
            return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }
}

/// 重试只统计「连续没有新有效片」的次数；一旦有新片就归零。
public struct RetryBudget: Codable, Equatable, Sendable {
    public static let limit = 3

    public private(set) var consecutiveNoProgress: Int

    public init(consecutiveNoProgress: Int = 0) {
        self.consecutiveNoProgress = consecutiveNoProgress
    }

    /// 返回是否应该停下等待用户。连续三次没有进展就暂停，避免无限回连。
    @discardableResult
    public mutating func record(progressed: Bool) -> Bool {
        if progressed {
            consecutiveNoProgress = 0
        } else {
            consecutiveNoProgress += 1
        }
        return shouldPause
    }

    public var shouldPause: Bool { consecutiveNoProgress >= Self.limit }

    public mutating func reset() { consecutiveNoProgress = 0 }
}

/// 续传前先请求少量已知重叠片，用内容身份确认设备给的还是同一段。
/// 请求偏移按协议是「片数 × 166」，对应音频位置是「片数 × 160」。
public enum ResumeOverlap {
    public static let defaultSlices: UInt32 = 3

    public static func firstSequence(contiguousSlices: UInt32, overlap: UInt32 = defaultSlices) -> UInt32 {
        contiguousSlices > overlap ? contiguousSlices - overlap : 0
    }

    public static func requestUnits(contiguousSlices: UInt32, overlap: UInt32 = defaultSlices) -> UInt32 {
        firstSequence(contiguousSlices: contiguousSlices, overlap: overlap) &* 166
    }

    public static func requestedSequences(contiguousSlices: UInt32,
                                          overlap: UInt32 = defaultSlices) -> Range<UInt32> {
        let first = firstSequence(contiguousSlices: contiguousSlices, overlap: overlap)
        return first..<contiguousSlices
    }
}
