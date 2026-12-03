import Foundation

// MARK: - 入口检查

public enum WiFiPreflightBlock: Equatable, Sendable {
    case recording
    case batteryUnknown
    case batteryTooLow(percent: Int)
    case diskSpaceUnknown
    case insufficientDisk(availableBytes: Int, requiredBytes: Int)
    case noWiFiInterface
    case networkIdentityUnknown
    case noFiles
}

public enum WiFiPreflightResult: Equatable, Sendable {
    case ready
    case blocked(WiFiPreflightBlock)
}

/// 快传开始前的纯策略：不在录音、电量已知且 >30%、磁盘空间足够、有可用 Wi‑Fi 接口。
public enum WiFiPreflightPolicy {
    public static let minimumBatteryPercent = 31

    public static func check(
        isRecording: Bool,
        batteryPercent: Int?,
        availableBytes: Int?,
        requiredBytes: Int,
        hasWiFiInterface: Bool,
        hasKnownNetwork: Bool,
        fileCount: Int
    ) -> WiFiPreflightResult {
        if fileCount == 0 { return .blocked(.noFiles) }
        if isRecording { return .blocked(.recording) }
        guard let batteryPercent else { return .blocked(.batteryUnknown) }
        if batteryPercent <= 30 { return .blocked(.batteryTooLow(percent: batteryPercent)) }
        guard hasWiFiInterface else { return .blocked(.noWiFiInterface) }
        guard hasKnownNetwork else { return .blocked(.networkIdentityUnknown) }
        guard requiredBytes > 0 else { return .blocked(.noFiles) }
        guard let availableBytes else { return .blocked(.diskSpaceUnknown) }
        if availableBytes < requiredBytes {
            return .blocked(.insufficientDisk(availableBytes: availableBytes, requiredBytes: requiredBytes))
        }
        return .ready
    }

    /// 下载和解码都会占空间：原始片段 + 候选 Ogg/WAV，再留 50 MB 余量。
    public static func requiredDiskBytes(forAudioBytes bytes: Int) -> Int {
        max(0, bytes) * 3 + 50 * 1024 * 1024
    }
}

// MARK: - 跨通道续传

public struct CrossChannelRemote: Equatable, Sendable {
    public let fileID: UInt32
    public let expectedBytes: Int?
    public let durationMs: UInt32?
    public let protocolVersion: Int

    public init(fileID: UInt32, expectedBytes: Int?, durationMs: UInt32?, protocolVersion: Int) {
        self.fileID = fileID
        self.expectedBytes = expectedBytes
        self.durationMs = durationMs
        self.protocolVersion = protocolVersion
    }
}

public enum CrossChannelReject: String, Error, Equatable, Sendable {
    case noCheckpoint
    case deviceMismatch
    case fileMismatch
    case protocolMismatch
    case sizeMismatch
    case durationMismatch
    case emptyCheckpoint
}

public struct CrossChannelPlan: Equatable, Sendable {
    public let contiguousSlices: UInt32
    /// 请求偏移，单位 166 字节；故意退回 3 片做内容重叠校验。
    public let offsetUnits: UInt32
    public let firstSequence: UInt32

    public init(contiguousSlices: UInt32) {
        self.contiguousSlices = contiguousSlices
        self.firstSequence = ResumeOverlap.firstSequence(contiguousSlices: contiguousSlices)
        self.offsetUnits = ResumeOverlap.requestUnits(contiguousSlices: contiguousSlices)
    }
}

/// BLE 与 Wi‑Fi 共用同一份检查点。只有设备、fileID、协议版本、字节数和时长一致，
/// 且检查点非空时才允许沿用片段；调用方还要用请求回来的重叠片做内容校验。
public enum CrossChannelResume {
    public static func plan(
        checkpoint: TransferCheckpoint?,
        deviceID: String,
        remote: CrossChannelRemote
    ) -> Result<CrossChannelPlan, CrossChannelReject> {
        guard let checkpoint else { return .failure(.noCheckpoint) }
        guard checkpoint.deviceID == deviceID else { return .failure(.deviceMismatch) }
        guard checkpoint.fileID == remote.fileID else { return .failure(.fileMismatch) }
        guard checkpoint.protocolVersion == remote.protocolVersion else { return .failure(.protocolMismatch) }
        if let recorded = checkpoint.expectedBytes, recorded > 0,
           let actual = remote.expectedBytes, actual > 0,
           abs(recorded - actual) > Slice.dataSize * 2 {
            return .failure(.sizeMismatch)
        }
        if let recorded = checkpoint.durationMs, recorded > 0,
           let actual = remote.durationMs, actual > 0 {
            let tolerance = max(1000, Int(Double(recorded) * 0.02))
            if abs(Int(recorded) - Int(actual)) > tolerance {
                return .failure(.durationMismatch)
            }
        }
        guard checkpoint.contiguousSlices > 0, checkpoint.contiguousBytes > 0 else {
            return .failure(.emptyCheckpoint)
        }
        return .success(CrossChannelPlan(contiguousSlices: checkpoint.contiguousSlices))
    }
}

// MARK: - 网络身份

public struct WiFiNetworkIdentity: Equatable, Sendable {
    public let interface: String
    public let ssid: String
    public let router: String

    public init(interface: String, ssid: String, router: String) {
        self.interface = interface
        self.ssid = ssid
        self.router = router
    }
}

/// 恢复网络的判定：接口相同、SSID 相同（两边都读得到）、网关不冲突，并且网关可达。
/// 只有网关相同不算成功；SSID 读不到也不宣称已恢复。
public enum WiFiIdentityPolicy {
    public static func isSameNetwork(
        before: WiFiNetworkIdentity,
        after: WiFiNetworkIdentity,
        gatewayReachable: Bool
    ) -> Bool {
        guard gatewayReachable else { return false }
        guard !before.ssid.isEmpty, !after.ssid.isEmpty else { return false }
        guard before.interface == after.interface else { return false }
        guard before.ssid == after.ssid else { return false }
        if !before.router.isEmpty, !after.router.isEmpty, before.router != after.router {
            return false
        }
        return true
    }
}
