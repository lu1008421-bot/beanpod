import Foundation

/// BLE 回调队列上按秒聚合的原始通知指标。只统计字节数和时间，不保存通知内容。
public struct BLETelemetry: Equatable, Sendable {
    public let seconds: Double
    public let notificationBytes: Int
    public let notificationCount: Int
    public let averageQueueLatencyMillis: Double
    public let maximumQueueLatencyMillis: Double

    public init(seconds: Double, notificationBytes: Int, notificationCount: Int,
                averageQueueLatencyMillis: Double, maximumQueueLatencyMillis: Double) {
        self.seconds = seconds
        self.notificationBytes = notificationBytes
        self.notificationCount = notificationCount
        self.averageQueueLatencyMillis = averageQueueLatencyMillis
        self.maximumQueueLatencyMillis = maximumQueueLatencyMillis
    }

    public var bytesPerSecond: Double {
        seconds > 0 ? Double(notificationBytes) / seconds : 0
    }
}

/// 一条下载任务结束（完成/暂停/失败）时写一行诊断。
/// 所有字段都是计数、耗时或哈希标识；不含音频、密钥协商、Wi‑Fi 配置或完整设备标识。
public struct TransferDiagnostics: Equatable, Sendable {
    public var build: String
    public var sessionID: String
    public var deviceIDHash: String
    public var fileID: UInt32
    public var expectedBytes: Int?
    public var uniqueAudioBytes: Int
    public var duplicateSlices: Int
    public var missingSlices: Int
    public var conflictSlices: Int
    public var rejectedSlices: Int
    public var firstPacketWaitMillis: Double?
    public var notificationBytesPerSecondPeak: Double
    public var notificationBytesPerSecondAverage: Double
    public var uniqueAudioBytesPerSecond: Double
    public var queueLatencyAverageMillis: Double
    public var queueLatencyMaximumMillis: Double
    public var decryptMillis: Double
    public var checkpointWriteMillis: Double
    public var containerDecodeMillis: Double
    public var totalDownloadMillis: Double
    public var disconnectErrorDomain: String?
    public var disconnectErrorCode: Int?
    public var recoveryReason: String?
    public var outcome: String
    public var channel: String

    public init(
        build: String,
        sessionID: String,
        deviceIDHash: String,
        fileID: UInt32,
        expectedBytes: Int?,
        uniqueAudioBytes: Int,
        duplicateSlices: Int,
        missingSlices: Int,
        conflictSlices: Int,
        rejectedSlices: Int,
        firstPacketWaitMillis: Double?,
        notificationBytesPerSecondPeak: Double,
        notificationBytesPerSecondAverage: Double,
        uniqueAudioBytesPerSecond: Double,
        queueLatencyAverageMillis: Double,
        queueLatencyMaximumMillis: Double,
        decryptMillis: Double,
        checkpointWriteMillis: Double,
        containerDecodeMillis: Double,
        totalDownloadMillis: Double,
        disconnectErrorDomain: String? = nil,
        disconnectErrorCode: Int? = nil,
        recoveryReason: String? = nil,
        outcome: String,
        channel: String = "BLE"
    ) {
        self.build = build
        self.sessionID = sessionID
        self.deviceIDHash = deviceIDHash
        self.fileID = fileID
        self.expectedBytes = expectedBytes
        self.uniqueAudioBytes = uniqueAudioBytes
        self.duplicateSlices = duplicateSlices
        self.missingSlices = missingSlices
        self.conflictSlices = conflictSlices
        self.rejectedSlices = rejectedSlices
        self.firstPacketWaitMillis = firstPacketWaitMillis
        self.notificationBytesPerSecondPeak = notificationBytesPerSecondPeak
        self.notificationBytesPerSecondAverage = notificationBytesPerSecondAverage
        self.uniqueAudioBytesPerSecond = uniqueAudioBytesPerSecond
        self.queueLatencyAverageMillis = queueLatencyAverageMillis
        self.queueLatencyMaximumMillis = queueLatencyMaximumMillis
        self.decryptMillis = decryptMillis
        self.checkpointWriteMillis = checkpointWriteMillis
        self.containerDecodeMillis = containerDecodeMillis
        self.totalDownloadMillis = totalDownloadMillis
        self.disconnectErrorDomain = disconnectErrorDomain
        self.disconnectErrorCode = disconnectErrorCode
        self.recoveryReason = recoveryReason
        self.outcome = outcome
        self.channel = channel
    }

    /// 单行、固定字段顺序，便于 grep 和后续统计；不包含任何载荷。
    public func logLine() -> String {
        func ms(_ value: Double?) -> String {
            guard let value, value.isFinite else { return "-" }
            return String(format: "%.1f", value)
        }
        func rate(_ value: Double) -> String {
            value.isFinite ? String(format: "%.0f", value) : "-"
        }
        let disconnect = disconnectErrorDomain.map { "\($0)/\(disconnectErrorCode ?? 0)" } ?? "-"
        return [
            "传输诊断 通道 \(channel) 会话 \(sessionID) 构建 \(build)",
            "文件 \(fileID)",
            "体积 \(expectedBytes.map(String.init) ?? "未知")B",
            "唯一音频 \(uniqueAudioBytes)B",
            "重复 \(duplicateSlices) 缺片 \(missingSlices) 冲突 \(conflictSlices) 拒收 \(rejectedSlices)",
            "首包 \(ms(firstPacketWaitMillis))ms",
            "通知峰值 \(rate(notificationBytesPerSecondPeak))B/s 均值 \(rate(notificationBytesPerSecondAverage))B/s",
            "唯一音频吞吐 \(rate(uniqueAudioBytesPerSecond))B/s",
            "队列延迟 平均/最大 \(ms(queueLatencyAverageMillis))/\(ms(queueLatencyMaximumMillis))ms",
            "解密 \(ms(decryptMillis))ms 检查点写 \(ms(checkpointWriteMillis))ms 封装解码 \(ms(containerDecodeMillis))ms",
            "总耗时 \(ms(totalDownloadMillis))ms",
            "断开 \(disconnect)",
            "恢复 \(recoveryReason ?? "-")",
            "结果 \(outcome)",
            "设备 \(deviceIDHash)",
            "MTU/PHY/连接间隔 不可用（公开 API 未暴露）",
        ].joined(separator: " ")
    }
}
