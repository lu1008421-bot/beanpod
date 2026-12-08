import Foundation
import Testing
@testable import BeanKit

@Suite("Wi-Fi 快传可靠性策略")
struct WiFiRecoveryTests {
    @Test("低电量、未知电量、录音中、无接口、无网络身份都被拦截")
    func preflightBlocksUnsafeStarts() {
        func check(recording: Bool = false, battery: Int? = 80, available: Int? = 1_000,
                   interface: Bool = true, known: Bool = true, files: Int = 1) -> WiFiPreflightResult {
            WiFiPreflightPolicy.check(isRecording: recording, batteryPercent: battery,
                                      availableBytes: available,
                                      requiredBytes: 500, hasWiFiInterface: interface,
                                      hasKnownNetwork: known, fileCount: files)
        }
        #expect(check() == .ready)
        #expect(check(recording: true) == .blocked(.recording))
        #expect(check(battery: nil) == .blocked(.batteryUnknown))
        #expect(check(battery: 30) == .blocked(.batteryTooLow(percent: 30)))
        #expect(check(battery: 31) == .ready)
        #expect(check(interface: false) == .blocked(.noWiFiInterface))
        #expect(check(known: false) == .blocked(.networkIdentityUnknown))
        #expect(check(available: nil) == .blocked(.diskSpaceUnknown))
        #expect(check(available: 100) == .blocked(.insufficientDisk(availableBytes: 100, requiredBytes: 500)))
        #expect(check(files: 0) == .blocked(.noFiles))
    }

    @Test("磁盘要求包含片段、候选文件与余量")
    func diskRequirement() {
        #expect(WiFiPreflightPolicy.requiredDiskBytes(forAudioBytes: 10 * 1024 * 1024) == 30 * 1024 * 1024 + 50 * 1024 * 1024)
        #expect(WiFiPreflightPolicy.requiredDiskBytes(forAudioBytes: 0) == 50 * 1024 * 1024)
    }

    @Test("跨通道检查点：设备/文件/协议/体积/时长一致才复用")
    func crossChannelAdoption() {
        let checkpoint = TransferCheckpoint(
            deviceID: "dev", fileID: 42, expectedBytes: 16_000, expectedSlices: 100,
            durationMs: 2_000, createdAt: .now, updatedAt: .now,
            contiguousSlices: 60, contiguousBytes: 9_600, writeMillis: 1, generation: 2
        )
        let remote = CrossChannelRemote(fileID: 42, expectedBytes: 16_000, durationMs: 2_000,
                                        protocolVersion: TransferProtocol.version)
        let plan = try? CrossChannelResume.plan(checkpoint: checkpoint, deviceID: "dev", remote: remote).get()
        #expect(plan?.contiguousSlices == 60)
        #expect(plan?.firstSequence == 57)
        #expect(plan?.offsetUnits == UInt32(57 * 166))

        #expect(CrossChannelResume.plan(checkpoint: checkpoint, deviceID: "other", remote: remote) == .failure(.deviceMismatch))
        #expect(CrossChannelResume.plan(checkpoint: checkpoint, deviceID: "dev",
                                        remote: CrossChannelRemote(fileID: 43, expectedBytes: 16_000, durationMs: 2_000, protocolVersion: 1)) == .failure(.fileMismatch))
        #expect(CrossChannelResume.plan(checkpoint: checkpoint, deviceID: "dev",
                                        remote: CrossChannelRemote(fileID: 42, expectedBytes: 16_000, durationMs: 2_000, protocolVersion: 2)) == .failure(.protocolMismatch))
        #expect(CrossChannelResume.plan(checkpoint: checkpoint, deviceID: "dev",
                                        remote: CrossChannelRemote(fileID: 42, expectedBytes: 20_000, durationMs: 2_000, protocolVersion: 1)) == .failure(.sizeMismatch))
        #expect(CrossChannelResume.plan(checkpoint: checkpoint, deviceID: "dev",
                                        remote: CrossChannelRemote(fileID: 42, expectedBytes: 16_000, durationMs: 4_000, protocolVersion: 1)) == .failure(.durationMismatch))
        #expect(CrossChannelResume.plan(checkpoint: nil, deviceID: "dev", remote: remote) == .failure(.noCheckpoint))
    }

    @Test("空检查点不复用；重叠请求退回 3 片")
    func emptyAndOverlap() {
        let empty = TransferCheckpoint(
            deviceID: "dev", fileID: 42, expectedBytes: 16_000, expectedSlices: 100,
            durationMs: 2_000, createdAt: .now, updatedAt: .now,
            contiguousSlices: 0, contiguousBytes: 0, writeMillis: 1, generation: 1
        )
        let remote = CrossChannelRemote(fileID: 42, expectedBytes: 16_000, durationMs: 2_000,
                                        protocolVersion: TransferProtocol.version)
        #expect(CrossChannelResume.plan(checkpoint: empty, deviceID: "dev", remote: remote) == .failure(.emptyCheckpoint))
        #expect(CrossChannelPlan(contiguousSlices: 1).firstSequence == 0)
        #expect(CrossChannelPlan(contiguousSlices: 2).firstSequence == 0)
        #expect(CrossChannelPlan(contiguousSlices: 3).firstSequence == 0)
        #expect(CrossChannelPlan(contiguousSlices: 10).offsetUnits == 7 * 166)
    }

    @Test("网络恢复必须 SSID/接口一致且网关可达，不只看网关")
    func networkIdentityPolicy() {
        let before = WiFiNetworkIdentity(interface: "en0", ssid: "Home", router: "192.168.1.1")
        #expect(WiFiIdentityPolicy.isSameNetwork(before: before, after: before, gatewayReachable: true))
        #expect(!WiFiIdentityPolicy.isSameNetwork(before: before, after: before, gatewayReachable: false))
        #expect(!WiFiIdentityPolicy.isSameNetwork(
            before: before,
            after: WiFiNetworkIdentity(interface: "en0", ssid: "Other", router: "192.168.1.1"),
            gatewayReachable: true))
        #expect(!WiFiIdentityPolicy.isSameNetwork(
            before: before,
            after: WiFiNetworkIdentity(interface: "en0", ssid: "", router: "192.168.1.1"),
            gatewayReachable: true))
        #expect(!WiFiIdentityPolicy.isSameNetwork(
            before: WiFiNetworkIdentity(interface: "en0", ssid: "Home", router: "192.168.1.1"),
            after: WiFiNetworkIdentity(interface: "en1", ssid: "Home", router: "192.168.1.1"),
            gatewayReachable: true))
        #expect(!WiFiIdentityPolicy.isSameNetwork(
            before: before,
            after: WiFiNetworkIdentity(interface: "en0", ssid: "Home", router: "192.168.1.254"),
            gatewayReachable: true))
        #expect(!WiFiIdentityPolicy.isSameNetwork(
            before: WiFiNetworkIdentity(interface: "en0", ssid: "<redacted>", router: "192.168.3.1"),
            after: WiFiNetworkIdentity(interface: "en0", ssid: "<redacted>", router: "192.168.3.1"),
            gatewayReachable: true))
        #expect(WiFiIdentityPolicy.sanitizedSSID(" Home 5G ") == "Home 5G")
        #expect(WiFiIdentityPolicy.sanitizedSSID("<REDACTED>") == nil)
        #expect(WiFiIdentityPolicy.sanitizedSSID("You are not associated with an AirPort network") == nil)
        #expect(WiFiIdentityPolicy.sanitizedSSID("未关联") == nil)
    }

    @Test("系统报告回退只读取指定接口的当前 Wi‑Fi")
    func systemProfilerSSIDParser() {
        let firmwareLine = "IO80211_driverkit-1585.70 \"IO80211_driverkit-1585.70\" Jul 10 2026 21:59:12"
        let output = """
        Wi-Fi:
              Interfaces:
                en0:
                  Status: Connected
                \(firmwareLine)
                  Current Network Information:
                    Home 5G:
                      PHY Mode: 802.11ax
                  Other Local Wi-Fi Networks:
                    Neighbor:
                      PHY Mode: 802.11ax
                en1:
                  Current Network Information:
                    Wrong Network:
                      PHY Mode: 802.11ax
        """
        #expect(WiFiSSIDParser.systemProfiler(output, interface: "en0") == "Home 5G")
        #expect(WiFiSSIDParser.systemProfiler(output, interface: "en1") == "Wrong Network")
        #expect(WiFiSSIDParser.systemProfiler(output, interface: "en9") == nil)

        let redacted = """
        Wi-Fi:
              Interfaces:
                en0:
                  Current Network Information:
                    <redacted>:
                      PHY Mode: 802.11ax
                  Other Local Wi-Fi Networks:
                    Neighbor:
                      PHY Mode: 802.11ax
        """
        #expect(WiFiSSIDParser.systemProfiler(redacted, interface: "en0") == nil)
    }

    @Test("Wi-Fi 失败后检查点保留，并能从断点继续")
    func wifiFailureKeepsCheckpointForResume() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("wifi-recovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = TransferStore(root: root)
        let device = "dev"
        let fileID: UInt32 = 77
        let slices: UInt32 = 10
        let bytes = (0..<5).flatMap { sequence in [UInt8](repeating: UInt8(sequence), count: Slice.dataSize) }
        _ = try await store.writeCheckpoint(CheckpointUpdate(
            deviceID: device, fileID: fileID,
            expectedBytes: Int(slices) * Slice.dataSize, expectedSlices: slices,
            durationMs: 2_000, createdAt: .now,
            startOffset: 0, contiguousSlices: 5, newBytes: Data(bytes)
        ))

        let stored = try #require(await store.load(deviceID: device, fileID: fileID))
        let remote = CrossChannelRemote(fileID: fileID, expectedBytes: Int(slices) * Slice.dataSize,
                                        durationMs: 2_000, protocolVersion: TransferProtocol.version)
        let plan = try CrossChannelResume.plan(checkpoint: stored.checkpoint, deviceID: device, remote: remote).get()
        #expect(plan.contiguousSlices == 5)

        var resumed = FileTransfer(fileID: fileID, expectedBytes: Int(slices) * Slice.dataSize,
                                   generation: TransferGeneration(connection: 0, task: fileID),
                                   resumingFrom: [UInt8](stored.data))
        #expect(resumed.resumedFromCheckpoint)
        var headPayload = le32(fileID) + le32(slices * 166)
        headPayload += [UInt8](repeating: 1, count: 16)
        headPayload += [UInt8](repeating: 2, count: 46)
        headPayload += [UInt8](repeating: 3, count: 16)
        headPayload += [0]
        var headRaw: [UInt8] = [0x09, 0xFF, 0, 0, 1, 0x1A, 0x07,
                                UInt8((9 + headPayload.count + 1) & 0xFF),
                                UInt8(((9 + headPayload.count + 1) >> 8) & 0xFF)]
        headRaw += headPayload
        headRaw.append(Frame.checksum(headRaw[...]))
        let head = try #require(FileHead(packet: Packet(raw: headRaw)))
        resumed.beginAttempt(resumed.generation)
        #expect(resumed.acceptHead(head, statusCode: 0, keyAvailable: true,
                                   generation: resumed.generation) == .accepted(expectedBytes: Int(slices) * Slice.dataSize))
        for sequence in 5..<slices {
            let plain = [UInt8](repeating: UInt8(sequence), count: Slice.dataSize)
            #expect(resumed.acceptSlice(sequence: sequence, decrypted: plain,
                                        generation: resumed.generation) == .accepted(sequence: sequence))
        }
        #expect(resumed.acceptEnd(fileID: fileID, durationMs: 2_000,
                                  generation: resumed.generation) == .matched)
        #expect(resumed.readiness == .ready(slices: slices))
        #expect(resumed.assembledData.count == Int(slices) * Slice.dataSize)
    }

    @Test("确认文案不再承诺固定一分钟断网")
    func copyHasNoFixedMinutePromise() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for file in ["App/Views.swift", "App/WiFiSync.swift", "App/DashboardView.swift", "App/Localizable.xcstrings"] {
            let text = try String(contentsOf: root.appendingPathComponent(file), encoding: .utf8)
            #expect(!text.contains("大约一分钟上不了网"))
            #expect(!text.contains("这一分钟电脑上不了网"))
        }
    }
}
