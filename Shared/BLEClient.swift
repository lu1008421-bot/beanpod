import BeanKit
@preconcurrency import CoreBluetooth
import Foundation

struct FoundDevice: Identifiable, Equatable {
    let id: UUID
    var name: String
    var rssi: Int
    var mac: String?
    var bound: Bool
    var isBean: Bool
}

/// 蓝牙这一层只管三件事：找到录音豆、连上它、收发完整的帧。
nonisolated final class BLEClient: NSObject, @unchecked Sendable, @preconcurrency CBCentralManagerDelegate, @preconcurrency CBPeripheralDelegate {
    enum Link: Equatable { case off, unauthorized, idle, scanning, connecting, ready }

    var onLink: (Link) -> Void = { _ in }
    var onFound: ([FoundDevice]) -> Void = { _ in }
    /// 在 bleQueue 上调用。接收管线直接从这里拿帧，不再逐片跳主线程。
    var onPacket: (Packet) -> Void = { _ in }
    var onLog: (String) -> Void = { _ in }
    /// 命脉写入失败/超时；只带错误说明，不带命令载荷。
    var onWriteError: (String) -> Void = { _ in }
    /// 每秒最多一次的 BLE 回调队列原始吞吐。
    var onTelemetry: (BLETelemetry) -> Void = { _ in }
    /// 意外断开的 error domain/code，用于诊断。
    var onDisconnectError: (String?, Int) -> Void = { _, _ in }

    /// 蓝牙状态机、帧重组、切片解析全部在这条串行队列上；只有界面回调跳回主 actor。
    private let bleQueue = DispatchQueue(label: "com.beanpod.ble", qos: .userInitiated)
    /// 只在主 actor 读写，避免 UI 直接碰队列上的 `active`。
    private var mainName: String?

    private(set) var link: Link = .idle {
        didSet { if link != oldValue { emitLink(link, name: active?.name) } }
    }

    // 用 main.async 而不是 Task：BLE 状态机是串行的，界面回调必须严格 FIFO，
    // 否则「传完了」可能抢在前面的切片包之前送达主 actor。
    private func emitLink(_ value: Link, name: String?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.mainName = name
            self.onLink(value)
        }
    }
    private func emitFound(_ devices: [FoundDevice]) {
        DispatchQueue.main.async { [weak self] in self?.onFound(devices) }
    }
    private func emitLog(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.onLog(text) }
    }
    private func emitWriteError(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.onWriteError(text) }
    }
    private var central: CBCentralManager!
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var found: [UUID: FoundDevice] = [:]
    private var active: CBPeripheral?
    private var writeChar: CBCharacteristic?
    private var notifyChar: CBCharacteristic?
    private var reassembler = Reassembler()
    private var wantsScan = false
    private var pendingServices = 0
    private var pendingMAC: String?

    // 命令发送：一次只发一帧，帧内按 MTU 切片；无响应写入看 canSend， 有响应写入逐片等确认。
    private struct ActiveWrite {
        let id: UInt64
        let frame: Data
        var flow: CommandWriteFlow
        let characteristic: CBCharacteristic
        let type: CBCharacteristicWriteType
    }
    private var pendingFrames: [Data] = []
    private var activeWrite: ActiveWrite?
    private var writeSequence: UInt64 = 0
    private var writeTimer: DispatchSourceTimer?

    // BLE 回调队列的原始通知吞吐/队列延迟，按秒聚合。
    private var telemetryTimer: DispatchSourceTimer?
    private var telemetryStart = Date()
    private var telemetryBytes = 0
    private var telemetryCount = 0
    private var telemetryLatencySum = 0.0
    private var telemetryLatencyMax = 0.0

    private static let lastDeviceKey = "lastDeviceID"
    private static let lastMACKey = "lastDeviceMAC"
    /// 正在等上次那台设备出现：一边扫描，一边按 MAC 认它。
    /// 设备休眠后系统给它的标识可能会变，光靠标识回连会一直等不到。
    private var awaiting = false

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: bleQueue)
        startTelemetryTimer()
    }

    var connectedName: String? { mainName }

    // MARK: 扫描

    func scan() {
        bleQueue.async { [self] in
            wantsScan = true
            guard central?.state == .poweredOn, active == nil else { return }
            found.removeAll(); emitFound([])
            central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: false])
            link = .scanning
            // 系统已经连着的设备不会再广播，单独捞一遍
            for p in central.retrieveConnectedPeripherals(withServices: [CBUUID(string: "020CF5DA")]) {
                peripherals[p.identifier] = p
                found[p.identifier] = FoundDevice(id: p.identifier, name: p.name ?? "soundcore Work", rssi: 0, mac: nil, bound: true, isBean: true)
            }
            publishFound()
        }
    }

    func stopScan() {
        bleQueue.async { [self] in
            wantsScan = false
            if central?.isScanning == true { central.stopScan() }
            if link == .scanning { link = .idle }
        }
    }

    private func publishFound() {
        emitFound(found.values.sorted { ($0.isBean ? 1 : 0, $0.rssi) > ($1.isBean ? 1 : 0, $1.rssi) })
    }

    // MARK: 连接

    func connect(_ id: UUID) {
        bleQueue.async { [self] in
            guard let p = peripherals[id] ?? central.retrievePeripherals(withIdentifiers: [id]).first else { return }
            peripherals[id] = p
            if central.isScanning { central.stopScan() }
            wantsScan = false; awaiting = false
            pendingMAC = found[id]?.mac
            active = p
            p.delegate = self
            link = .connecting
            let label = (p.name?.isEmpty == false ? p.name! : String(id.uuidString.prefix(8)))
            emitLog("连接 \(label)")
            central.connect(p)
        }
    }

    /// 上次连过的设备，蓝牙就绪后自动回连。
    private func reconnectLast() -> Bool {
        let defaults = UserDefaults.standard
        guard DeviceIdentity.hasRememberedPeripheral(
            mac: defaults.string(forKey: Self.lastMACKey),
            uuid: defaults.string(forKey: Self.lastDeviceKey)
        ), central.state == .poweredOn, active == nil else { return false }
        awaiting = true
        found.removeAll()
        central.scanForPeripherals(withServices: nil, options: nil)
        link = .connecting
        emitLog("等待上次的设备出现")
        return true
    }

    /// 主动断开之后再把上次那台设备找回来。
    func reconnect() {
        bleQueue.async { [self] in
            if active == nil, central?.state == .poweredOn { _ = reconnectLast() }
        }
    }

    var hasRememberedDevice: Bool {
        let defaults = UserDefaults.standard
        return DeviceIdentity.hasRememberedPeripheral(
            mac: defaults.string(forKey: Self.lastMACKey),
            uuid: defaults.string(forKey: Self.lastDeviceKey)
        )
    }

    /// 稳定设备标识：优先用广播里的 MAC，其次系统给的外设标识。只用于给断点任务分组。
    var stableDeviceKey: String? {
        let d = UserDefaults.standard
        if let mac = d.string(forKey: Self.lastMACKey), !mac.isEmpty { return mac }
        if let id = d.string(forKey: Self.lastDeviceKey), !id.isEmpty { return id }
        return nil
    }

    func disconnect(forget: Bool) {
        bleQueue.async { [self] in
            awaiting = false
            if central?.isScanning == true { central.stopScan() }
            if forget {
                UserDefaults.standard.removeObject(forKey: Self.lastDeviceKey)
                UserDefaults.standard.removeObject(forKey: Self.lastMACKey)
            }
            if let p = active { central.cancelPeripheralConnection(p) }
            teardown()
            link = central?.state == .poweredOn ? .idle : .off
        }
    }

    private func teardown() {
        failActiveWrite(.disconnected, dropQueue: true, report: false)
        pendingFrames.removeAll()
        active?.delegate = nil
        active = nil; writeChar = nil; notifyChar = nil
        reassembler.reset()
    }

    // MARK: 发送

    func send(_ frame: Data) {
        bleQueue.async { [self] in
            pendingFrames.append(frame)
            pumpWrites()
        }
    }

    private func pumpWrites() {
        guard activeWrite == nil, !pendingFrames.isEmpty,
              let p = active, let c = writeChar, link == .ready else { return }
        let frame = pendingFrames.removeFirst()
        let type: CBCharacteristicWriteType = c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
        let mtu = max(20, p.maximumWriteValueLength(for: type))
        writeSequence &+= 1
        activeWrite = ActiveWrite(
            id: writeSequence,
            frame: frame,
            flow: CommandWriteFlow(total: frame.count, mtu: mtu,
                                   mode: type == .withoutResponse ? .withoutResponse : .withResponse),
            characteristic: c,
            type: type
        )
        emitLog("→ \(describe(frame))")
        startWriteTimer()
        advanceWrite()
    }

    private func advanceWrite(budget: Int = 12) {
        guard let p = active, var write = activeWrite else { return }
        let step = write.flow.next(canSend: p.canSendWriteWithoutResponse, now: .now)
        activeWrite = write
        switch step {
        case .write(let offset, let length):
            let start = write.frame.startIndex + offset
            let end = start + length
            let chunk = write.frame.subdata(in: start..<end)
            p.writeValue(chunk, for: write.characteristic, type: write.type)
            guard var updated = activeWrite else { return }
            let after = updated.flow.didWrite(length: length, now: .now)
            activeWrite = updated
            switch after {
            case .finished:
                finishActiveWrite()
            case .failed(let error):
                failActiveWrite(error, dropQueue: true)
            case .waitForAck, .waitForReady:
                break
            case .write:
                // 无响应写入：让出一次 bleQueue，避免一帧很大时长时间占着回调队列。
                if budget > 0 {
                    advanceWrite(budget: budget - 1)
                } else {
                    bleQueue.async { [weak self] in self?.advanceWrite() }
                }
            }
        case .waitForReady, .waitForAck:
            break
        case .finished:
            finishActiveWrite()
        case .failed(let error):
            failActiveWrite(error, dropQueue: true)
        }
    }

    private func finishActiveWrite() {
        stopWriteTimer()
        activeWrite = nil
        pumpWrites()
    }

    private func failActiveWrite(_ error: CommandWriteError, dropQueue: Bool, report: Bool = true) {
        let hadWork = activeWrite != nil
        stopWriteTimer()
        activeWrite = nil
        if dropQueue { pendingFrames.removeAll() }
        if report || hadWork {
            emitWriteError("命令写入失败：\(Self.describe(error))")
        }
    }

    private static func describe(_ error: CommandWriteError) -> String {
        switch error {
        case .timedOut: "等待设备就绪超时"
        case .disconnected: "连接已断开"
        case .peripheral(let message): message
        }
    }

    private func startWriteTimer() {
        guard writeTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in
            guard let self, var write = self.activeWrite else { return }
            if case .failed(let error) = write.flow.tick(now: .now) ?? .finished {
                self.activeWrite = write
                self.failActiveWrite(error, dropQueue: true)
            } else {
                self.activeWrite = write
            }
        }
        writeTimer = timer
        timer.resume()
    }

    private func stopWriteTimer() {
        writeTimer?.setEventHandler {}
        writeTimer?.cancel()
        writeTimer = nil
    }

    /// 公钥和 Wi‑Fi 配置不进日志；其余命令只含编号/偏移，保留十六进制便于排查。
    private func describe(_ frame: Data) -> String {
        let bytes = Array(frame)
        guard bytes.count >= 7 else { return bytes.hex }
        if bytes[5] == 0x2E, bytes[6] == 0x01 { return "2E 01（公钥不记录）" }
        if bytes[5] == 0x1A, bytes[6] == 0x05 { return "1A 05（Wi‑Fi 配置不记录）" }
        return bytes.hex
    }

    // MARK: 通知吞吐

    private func startTelemetryTimer() {
        guard telemetryTimer == nil else { return }
        telemetryStart = .now
        let timer = DispatchSource.makeTimerSource(queue: bleQueue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.emitTelemetryIfNeeded() }
        telemetryTimer = timer
        timer.resume()
    }

    private func recordNotification(bytes: Int, latencyMillis: Double) {
        telemetryBytes += bytes
        telemetryCount += 1
        telemetryLatencySum += latencyMillis
        telemetryLatencyMax = max(telemetryLatencyMax, latencyMillis)
    }

    private func emitTelemetryIfNeeded() {
        let elapsed = Date.now.timeIntervalSince(telemetryStart)
        guard elapsed > 0, telemetryCount > 0 else {
            telemetryStart = .now
            return
        }
        let value = BLETelemetry(
            seconds: elapsed,
            notificationBytes: telemetryBytes,
            notificationCount: telemetryCount,
            averageQueueLatencyMillis: telemetryLatencySum / Double(telemetryCount),
            maximumQueueLatencyMillis: telemetryLatencyMax
        )
        telemetryStart = .now
        telemetryBytes = 0
        telemetryCount = 0
        telemetryLatencySum = 0
        telemetryLatencyMax = 0
        DispatchQueue.main.async { [weak self] in self?.onTelemetry(value) }
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        emitLog("蓝牙状态 \(central.state.rawValue)")
        switch central.state {
        case .poweredOn:
            link = .idle
            if active == nil, !reconnectLast(), wantsScan { scan() }
        case .unauthorized:
            teardown(); link = .unauthorized
        default:
            teardown(); link = .off
        }
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData adv: [String: Any], rssi RSSI: NSNumber) {
        var uuids = (adv[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
        uuids += adv[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? []
        uuids += Array((adv[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] ?? [:]).keys)
        let mfg = [UInt8](adv[CBAdvertisementDataManufacturerDataKey] as? Data ?? Data())
        let name = (adv[CBAdvertisementDataLocalNameKey] as? String) ?? peripheral.name ?? ""

        let byService = uuids.contains { $0.uuidString.uppercased().contains("F5DA") }
        let byMark = mfg.count >= 14 && String(decoding: mfg[8..<14], as: UTF8.self).lowercased() == "soundc"
        let byName = name.lowercased().contains("soundcore")
        let isBean = byService || byMark || byName
        if BeanPodPaths.isQA {
            emitLog("QA 蓝牙广播：录音豆=\(isBean) 服务=\(byService) 厂商标记=\(byMark) 名称=\(byName) RSSI=\(RSSI)")
        }
        guard isBean || !name.isEmpty else { return }

        var device = FoundDevice(id: peripheral.identifier, name: name, rssi: RSSI.intValue, mac: nil, bound: false, isBean: isBean)
        if isBean, mfg.count >= 7 {
            device.mac = mfg[0..<6].map { String(format: "%02X", $0) }.joined(separator: ":")
            device.bound = mfg[6] & 0x80 != 0
        }
        if isBean, name.isEmpty {
            device.name = "soundcore Work" + (device.mac.map { " · " + $0.suffix(5).replacingOccurrences(of: ":", with: "") } ?? "")
        }
        peripherals[peripheral.identifier] = peripheral
        found[peripheral.identifier] = device
        if awaiting {
            let d = UserDefaults.standard
            let sameMAC = device.mac != nil && device.mac == d.string(forKey: Self.lastMACKey)
            if isBean, sameMAC || peripheral.identifier.uuidString == d.string(forKey: Self.lastDeviceKey) {
                connect(peripheral.identifier)
            }
            return
        }
        publishFound()
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        emitLog("已建立连接，查找服务")
        peripheral.discoverServices(nil)
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        emitLog("连接失败：\(error?.localizedDescription ?? "未知原因")")
        teardown(); link = .idle
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        guard peripheral.identifier == active?.identifier else { return }
        emitLog("连接断开" + (error.map { "：\($0.localizedDescription)" } ?? ""))
        if let error {
            let ns = error as NSError
            DispatchQueue.main.async { [weak self] in self?.onDisconnectError(ns.domain, ns.code) }
        }
        let id = peripheral.identifier
        teardown()
        link = .idle
        // 意外断开（走远、放回充电盒）就挂一个不超时的回连，设备回来会自动连上
        _ = id
        if error != nil { _ = reconnectLast() }
    }

    // MARK: CBPeripheralDelegate

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        let services = peripheral.services ?? []
        pendingServices = services.count
        if services.isEmpty { fail("设备没有提供任何服务") }
        services.forEach { peripheral.discoverCharacteristics(nil, for: $0) }
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        for c in service.characteristics ?? [] {
            if c.uuid == CBUUID(string: BLEID.write) { writeChar = c }
            if c.uuid == CBUUID(string: BLEID.notify) { notifyChar = c }
        }
        pendingServices -= 1
        guard pendingServices <= 0 else { return }
        if let notifyChar, writeChar != nil {
            peripheral.setNotifyValue(true, for: notifyChar)
        } else {
            fail("没找到通信通道（7777 / 8888），这可能不是 D3200")
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == notifyChar?.uuid else { return }
        if let error { fail("无法订阅通知：\(error.localizedDescription)"); return }
        guard characteristic.isNotifying, link != .ready else { return }
        UserDefaults.standard.set(peripheral.identifier.uuidString, forKey: Self.lastDeviceKey)
        if let pendingMAC { UserDefaults.standard.set(pendingMAC, forKey: Self.lastMACKey) }
        emitLog("通道就绪")
        link = .ready
        pumpWrites()
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, characteristic.uuid == notifyChar?.uuid else { return }
        let started = DispatchTime.now().uptimeNanoseconds
        // 帧重组仍在 bleQueue；完整帧直接交给接收管线（也是串行队列），不再逐片进主线程。
        for packet in reassembler.feed(data) { onPacket(packet) }
        let latency = Double(DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        recordNotification(bytes: data.count, latencyMillis: latency)
    }

    func peripheralIsReady(toSendWriteWithoutResponse peripheral: CBPeripheral) {
        guard let write = activeWrite, write.flow.mode == .withoutResponse,
              var updated = activeWrite else { return }
        let step = updated.flow.ready(now: .now)
        activeWrite = updated
        switch step {
        case .write, .finished, .failed, .waitForReady, .waitForAck:
            advanceWrite()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic,
                    error: Error?) {
        guard let write = activeWrite, write.characteristic === characteristic else { return }
        let mapped: CommandWriteError? = error.map { .peripheral($0.localizedDescription) }
        guard var updated = activeWrite else { return }
        let step = updated.flow.acknowledge(error: mapped, now: .now)
        activeWrite = updated
        switch step {
        case .failed(let failure):
            failActiveWrite(failure, dropQueue: true)
        case .write:
            advanceWrite()
        case .finished:
            finishActiveWrite()
        case .waitForReady, .waitForAck:
            break
        }
    }

    private func fail(_ why: String) {
        emitLog(why)
        if let p = active { central.cancelPeripheralConnection(p) }
        teardown(); link = .idle
    }
}
