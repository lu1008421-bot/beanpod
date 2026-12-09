import Foundation
import Testing
@testable import BeanKit

// MARK: - 假 socket / 假工厂

private final class FakeSocket: WiFiSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [WiFiSocketEvent]
    private var sent: [String] = []
    private var closes = 0
    private var idleLimits: [Double] = []

    init(_ events: [WiFiSocketEvent]) {
        self.events = events
    }

    func next() async -> WiFiSocketEvent {
        lock.withLock {
            guard !events.isEmpty else { return .closed("脚本用完") }
            return events.removeFirst()
        }
    }

    func sendText(_ text: String) {
        lock.withLock { sent.append(text) }
    }

    func setIdleLimit(_ seconds: Double) {
        lock.withLock { idleLimits.append(seconds) }
    }

    func close() {
        lock.withLock { closes += 1 }
    }

    var sentTexts: [String] {
        lock.withLock { sent }
    }

    var closeCount: Int {
        lock.withLock { closes }
    }
}

private final class FakeFactory: WiFiSocketFactory, @unchecked Sendable {
    private let lock = NSLock()
    private var sockets: [FakeSocket]
    private var made: [FakeSocket] = []
    private var attempts = 0

    init(_ sockets: [FakeSocket]) {
        self.sockets = sockets
    }

    func connect(host: String, port: Int, tls: Bool, timeout: TimeInterval) async -> WiFiConnectResult {
        lock.withLock {
            attempts += 1
            guard !sockets.isEmpty else { return .failed("没有更多假 socket") }
            let socket = sockets.removeFirst()
            made.append(socket)
            return .connected(socket)
        }
    }

    /// 工厂被调用的次数（含失败）。
    var createdCount: Int {
        lock.withLock { attempts }
    }

    var madeSockets: [FakeSocket] {
        lock.withLock { made }
    }
}

// MARK: - 合成帧

private func headPacket(fileID: UInt32, sizeUnits: UInt32) -> Packet {
    var payload = le32(fileID) + le32(sizeUnits)
    payload += [UInt8](repeating: 7, count: 16)
    payload += [UInt8](repeating: 9, count: 46)
    payload += [UInt8](repeating: 3, count: 16)
    payload += [0]
    return Packet(raw: reply(0x1A, 0x07, payload))
}

private func slicePacket(sequence: UInt32, fill: UInt8) -> Packet {
    let payload = le32(sequence) + [0] + [UInt8](repeating: fill, count: Slice.dataSize) + [0]
    return Packet(raw: reply(0x1A, 0x08, payload))
}

private let generation = TransferGeneration(connection: 1, task: 42)

@Suite("Wi-Fi 断线重连")
struct WiFiTransportTests {
    @Test("断线后旧 socket 被关闭并丢弃，下一次 connect 真的新建连接")
    func disconnectDropsSocketAndNextConnectCreatesNewOne() async throws {
        let first = FakeSocket([.binary(Data([1, 2, 3])), .closed("热点断开")])
        let second = FakeSocket([.text("hello")])
        let factory = FakeFactory([first, second])
        let connection = WiFiConnection(factory: factory, host: "10.0.0.1", port: 9_000,
                                        tls: true, timeout: 1)

        let initial = await connection.connect(maxAttempts: 1)
        #expect(initial.connected)
        #expect(factory.createdCount == 1)
        #expect(connection.isConnected)

        if case .binary = await connection.next() {} else { Issue.record("第一条应是数据") }
        // 读到断线的那一刻就要关掉并丢掉旧 socket；否则下一轮会一直读到 .closed。
        if case .closed = await connection.next() {} else { Issue.record("第二条应是断线") }
        #expect(!connection.isConnected)
        #expect(first.closeCount == 1)

        let reconnect = await connection.connect(maxAttempts: 1)
        #expect(reconnect.connected)
        #expect(factory.createdCount == 2)
        #expect(factory.madeSockets.count == 2)
        #expect(factory.madeSockets[1] === second)

        // 已经连着的时候不会再建链。
        _ = await connection.connect(maxAttempts: 1)
        #expect(factory.createdCount == 2)
        connection.close()
    }

    @Test("第一次连接中途断开后，第二条连接从持久断点续传")
    func reconnectResumesFromPersistedCheckpoint() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-transport-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TransferStore(root: root)
        let device = "dev"
        let fileID: UInt32 = 42
        let totalSlices: UInt32 = 20
        let persisted: UInt32 = 10
        let expectedBytes = Int(totalSlices) * Slice.dataSize

        // 上次断线时落盘的 10 片，内容按序号填充，便于逐字节核对。
        let audio = (0..<Int(persisted)).flatMap { sequence in
            [UInt8](repeating: UInt8(sequence), count: Slice.dataSize)
        }
        _ = try await store.writeCheckpoint(CheckpointUpdate(
            deviceID: device, fileID: fileID,
            expectedBytes: expectedBytes, expectedSlices: totalSlices,
            durationMs: 400, createdAt: .now,
            startOffset: 0, contiguousSlices: persisted, newBytes: Data(audio)
        ))
        let stored = try #require(await store.load(deviceID: device, fileID: fileID))

        var transfer = FileTransfer(fileID: fileID, expectedBytes: expectedBytes,
                                    generation: generation,
                                    resumingFrom: [UInt8](stored.data))
        #expect(transfer.resumedFromCheckpoint)
        #expect(transfer.coverage.contiguousCount == persisted)
        transfer.beginAttempt(transfer.generation)
        _ = transfer.acceptHead(FileHead(packet: headPacket(fileID: fileID, sizeUnits: totalSlices * 166))!,
                                statusCode: 0, keyAvailable: true, generation: transfer.generation)

        // 第一条连接：又收了 2 片，然后断线。
        let first = FakeSocket([
            .binary(Data([1])), .closed("Wi-Fi 抖动"),
        ])
        let second = FakeSocket([.text("ok")])
        let factory = FakeFactory([first, second])
        let connection = WiFiConnection(factory: factory, host: "10.0.0.1", port: 9_000,
                                        tls: true, timeout: 1)
        _ = await connection.connect(maxAttempts: 1)
        connection.request(fileID: fileID, contiguousSlices: transfer.coverage.contiguousCount)
        for sequence in persisted..<(persisted + 2) {
            let fill = UInt8(sequence)
            for slice in Slice.parse(slicePacket(sequence: sequence, fill: fill)) {
                #expect(transfer.acceptSlice(sequence: slice.sequence, decrypted: slice.data,
                                             generation: transfer.generation)
                    == .accepted(sequence: sequence))
            }
        }
        // 先消耗数据事件，再读到断线；断线会关掉并丢弃这条 socket。
        _ = await connection.next()
        if case .closed = await connection.next() {} else { Issue.record("第二条应是断线") }
        #expect(!connection.isConnected)
        #expect(transfer.coverage.contiguousCount == 12)

        // 第二条连接：请求偏移必须来自连续覆盖（12 片 → 退回 3 片 = 第 9 片）。
        let report = await connection.connect(maxAttempts: 1)
        #expect(report.connected)
        #expect(factory.createdCount == 2)
        connection.request(fileID: fileID, contiguousSlices: transfer.coverage.contiguousCount)
        let expectedOffset = UInt32(9 * 166)
        #expect(second.sentTexts.last == Command.wifiPullText(fileID, offset: expectedOffset))

        // 设备按重叠偏移重发第 9 片起的内容：重叠片是 duplicate，其余推进到收齐。
        for sequence in 9..<totalSlices {
            let fill = UInt8(sequence)
            for slice in Slice.parse(slicePacket(sequence: sequence, fill: fill)) {
                let acceptance = transfer.acceptSlice(sequence: slice.sequence, decrypted: slice.data,
                                                      generation: transfer.generation)
                if sequence < 12 {
                    #expect(acceptance == .duplicate(sequence: sequence))
                } else {
                    #expect(acceptance == .accepted(sequence: sequence))
                }
            }
        }
        #expect(transfer.acceptEnd(fileID: fileID, durationMs: 400,
                                   generation: transfer.generation) == .matched)
        #expect(transfer.readiness == .ready(slices: totalSlices))

        // 前 10 片仍是最初落盘的内容，没有因为重连被覆盖。
        #expect(Array(transfer.coverage.contiguousData.prefix(audio.count)) == audio)
        connection.close()
    }

    @Test("一个文件最多重连两次，预算用尽后停下")
    func reconnectBudgetIsBounded() {
        let connection = WiFiConnection(factory: FakeFactory([]), host: "h", port: 1, tls: true, timeout: 1)
        #expect(connection.beginReconnect())
        #expect(connection.beginReconnect())
        #expect(!connection.beginReconnect())
        #expect(connection.reconnectsUsed == WiFiConnection.maximumReconnects)
    }

    @Test("前一条文件耗尽重连预算后，下一条文件仍有完整预算并续传")
    func reconnectBudgetIsPerFile() async throws {
        // 文件 A：初连 + 两次重连，三条连接都立刻断开。
        let a1 = FakeSocket([.closed("热点断开")])
        let a2 = FakeSocket([.closed("热点断开")])
        let a3 = FakeSocket([.closed("热点断开")])
        // 文件 B：初连、第一次重连各收两片后断开，第二次重连收完剩余片段。
        let b1 = FakeSocket([.binary(Data([1])), .closed("Wi-Fi 抖动")])
        let b2 = FakeSocket([.binary(Data([2])), .closed("Wi-Fi 抖动")])
        let b3 = FakeSocket([.text("ok")])
        let factory = FakeFactory([a1, a2, a3, b1, b2, b3])
        let connection = WiFiConnection(factory: factory, host: "10.0.0.1", port: 9_000,
                                        tls: true, timeout: 1)

        // ---- 文件 A：把这一条文件的两条重连额度用光 ----
        let fileA = WiFiFileSession(connection: connection)
        let aInitial = await connection.connect(maxAttempts: 1)
        #expect(aInitial.connected)
        for number in 1...2 {
            if case .closed = await connection.next() {} else { Issue.record("文件 A 应读到断线") }
            let outcome = fileA.beginReconnect(afterPersisting: true)
            #expect(outcome == .reconnected(number: number))
            let report = await connection.connect(maxAttempts: 1)
            #expect(report.connected)
        }
        if case .closed = await connection.next() {} else { Issue.record("文件 A 应读到断线") }
        let exhausted = fileA.beginReconnect(afterPersisting: true)
        #expect(exhausted == .budgetExhausted)
        #expect(!connection.isConnected)
        #expect(factory.createdCount == 3)

        // ---- 文件 B：同一个连接对象，预算必须从 0 重新开始 ----
        let fileB = WiFiFileSession(connection: connection)
        #expect(connection.reconnectsUsed == 0)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-per-file-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TransferStore(root: root)
        let device = "dev"
        let fileID: UInt32 = 43
        let totalSlices: UInt32 = 20
        let persisted: UInt32 = 10
        let expectedBytes = Int(totalSlices) * Slice.dataSize
        let audio = (0..<Int(persisted)).flatMap { sequence in
            [UInt8](repeating: UInt8(sequence), count: Slice.dataSize)
        }
        _ = try await store.writeCheckpoint(CheckpointUpdate(
            deviceID: device, fileID: fileID,
            expectedBytes: expectedBytes, expectedSlices: totalSlices,
            durationMs: 400, createdAt: .now,
            startOffset: 0, contiguousSlices: persisted, newBytes: Data(audio)
        ))
        let stored = try #require(await store.load(deviceID: device, fileID: fileID))
        var transfer = FileTransfer(fileID: fileID, expectedBytes: expectedBytes,
                                    generation: generation,
                                    resumingFrom: [UInt8](stored.data))
        transfer.beginAttempt(transfer.generation)
        _ = transfer.acceptHead(FileHead(packet: headPacket(fileID: fileID, sizeUnits: totalSlices * 166))!,
                                statusCode: 0, keyAvailable: true, generation: transfer.generation)
        #expect(transfer.coverage.contiguousCount == persisted)

        /// 断线时把新增连续片段真正写进检查点，模拟生产路径的 `state.persist`。
        func persist(from slices: Int) async -> Bool {
            let contiguous = transfer.coverage.contiguousData
            let offset = slices * Slice.dataSize
            guard contiguous.count > offset else { return true }
            let update = CheckpointUpdate(
                deviceID: device, fileID: fileID,
                expectedBytes: expectedBytes, expectedSlices: totalSlices,
                durationMs: 400, createdAt: .now,
                startOffset: offset, contiguousSlices: transfer.coverage.contiguousCount,
                newBytes: Data(contiguous[offset...])
            )
            return (try? await store.writeCheckpoint(update)) != nil
        }

        let bInitial = await connection.connect(maxAttempts: 1)
        #expect(bInitial.connected)
        connection.request(fileID: fileID, contiguousSlices: transfer.coverage.contiguousCount)
        #expect(b1.sentTexts.last == Command.wifiPullText(fileID, offset: UInt32(7 * 166)))
        for sequence in persisted..<(persisted + 2) {
            for slice in Slice.parse(slicePacket(sequence: sequence, fill: UInt8(sequence))) {
                #expect(transfer.acceptSlice(sequence: slice.sequence, decrypted: slice.data,
                                             generation: transfer.generation) == .accepted(sequence: sequence))
            }
        }
        _ = await connection.next()
        if case .closed = await connection.next() {} else { Issue.record("文件 B 第一次断线") }
        #expect(transfer.coverage.contiguousCount == 12)

        let firstPersisted = await persist(from: 10)
        let firstReconnect = fileB.beginReconnect(afterPersisting: firstPersisted)
        #expect(firstReconnect == .reconnected(number: 1))
        #expect((await connection.connect(maxAttempts: 1)).connected)
        connection.request(fileID: fileID, contiguousSlices: transfer.coverage.contiguousCount)
        #expect(b2.sentTexts.last == Command.wifiPullText(fileID, offset: UInt32(9 * 166)))

        for sequence in UInt32(12)..<UInt32(14) {
            for slice in Slice.parse(slicePacket(sequence: sequence, fill: UInt8(sequence))) {
                #expect(transfer.acceptSlice(sequence: slice.sequence, decrypted: slice.data,
                                             generation: transfer.generation) == .accepted(sequence: sequence))
            }
        }
        _ = await connection.next()
        if case .closed = await connection.next() {} else { Issue.record("文件 B 第二次断线") }
        #expect(transfer.coverage.contiguousCount == 14)

        let secondPersisted = await persist(from: 12)
        let secondReconnect = fileB.beginReconnect(afterPersisting: secondPersisted)
        #expect(secondReconnect == .reconnected(number: 2))
        #expect((await connection.connect(maxAttempts: 1)).connected)
        connection.request(fileID: fileID, contiguousSlices: transfer.coverage.contiguousCount)
        #expect(b3.sentTexts.last == Command.wifiPullText(fileID, offset: UInt32(11 * 166)))

        // 设备按重叠偏移重发第 9 片起的内容：9–13 为 duplicate，14–19 推进到收齐。
        for sequence in 9..<totalSlices {
            for slice in Slice.parse(slicePacket(sequence: sequence, fill: UInt8(sequence))) {
                let acceptance = transfer.acceptSlice(sequence: slice.sequence, decrypted: slice.data,
                                                      generation: transfer.generation)
                if sequence < 14 {
                    #expect(acceptance == .duplicate(sequence: sequence))
                } else {
                    #expect(acceptance == .accepted(sequence: sequence))
                }
            }
        }
        #expect(transfer.acceptEnd(fileID: fileID, durationMs: 400,
                                   generation: transfer.generation) == .matched)
        #expect(transfer.readiness == .ready(slices: totalSlices))
        #expect(Array(transfer.coverage.contiguousData.prefix(audio.count)) == audio)
        #expect(connection.reconnectsUsed == 2)
        #expect(factory.createdCount == 6)
        connection.close()
    }

    @Test("预算耗尽前和用户取消时均先落盘最近连续片段，磁盘断点完整可恢复")
    func budgetExhaustionAndCancelStillPersistLatestContiguousBytes() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-persist-cancel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TransferStore(root: root)
        let device = "dev-wifi"
        let fileID: UInt32 = 88
        let totalSlices: UInt32 = 12
        let expectedBytes = Int(totalSlices) * Slice.dataSize

        var transfer = FileTransfer(fileID: fileID, expectedBytes: expectedBytes, generation: generation)
        transfer.beginAttempt(generation)
        _ = transfer.acceptHead(FileHead(packet: headPacket(fileID: fileID, sizeUnits: totalSlices * 166))!,
                                statusCode: 0, keyAvailable: true, generation: generation)

        var persistedBytes = 0
        func persistLatest() async -> Bool {
            let contiguous = transfer.coverage.contiguousData
            guard contiguous.count > persistedBytes else { return true }
            let update = CheckpointUpdate(
                deviceID: device, fileID: fileID,
                expectedBytes: expectedBytes, expectedSlices: totalSlices,
                durationMs: 240, createdAt: .now,
                startOffset: persistedBytes, contiguousSlices: transfer.coverage.contiguousCount,
                newBytes: Data(contiguous[persistedBytes...])
            )
            guard (try? await store.writeCheckpoint(update)) != nil else { return false }
            persistedBytes = contiguous.count
            return true
        }

        let s1 = FakeSocket([.binary(Data([1])), .closed("cut-1")])
        let s2 = FakeSocket([.binary(Data([2])), .closed("cut-2")])
        let s3 = FakeSocket([.binary(Data([3])), .closed("cut-3")])
        let factory = FakeFactory([s1, s2, s3])
        let connection = WiFiConnection(factory: factory, host: "10.0.0.1", port: 9_000, tls: true, timeout: 1)
        let file = WiFiFileSession(connection: connection)

        func receiveSlices(_ range: Range<UInt32>) {
            for seq in range {
                for slice in Slice.parse(slicePacket(sequence: seq, fill: UInt8(0x20 + seq))) {
                    #expect(transfer.acceptSlice(sequence: slice.sequence, decrypted: slice.data,
                                                 generation: transfer.generation) == .accepted(sequence: seq))
                }
            }
        }

        // 第 1–3 次连接各收 2 片并在断线后先落盘、再判预算。
        #expect((await connection.connect(maxAttempts: 1)).connected)
        receiveSlices(0..<2)
        _ = await connection.next()
        _ = await connection.next()
        #expect(file.beginReconnect(afterPersisting: await persistLatest()) == .reconnected(number: 1))

        #expect((await connection.connect(maxAttempts: 1)).connected)
        receiveSlices(2..<4)
        _ = await connection.next()
        _ = await connection.next()
        #expect(file.beginReconnect(afterPersisting: await persistLatest()) == .reconnected(number: 2))

        #expect((await connection.connect(maxAttempts: 1)).connected)
        receiveSlices(4..<6)
        _ = await connection.next()
        _ = await connection.next()
        // 第 3 次断线预算耗尽，但最后 2 片（4..<6）必须已写入磁盘。
        #expect(file.beginReconnect(afterPersisting: await persistLatest()) == .budgetExhausted)
        let afterExhausted = try #require(await store.load(deviceID: device, fileID: fileID))
        #expect(afterExhausted.checkpoint.contiguousSlices == 6)

        // 用户手动重试/再续收 2 片（6..<8）后主动取消，取消前同样先落盘。
        receiveSlices(6..<8)
        #expect(await persistLatest())
        let afterCancel = try #require(await store.load(deviceID: device, fileID: fileID))
        #expect(afterCancel.checkpoint.contiguousSlices == 8)
        let expected = (0..<8).flatMap { [UInt8](repeating: UInt8(0x20 + $0), count: Slice.dataSize) }
        #expect(Array(afterCancel.data) == expected)
    }

    @Test("Wi-Fi 取消前落盘且收尾保护源文件异常状态，标记只收 accepted 切片")
    func wifiSyncFlushesCheckpointOnCancelAndPreservesSourceState() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let wifiSync = try String(contentsOf: root.appendingPathComponent("App/WiFiSync.swift"), encoding: .utf8)
        let beanStore = try String(contentsOf: root.appendingPathComponent("Shared/BeanStore.swift"), encoding: .utf8)

        #expect(wifiSync.contains("preservingSourceErrors: true"))
        #expect(wifiSync.contains("skipState = code == 1 ? .sourceMissing : .retryPaused"))
        #expect(wifiSync.contains("skipReason = \"overlapMismatch\""))
        #expect(wifiSync.contains("if cancelled {\n                _ = await state.persist("))
        #expect(beanStore.contains("preservingSourceErrors: Bool = false"))

        // 只在 accepted 分支写入标记。
        let acceptedSliceRange = try #require(wifiSync.range(of: "case .accepted:\n                                        if slice.marked { state.recordMark(slice.sequence) }"))
        #expect(!acceptedSliceRange.isEmpty)

        // sourceMissing / sourceChanged 不被自动恢复重启。
        let missing = TransferTaskRecord(deviceID: "d", fileID: 1, expectedBytes: 1600, durationMs: 200,
                                         createdAt: .now, queueIndex: 1, state: .sourceMissing, reason: "fileHeadRejected:1")
        let changed = TransferTaskRecord(deviceID: "d", fileID: 2, expectedBytes: 1600, durationMs: 200,
                                         createdAt: .now, queueIndex: 2, state: .sourceChanged, reason: "overlapMismatch")
        #expect(!missing.isResumable && !changed.isResumable)
    }

    @Test("waiting 状态识别本地网络拒绝，且高优先级不被后续通用 waiting 覆盖")
    func waitingStateClassifiesLocalNetworkDenialAndPreservesPriority() {
        #expect(WiFiConnectWaitingState.classify(isLocalNetworkDenied: true) == .localNetworkDenied)
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: true,
            errorDescription: "Network is down"
        ) == .localNetworkDenied)
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: false,
            isPOSIXPermissionDenied: true
        ) == .localNetworkDenied)
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: false,
            isPOSIXPermissionDenied: true,
            errorDescription: "Operation not permitted"
        ) == .localNetworkDenied)
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: false,
            errorDescription: "Local Network permission denied"
        ) == .localNetworkDenied)
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: false,
            errorDescription: "未允许访问本地网络"
        ) == .localNetworkDenied)
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: false,
            errorDescription: "  Network is down  "
        ) == .waiting("Network is down"))
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: false,
            errorDescription: "   \n "
        ) == .none)
        #expect(WiFiConnectWaitingState.classify(
            isLocalNetworkDenied: false,
            errorDescription: nil
        ) == .none)

        var state: WiFiConnectWaitingState = .none
        state.record(.waiting("DNS lookup"))
        #expect(state == .waiting("DNS lookup"))
        state.record(.none)
        #expect(state == .waiting("DNS lookup"))
        state.record(.waiting("Network is unreachable"))
        #expect(state == .waiting("Network is unreachable"))
        state.record(.localNetworkDenied)
        #expect(state == .localNetworkDenied)
        state.record(.waiting("Connection timed out"))
        #expect(state == .localNetworkDenied)
        state.record(.none)
        #expect(state == .localNetworkDenied)

        let deniedMessage = "系统未允许访问本地网络，请在「系统设置 → 隐私与安全性 → 本地网络」中允许「豆仓」"
        let fallbackMessage = "4 秒没连上"
        #expect(WiFiConnectWaitingState.localNetworkDenied.timeoutReason(
            localNetworkDeniedMessage: deniedMessage,
            fallbackTimeoutMessage: fallbackMessage
        ) == deniedMessage)
        #expect(WiFiConnectWaitingState.waiting("Network is down").timeoutReason(
            localNetworkDeniedMessage: deniedMessage,
            fallbackTimeoutMessage: fallbackMessage
        ) == "4 秒没连上（Network is down）")
        #expect(WiFiConnectWaitingState.none.timeoutReason(
            localNetworkDeniedMessage: deniedMessage,
            fallbackTimeoutMessage: fallbackMessage
        ) == fallbackMessage)
    }

    @Test("WiFiSocket 监听 pathUpdateHandler 与 .waiting 本地网络拒绝，且包含中英文提示词条")
    func wifiSocketHandlesWaitingLocalNetworkDenial() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let wifiSync = try String(contentsOf: root.appendingPathComponent("App/WiFiSync.swift"), encoding: .utf8)
        let xcstringsURL = root.appendingPathComponent("App/Localizable.xcstrings")
        let xcstrings = try String(contentsOf: xcstringsURL, encoding: .utf8)

        #expect(wifiSync.contains("pathUpdateHandler"))
        #expect(wifiSync.contains("case .waiting(let e):"))
        #expect(wifiSync.contains(".localNetworkDenied"))
        #expect(wifiSync.contains("waitingState.timeoutReason"))
        #expect(!wifiSync.contains("当前网络 \\(before.ssid)"))
        #expect(wifiSync.contains("DeviceIdentity.hash(before.ssid)"))

        let zh = "系统未允许访问本地网络，请在「系统设置 → 隐私与安全性 → 本地网络」中允许「豆仓」"
        let en = "macOS blocked local network access. Allow BeanPod in System Settings → Privacy & Security → Local Network."
        #expect(wifiSync.contains(zh))
        #expect(xcstrings.contains(zh))
        #expect(xcstrings.contains(en))

        let data = try Data(contentsOf: xcstringsURL)
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let strings = try #require(json["strings"] as? [String: Any])
        let entry = try #require(strings[zh] as? [String: Any])
        let localizations = try #require(entry["localizations"] as? [String: Any])
        let enEntry = try #require(localizations["en"] as? [String: Any])
        let stringUnit = try #require(enEntry["stringUnit"] as? [String: Any])
        #expect(stringUnit["state"] as? String == "translated")
        #expect(stringUnit["value"] as? String == en)
    }
}
