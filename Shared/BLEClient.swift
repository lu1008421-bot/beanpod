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
    var onPacket: (Packet) -> Void = { _ in }
    var onLog: (String) -> Void = { _ in }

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
    private func emitPacket(_ packet: Packet) {
        DispatchQueue.main.async { [weak self] in self?.onPacket(packet) }
    }
    private func emitLog(_ text: String) {
        DispatchQueue.main.async { [weak self] in self?.onLog(text) }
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

    private static let lastDeviceKey = "lastDeviceID"
    private static let lastMACKey = "lastDeviceMAC"
    /// 正在等上次那台设备出现：一边扫描，一边按 MAC 认它。
    /// 设备休眠后系统给它的标识可能会变，光靠标识回连会一直等不到。
    private var awaiting = false

    func start() {
        guard central == nil else { return }
        central = CBCentralManager(delegate: self, queue: bleQueue)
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
            emitLog("连接 \(p.name ?? id.uuidString)")
            central.connect(p)
        }
    }

    /// 上次连过的设备，蓝牙就绪后自动回连。
    private func reconnectLast() -> Bool {
        guard UserDefaults.standard.string(forKey: Self.lastMACKey) != nil, central.state == .poweredOn, active == nil else { return false }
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

    var hasRememberedDevice: Bool { UserDefaults.standard.string(forKey: Self.lastMACKey) != nil }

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
        active?.delegate = nil
        active = nil; writeChar = nil; notifyChar = nil
        reassembler.reset()
    }

    // MARK: 发送

    func send(_ frame: Data) {
        bleQueue.async { [self] in
            guard let p = active, let c = writeChar, link == .ready else { return }
            let type: CBCharacteristicWriteType = c.properties.contains(.writeWithoutResponse) ? .withoutResponse : .withResponse
            let mtu = max(20, p.maximumWriteValueLength(for: type))
            emitLog("→ \(describe(frame))")
            var offset = 0
            while offset < frame.count {
                let end = min(offset + mtu, frame.count)
                p.writeValue(frame.subdata(in: (frame.startIndex + offset)..<(frame.startIndex + end)), for: c, type: type)
                offset = end
            }
        }
    }

    /// 公钥和 Wi‑Fi 配置不进日志；其余命令只含编号/偏移，保留十六进制便于排查。
    private func describe(_ frame: Data) -> String {
        let bytes = Array(frame)
        guard bytes.count >= 7 else { return bytes.hex }
        if bytes[5] == 0x2E, bytes[6] == 0x01 { return "2E 01（公钥不记录）" }
        if bytes[5] == 0x1A, bytes[6] == 0x05 { return "1A 05（Wi‑Fi 配置不记录）" }
        return bytes.hex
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
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard let data = characteristic.value, characteristic.uuid == notifyChar?.uuid else { return }
        // 帧重组在 bleQueue 上完成，只把完整帧交给主 actor；逐切片解密在 BeanStore 的专用接收队列上做。
        for packet in reassembler.feed(data) { emitPacket(packet) }
    }

    private func fail(_ why: String) {
        emitLog(why)
        if let p = active { central.cancelPeripheralConnection(p) }
        teardown(); link = .idle
    }
}
