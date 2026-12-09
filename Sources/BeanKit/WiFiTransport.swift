import Foundation

// MARK: - Wi‑Fi socket 抽象

/// 从 Wi‑Fi socket 读到的一条事件。和 Network.framework 解耦，断线重连可以用假 socket 测。
public enum WiFiSocketEvent: Sendable, Equatable {
    case text(String)
    case binary(Data)
    case closed(String)
}

/// 一条已经建立的 socket。实现方负责把读写放到自己的串行队列上。
public protocol WiFiSocketTransport: AnyObject, Sendable {
    func next() async -> WiFiSocketEvent
    func sendText(_ text: String)
    func setIdleLimit(_ seconds: Double)
    func close()
}

public enum WiFiConnectResult: Sendable {
    case connected(any WiFiSocketTransport)
    case failed(String)
}

/// 注入点：测试用假工厂确认「断线后确实新建了一条连接」。
public protocol WiFiSocketFactory: Sendable {
    func connect(host: String, port: Int, tls: Bool, timeout: TimeInterval) async -> WiFiConnectResult
}

// MARK: - 连接与重连

public struct WiFiConnectAttempt: Sendable, Equatable {
    public let number: Int
    public let error: String?
    public let millis: Double

    public init(number: Int, error: String?, millis: Double) {
        self.number = number
        self.error = error
        self.millis = millis
    }
}

public struct WiFiConnectReport: Sendable, Equatable {
    public let attempts: [WiFiConnectAttempt]

    public init(attempts: [WiFiConnectAttempt]) {
        self.attempts = attempts
    }

    /// 最后一次尝试的错误；nil 表示连上了。
    public var error: String? { attempts.last?.error }
    public var connected: Bool { error == nil && !attempts.isEmpty }
}

/// 一个 Wi‑Fi 会话里到录音豆热点的连接。
///
/// 只负责建链/断链和重连记账。关键在于：连接断开后 `next()` 会立刻关闭并丢掉旧 socket，
/// 下一轮 `connect()` 必须新建连接；否则 `next()` 会一直返回 `.closed`，
/// 循环会连续几次瞬间「重连」然后报「连接反复中断」，实际一次连接都没发生。
public final class WiFiConnection: @unchecked Sendable {
    /// 一个文件里最多再重连两次（即最多三条连接）。
    /// 预算按文件计：每开始一条新文件都要调用 `beginFile()`，不要把上一条文件的次数带过来。
    public static let maximumReconnects = 2

    private let factory: any WiFiSocketFactory
    private let host: String
    private let port: Int
    private let tls: Bool
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var transport: (any WiFiSocketTransport)?
    private var opened = 0
    private var reconnects = 0

    public init(factory: any WiFiSocketFactory, host: String, port: Int,
                tls: Bool, timeout: TimeInterval) {
        self.factory = factory
        self.host = host
        self.port = port
        self.tls = tls
        self.timeout = timeout
    }

    public var socket: (any WiFiSocketTransport)? {
        lock.withLock { transport }
    }

    public var isConnected: Bool { socket != nil }

    /// 真正向工厂要过几次连接（含失败）。用来核对日志里的「第 N 次连接」。
    public var connectionCount: Int {
        lock.withLock { opened }
    }

    /// 断线后已经记了几次重连。
    public var reconnectsUsed: Int {
        lock.withLock { reconnects }
    }

    /// 建链。已经连着就直接返回成功，不重复建链。
    public func connect(maxAttempts: Int = 5) async -> WiFiConnectReport {
        if isConnected { return WiFiConnectReport(attempts: []) }
        close()
        var attempts: [WiFiConnectAttempt] = []
        let total = max(1, maxAttempts)
        for number in 1...total {
            let started = Date.now
            lock.withLock { opened += 1 }
            let result = await factory.connect(host: host, port: port, tls: tls, timeout: timeout)
            let millis = max(0, Date.now.timeIntervalSince(started) * 1000)
            switch result {
            case .connected(let socket):
                lock.withLock { transport = socket }
                attempts.append(WiFiConnectAttempt(number: number, error: nil, millis: millis))
                return WiFiConnectReport(attempts: attempts)
            case .failed(let reason):
                attempts.append(WiFiConnectAttempt(number: number, error: reason, millis: millis))
                if number < total { try? await Task.sleep(for: .milliseconds(500)) }
            }
        }
        return WiFiConnectReport(attempts: attempts)
    }

    /// 读下一条事件。读到断线就立刻关闭并丢掉旧 socket，保证下一次 `connect()` 真的新建连接。
    public func next() async -> WiFiSocketEvent {
        guard let socket else { return .closed("连接已断开") }
        let event = await socket.next()
        if case .closed = event { close() }
        return event
    }

    public func sendText(_ text: String) { socket?.sendText(text) }

    public func setIdleLimit(_ seconds: Double) { socket?.setIdleLimit(seconds) }

    /// 请求一条文件，偏移来自已经收到的连续片（含落盘断点），不来自上次请求的位置。
    public func request(fileID: UInt32, contiguousSlices: UInt32) {
        sendText(WiFiPullRequest.text(fileID: fileID, contiguousSlices: contiguousSlices))
    }

    /// 关掉并丢掉当前 socket。断线分支和收尾都走这里。
    public func close() {
        let socket = lock.withLock { () -> (any WiFiSocketTransport)? in
            let current = transport
            transport = nil
            return current
        }
        socket?.close()
    }

    /// 开始下一条文件：清零重连预算。重连预算是每条文件各一份，不能跨文件累计。
    public func beginFile() {
        lock.withLock { reconnects = 0 }
    }

    /// 断线后记账：预算内返回 true，并由调用方在下一轮 `connect()` 里真的新建连接。
    public func beginReconnect() -> Bool {
        lock.withLock {
            guard reconnects < Self.maximumReconnects else { return false }
            reconnects += 1
            return true
        }
    }
}

/// 一条文件的 Wi‑Fi 连接会话：把“本文件的重连预算”与建链动作绑在一起。
///
/// 生产路径在文件循环里为每条文件新建一份；测试也用同一个类型连续跑两条文件，
/// 证明上一条文件耗尽预算后，下一条文件仍有完整的两条重连额度。
public final class WiFiFileSession: @unchecked Sendable {
    public enum ReconnectOutcome: Sendable, Equatable {
        /// 预算内，调用方随后 `connect()` 新建连接；number 是本次文件里的第几次。
        case reconnected(number: Int)
        case budgetExhausted
        case checkpointFailed
    }

    public let connection: WiFiConnection

    public init(connection: WiFiConnection) {
        self.connection = connection
        connection.beginFile()
    }

    public var reconnectsUsed: Int { connection.reconnectsUsed }

    /// 断线后：调用方先落检查点，再把结果传进来判断本文件的重连预算。
    /// 顺序由调用点保证——预算耗尽时检查点也已经写过了，下次从最近的连续断点继续。
    @discardableResult
    public func beginReconnect(afterPersisting persisted: Bool) -> ReconnectOutcome {
        guard persisted else { return .checkpointFailed }
        guard connection.beginReconnect() else { return .budgetExhausted }
        return .reconnected(number: connection.reconnectsUsed)
    }
}

/// Wi‑Fi 拉文件的请求文本。偏移按「连续片数 − 3」计算，先核对重叠片内容。
public enum WiFiPullRequest {
    public static func text(fileID: UInt32, contiguousSlices: UInt32) -> String {
        Command.wifiPullText(fileID, offset: CrossChannelPlan(contiguousSlices: contiguousSlices).offsetUnits)
    }
}

/// Wi‑Fi 建链期间 `.waiting` 状态的分类，把“系统拦截本地网络权限”从普通超时里区分出来。
public enum WiFiConnectWaitingState: Sendable, Equatable {
    case none
    case localNetworkDenied
    case waiting(String)

    public static func classify(
        isLocalNetworkDenied: Bool,
        isPOSIXPermissionDenied: Bool = false,
        errorDescription: String? = nil
    ) -> WiFiConnectWaitingState {
        if isLocalNetworkDenied || isPOSIXPermissionDenied {
            return .localNetworkDenied
        }
        if let desc = errorDescription?.trimmingCharacters(in: .whitespacesAndNewlines), !desc.isEmpty {
            if desc.localizedCaseInsensitiveContains("local network") || desc.contains("本地网络") {
                return .localNetworkDenied
            }
            return .waiting(desc)
        }
        return .none
    }

    /// `.localNetworkDenied` 优先级最高，不被后续通用 waiting 覆盖。
    public mutating func record(_ next: WiFiConnectWaitingState) {
        guard self != .localNetworkDenied, next != .none else { return }
        self = next
    }

    public func timeoutReason(
        localNetworkDeniedMessage: String,
        fallbackTimeoutMessage: String
    ) -> String {
        switch self {
        case .localNetworkDenied:
            return localNetworkDeniedMessage
        case .waiting(let detail):
            return "\(fallbackTimeoutMessage)（\(detail)）"
        case .none:
            return fallbackTimeoutMessage
        }
    }
}
