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

    /// 断线后记账：预算内返回 true，并由调用方在下一轮 `connect()` 里真的新建连接。
    public func beginReconnect() -> Bool {
        lock.withLock {
            guard reconnects < Self.maximumReconnects else { return false }
            reconnects += 1
            return true
        }
    }
}

/// Wi‑Fi 拉文件的请求文本。偏移按「连续片数 − 3」计算，先核对重叠片内容。
public enum WiFiPullRequest {
    public static func text(fileID: UInt32, contiguousSlices: UInt32) -> String {
        Command.wifiPullText(fileID, offset: CrossChannelPlan(contiguousSlices: contiguousSlices).offsetUnits)
    }
}
