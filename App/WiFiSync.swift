import BeanKit
import Foundation
import Network

/// Wi‑Fi 快传：让录音豆开一个热点，这台 Mac 连上去，把录音一口气拉下来。
/// 代价是传输期间 Mac 会离开原来的 Wi‑Fi；只在用户点了之后才走这条路，不静默切网。
///
/// 流程（协议见 docs/PROTOCOL.md 第 6 节）：蓝牙发 1A 05 → 录音豆回地址 → 断开蓝牙 →
/// 加入热点 → wss 连接 → 逐条要文件 → FINISH → 核对并回到原来的 Wi‑Fi → 蓝牙连回。
/// Wi‑Fi 与 BLE 共用 Transfers/ 检查点和完整性规则；失败保留断点，让用户选择重试或改用蓝牙。
extension BeanStore {
    /// 现在能用快传去拉的录音：在录音豆里、还没下载、不是正在录的那条。
    var wifiCandidates: [Recording] {
        let open = sessionOpen ? currentDeviceFile : 0
        return recordings.filter {
            $0.onDevice && !$0.downloaded && $0.id != open
                && (!$0.inProgress || $0.id == activeTransferID)
        }
    }

    var canWiFiSync: Bool {
        link == .ready && encryptionReady && wifi == nil && !isSavingTransfer
            && recState == .idle && macRec == .off && !wifiCandidates.isEmpty
    }

    /// 待同步录音的总字节数：>2 MB（约 5 分钟录音）时蓝牙明显吃亏，高亮推荐快传。
    var pendingWiFiBytes: UInt64 {
        UInt64(wifiCandidates.reduce(UInt64(0)) { $0 + UInt64($1.size) })
    }

    /// 值不值得把快传摆到用户面前：切网络有固定开销，时长或体积够大才划算。
    var wifiSyncWorthOffering: Bool {
        canWiFiSync && (wifiCandidates.reduce(0) { $0 + $1.duration } >= 300 || pendingWiFiBytes > 2 * 1024 * 1024)
    }

    /// 给确认框用的两句话：一共多少、两种方式各要多久。预计值不当作承诺。
    var wifiSyncEstimate: String {
        let list = wifiCandidates
        let seconds = list.reduce(0) { $0 + $1.duration }
        let ble = seconds / 3.7, wifi = 40 + seconds / 50
        func about(_ t: Double) -> String { t < 90 ? String(localized: "\(max(1, Int((t / 10).rounded())) * 10) 秒左右") : String(localized: "\(Int((t / 60).rounded())) 分钟左右") }
        return String(localized: "\(list.count) 条录音，一共 \(clock(seconds))。按历史速度估算：蓝牙约 \(about(ble))，Wi‑Fi 快传约 \(about(wifi))；实际取决于设备和网络。")
    }

    func startWiFiSync(ids requested: [UInt32]? = nil) {
        guard wifi == nil else { return }
        guard link == .ready, encryptionReady, !isSavingTransfer else {
            problem = Problem(title: String(localized: "蓝牙还没准备好"), detail: String(localized: "Wi‑Fi 快传需要先通过蓝牙让录音豆开热点，并取到文件密钥。等录音豆连上、当前保存完成后再试。"))
            return
        }
        let list: [Recording]
        if let requested {
            list = requested.compactMap { id in recordings.first { $0.id == id } }
        } else {
            list = wifiCandidates.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        }
        guard !list.isEmpty else {
            problem = Problem(title: String(localized: "没有可快传的录音"), detail: String(localized: "录音豆里没有还没下载的录音，或者列表还没刷新。"))
            return
        }
        let ids = list.map(\.id)
        wifi = WiFiSync(total: ids.count, waiting: ids)
        wifiCancelRequested = false
        Task { await runWiFiSync(ids) }
    }

    /// 用户取消：让正在跑的流程在下一个安全点清理网络、断言并恢复蓝牙。
    func cancelWiFiSync() {
        guard wifi != nil else { return }
        wifiCancelRequested = true
        addLog("[Wi‑Fi 快传] 收到取消请求，准备清理并保留断点")
    }

    private func runWiFiSync(_ ids: [UInt32]) async {
        let started = Date.now
        func note(_ s: String) { addLog("[Wi‑Fi 快传] \(String(format: "%5.1f", Date.now.timeIntervalSince(started)))  \(s)") }
        var stored: [UInt32] = []
        var failure: String?
        var cancelled = false
        var networkChanged = false
        var restored = true

        let preflight = await preflightWiFi(ids, note: note)
        if case .blocked(let block) = preflight {
            wifi = nil
            wifiCancelRequested = false
            problem = Problem(title: String(localized: "现在不能开始 Wi‑Fi 快传"),
                              detail: preflightMessage(block),
                              action: .wifiRetry(ids), secondaryAction: .resumeBLE(ids))
            note("入口检查未通过：\(block)")
            return
        }
        if wifiCancelRequested {
            wifi = nil
            return
        }

        // 先让 BLE 停在检查点，再让录音豆开热点；不能带着正在写的片段切网。
        if await pauseActiveBLEForWiFi() { try? await Task.sleep(for: .milliseconds(1500)) }
        guard link == .ready, encryptionReady else {
            wifi = nil
            wifiCancelRequested = false
            setWiFiTaskStates(ids, state: .retryPaused, reason: "wifiBleLost")
            problem = Problem(title: String(localized: "蓝牙在切换前断开了"),
                              detail: String(localized: "断点已保留。等录音豆连上后可以重试快传，或改用蓝牙继续。"),
                              action: .wifiRetry(ids), secondaryAction: .resumeBLE(ids))
            return
        }
        setWiFiTaskStates(ids, state: .retryPaused, reason: "wifiActive")

        guard let dev = await Self.wifiInterface() else {
            wifi = nil
            wifiCancelRequested = false
            setWiFiTaskStates(ids, state: .retryPaused, reason: "wifiNoInterface")
            problem = Problem(title: String(localized: "没有可用的 Wi‑Fi"), detail: preflightMessage(.noWiFiInterface),
                              action: .wifiRetry(ids), secondaryAction: .resumeBLE(ids))
            return
        }
        let before = await Self.networkIdentity(dev)
        guard !before.ssid.isEmpty else {
            wifi = nil
            wifiCancelRequested = false
            setWiFiTaskStates(ids, state: .retryPaused, reason: "wifiIdentityUnknown")
            problem = Problem(title: String(localized: "无法确认当前 Wi‑Fi"), detail: preflightMessage(.networkIdentityUnknown),
                              action: .wifiRetry(ids), secondaryAction: .resumeBLE(ids))
            return
        }

        let ms = Int(Date.now.timeIntervalSince1970 * 1000)
        let ssid = "WiFi-\(ms)", password = "\(ms)"
        wifiReply = nil
        send(Command.wifiConfig(ssid: ssid, password: password))
        note("开始：\(ids.count) 条，接口 \(dev)，当前网络 \(before.ssid)")
        var waited = 0.0
        while wifiReply == nil, waited < 15, link == .ready, !wifiCancelRequested {
            try? await Task.sleep(for: .milliseconds(100)); waited += 0.1
        }
        guard let r = wifiReply?.raw, r[4] & 0x0F == 1, r.count >= 15 else {
            note("录音豆没有打开 Wi‑Fi：\(wifiReply.map { $0.raw.hex } ?? "没有回包")")
            wifi = nil
            wifiCancelRequested = false
            setWiFiTaskStates(ids, state: .retryPaused, reason: "wifiOpenFailed")
            problem = Problem(title: String(localized: "录音豆没能打开 Wi‑Fi"),
                              detail: String(localized: "断点已保留。可以重试快传，或改用蓝牙继续。"),
                              action: .wifiRetry(ids), secondaryAction: .resumeBLE(ids))
            return
        }
        let ip = "\(r[12]).\(r[11]).\(r[10]).\(r[9])"
        let port = Int(r[13]) | (Int(r[14]) << 8)
        note("录音豆的地址 \(ip):\(port)")
        if wifiCancelRequested {
            wifi = nil
            wifiCancelRequested = false
            setWiFiTaskStates(ids, state: .retryPaused, reason: "wifiCancelled")
            return
        }

        let session = sessionCrypto
        networkChanged = true
        beginTransferActivity()
        dropBLEForWiFi()
        wifi?.phase = .joining
        try? await Task.sleep(for: .seconds(6))

        var joined = false
        for attempt in 1...8 {
            if wifiCancelRequested { break }
            let (code, out) = await Self.run("/usr/sbin/networksetup", ["-setairportnetwork", dev, ssid, password], timeout: 25)
            let text = out.trimmingCharacters(in: .whitespacesAndNewlines)
            note("第 \(attempt) 次加入热点：\(code == 0 && text.isEmpty ? "成功" : "退出码 \(code) \(text)")")
            if code == 0, text.isEmpty { joined = true; break }
            try? await Task.sleep(for: .seconds(3))
        }
        if joined, !wifiCancelRequested {
            for _ in 0..<20 {
                if wifiCancelRequested { break }
                let addr = await Self.run("/usr/sbin/ipconfig", ["getifaddr", dev]).1.trimmingCharacters(in: .whitespacesAndNewlines)
                let gw = await Self.router(dev)
                if !addr.isEmpty, gw != before.router || before.router.isEmpty { break }
                try? await Task.sleep(for: .milliseconds(500))
            }
            if !wifiCancelRequested {
                wifi?.phase = .connecting
                (failure, stored, cancelled) = await pullAll(ids, ip: ip, port: port, session: session, note: note)
            }
        } else if !wifiCancelRequested {
            failure = String(localized: "这台 Mac 没能连上录音豆的 Wi‑Fi")
        } else {
            cancelled = true
        }

        // 统一清理：关热点连接、恢复原网络、更新任务状态、恢复蓝牙、释放断言。
        wifi?.phase = .restoring
        pull = nil
        if networkChanged {
            restored = await restoreWiFi(before: before, dev: dev, note: note)
            _ = await Self.run("/usr/sbin/networksetup", ["-removepreferredwirelessnetwork", dev, ssid])
        }
        wifi?.phase = .closing
        let left = ids.filter { !stored.contains($0) }
        if cancelled {
            setWiFiTaskStates(left, state: .retryPaused, reason: "wifiCancelled", preservingSourceErrors: true)
        } else if !left.isEmpty {
            setWiFiTaskStates(left, state: .retryPaused, reason: "wifiFailed", preservingSourceErrors: true)
        }
        wifi = nil
        wifiCancelRequested = false
        resumeBLEAfterWiFi()
        endTransferActivity()
        let seconds = Int(Date.now.timeIntervalSince(started))
        note("结束：存下 \(stored.count) / \(ids.count) 条，全程 \(seconds) 秒，\(restored ? "已核对并连回原来的 Wi‑Fi" : "没能确认连回原来的 Wi‑Fi")\(failure.map { "，\($0)" } ?? "")")

        if !restored {
            problem = Problem(title: String(localized: "没能确认回到原来的 Wi‑Fi"),
                              detail: String(localized: "请在菜单栏的 Wi‑Fi 图标里手动选一下原来的网络；网络恢复前不要重试快传。") + (stored.isEmpty ? "" : "\n" + String(localized: "已经传回 \(stored.count) 条录音。")))
        } else if cancelled {
            toast("stop.circle", String(localized: "已停止 Wi‑Fi 快传，断点已保留"))
        } else if !left.isEmpty {
            let detail = (failure.map { "\($0)。" } ?? "") + String(localized: "已传回 \(stored.count) 条，剩下 \(left.count) 条的断点已保留。")
            problem = Problem(title: String(localized: "Wi‑Fi 快传没有全部完成"),
                              detail: detail,
                              action: .wifiRetry(left), secondaryAction: .resumeBLE(left))
        } else {
            toast("checkmark.circle.fill", String(localized: "Wi‑Fi 快传完成：\(stored.count) 条，用了 \(seconds) 秒"))
        }

        if settings.autoProcess { stored.forEach { process($0) } }
    }

    // MARK: - 入口检查

    private func preflightWiFi(_ ids: [UInt32], note: (String) -> Void) async -> WiFiPreflightResult {
        let recs = ids.compactMap { id in recordings.first { $0.id == id } }
        let beforeAt = deviceInfoAt
        queryDeviceInfo()
        var waited = 0.0
        while waited < 5 {
            if let at = deviceInfoAt, at != beforeAt { break }
            try? await Task.sleep(for: .milliseconds(100)); waited += 0.1
        }
        guard let info, let at = deviceInfoAt, at != beforeAt else {
            note("入口检查：电量查询没有回包")
            return .blocked(.batteryUnknown)
        }
        let recording = deviceAppearsRecording
        let required = WiFiPreflightPolicy.requiredDiskBytes(
            forAudioBytes: recs.reduce(0) { $0 + max(Int($1.size), Int($1.duration * 8000)) })
        let available = try? dataRoot.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
        let iface = await Self.wifiInterface()
        var identity: WiFiNetworkIdentity?
        if let iface { identity = await Self.networkIdentity(iface) }
        let result = WiFiPreflightPolicy.check(
            isRecording: recording,
            batteryPercent: info.micBattery,
            availableBytes: available.map { Int($0) },
            requiredBytes: required,
            hasWiFiInterface: iface != nil,
            hasKnownNetwork: identity?.ssid.isEmpty == false,
            fileCount: recs.count
        )
        note("入口检查：录音中 \(recording)，电量 \(info.micBattery)%，需要 \(required) 字节，可用 \(available.map(String.init) ?? "未知")")
        return result
    }

    private func preflightMessage(_ block: WiFiPreflightBlock) -> String {
        switch block {
        case .recording:
            String(localized: "录音豆正在录音。请先结束录音，等它把这一条收尾后再快传。")
        case .batteryUnknown:
            String(localized: "没查到录音豆电量。请确认蓝牙连接正常、录音豆不在充电盒里，然后再试。")
        case .batteryTooLow(let percent):
            String(localized: "录音豆电量只有 \(percent)%，低于快传要求的 30%。请先充电，或改用蓝牙下载。")
        case .diskSpaceUnknown:
            String(localized: "读不到磁盘可用空间。为避免传到一半写满，暂时不开始快传；请检查磁盘后重试。")
        case .insufficientDisk(let available, let required):
            String(localized: "磁盘空间不够：预计需要 \(required / 1_048_576) MB，当前可用 \(available / 1_048_576) MB。请先腾出空间。")
        case .noWiFiInterface:
            String(localized: "这台 Mac 没有可用的 Wi‑Fi 接口（或 Wi‑Fi 已关闭）。请打开 Wi‑Fi 后再试。")
        case .networkIdentityUnknown:
            String(localized: "读不到当前 Wi‑Fi 的名称，无法确认传输结束后能回到原来的网络。请先连上一个已知 Wi‑Fi 再试。")
        case .noFiles:
            String(localized: "没有可快传的录音，或者录音列表已经变化。请刷新列表后再试。")
        }
    }

    // MARK: - 传输

    private func pullAll(_ ids: [UInt32], ip: String, port: Int, session: CryptoSession,
                         note: (String) -> Void) async -> (String?, [UInt32], Bool) {
        var stored: [UInt32] = []
        var failure: String?
        var cancelled = false
        let pinger = WiFiPinger(host: ip)
        pinger.start()
        let connection = WiFiConnection(factory: NetworkWiFiSocketFactory(), host: ip, port: port,
                                        tls: true, timeout: 4)
        defer {
            connection.close()
            pinger.stop()
        }
        /// 建链并把每次尝试写进日志；返回失败原因。
        func connect(reconnecting: Bool) async -> String? {
            let report = await connection.connect()
            for attempt in report.attempts {
                note("第 \(attempt.number) 次连接：\(attempt.error ?? "连上了")，用了 \(String(format: "%.1f", attempt.millis / 1000)) 秒")
            }
            if let error = report.error { return error }
            if reconnecting {
                note("第 \(connection.reconnectsUsed) 次重连完成：已新建连接")
            }
            return nil
        }
        if let err = await connect(reconnecting: false) {
            return (String(localized: "连不上录音豆（\(err)）"), stored, false)
        }

        for (n, id) in ids.enumerated() {
            if wifiCancelRequested { cancelled = true; break }
            // 每条文件一份独立的重连预算；上一条文件用尽两次后，这一条仍可再重连两次。
            let file = WiFiFileSession(connection: connection)
            wifi?.phase = .transferring
            wifi?.index = n + 1
            wifi?.waiting = Array(ids[(n + 1)...])
            guard let rec = recordings.first(where: { $0.id == id }) else {
                failure = String(localized: "本地列表里找不到这条录音")
                continue
            }
            let t0 = Date.now
            let device = deviceIdentity
            let remote = CrossChannelRemote(
                fileID: id,
                expectedBytes: rec.size > 0 ? Int(rec.size) : nil,
                durationMs: rec.duration > 0 ? UInt32(rec.duration * 1000) : nil,
                protocolVersion: TransferProtocol.version
            )
            let checkpoint = await transferStore.load(deviceID: device, fileID: id)
            var state: WiFiFileState
            var recovery = "none"
            switch CrossChannelResume.plan(checkpoint: checkpoint?.checkpoint, deviceID: device, remote: remote) {
            case .failure(.noCheckpoint), .failure(.emptyCheckpoint):
                if let checkpoint { note("\(id)：断点为空的连续范围，从头开始（旧片段会在首次写入时覆盖）") }
                state = WiFiFileState(fileID: id, expectedBytes: remote.expectedBytes, stored: nil)
            case .failure(let reason):
                note("\(id)：跨通道断点不可信（\(reason.rawValue)），保留原片段并停止这条")
                failure = String(localized: "这条录音的断点与当前文件不一致（\(reason.rawValue)），为避免混拼已保留原片段。")
                setWiFiTaskStates([id], state: .sourceChanged, reason: "wifiHandoff:\(reason.rawValue)")
                continue
            case .success:
                guard let checkpoint, !checkpoint.data.isEmpty else {
                    failure = String(localized: "断点片段为空，未开始传输")
                    continue
                }
                state = WiFiFileState(fileID: id, expectedBytes: checkpoint.checkpoint.expectedBytes,
                                      stored: checkpoint)
                recovery = "bleCheckpoint"
            }
            setWiFiTaskStates([id], state: .receiving, reason: "wifiActive")
            let expectedGuess = state.transfer.expectedBytes ?? remote.expectedBytes ?? 0
            pull = PullProgress(id: id, received: state.transfer.progressBytes, expected: expectedGuess)
            var lastShown = Date.distantPast
            var done = false
            var skip = false
            var skipState: TransferTaskState = .retryPaused
            var skipReason = "wifiFailed"
            var lastFailure: String?

            attempt: while !done, !skip {
                if wifiCancelRequested { cancelled = true; break }
                // 断线后 WiFiConnection 已经丢掉旧 socket；这里必须重新建链，不能复用已关闭的连接。
                if !connection.isConnected {
                    if let err = await connect(reconnecting: file.reconnectsUsed > 0) {
                        lastFailure = String(localized: "重连不上录音豆（\(err)）")
                        break
                    }
                }
                guard let s = connection.socket else { lastFailure = String(localized: "连接断了"); break }
                var headSeen = false
                var decryptor: FileDecryptor?
                var cut: String?
                var frameBuffer: [UInt8] = []
                let asked = Date.now
                s.setIdleLimit(10)
                // 偏移只从已收下的连续片来；重连后也用它，接着断点传。
                connection.request(fileID: id, contiguousSlices: state.transfer.coverage.contiguousCount)
                receive: while true {
                    if wifiCancelRequested { cancelled = true; break receive }
                    switch await connection.next() {
                    case .text(let t):
                        note("\(id)：收到文本 \(t.prefix(60))")
                    case .closed(let why):
                        cut = why; break receive
                    case .binary(let chunk):
                        frameBuffer.append(contentsOf: chunk)
                        for p in WiFiFrame.split(&frameBuffer) {
                            switch (p.type, p.id) {
                            case (0x1A, 0x07):
                                let code = p.raw.count > 95 ? p.raw[95] : 0xFF
                                let headID = p.raw.count >= 13 ? p.raw.u32le(9) : 0
                                note("\(id)：文件头（等了 \(String(format: "%.1f", Date.now.timeIntervalSince(asked))) 秒），结果码 \(code)，文件编号\(headID == id ? "对得上" : "是 \(headID)")")
                                guard headID == id else { continue }
                                if code == 1 || code == 2 {
                                    skip = true
                                    skipState = code == 1 ? .sourceMissing : .retryPaused
                                    skipReason = "fileHeadRejected:\(code)"
                                    lastFailure = String(localized: "录音豆说这个文件不在了或读不了（\(code)）")
                                    break receive
                                }
                                guard code == 0, let head = FileHead(packet: p) else {
                                    skip = true
                                    skipState = .retryPaused
                                    skipReason = "fileHeadRejected:\(code)"
                                    lastFailure = String(localized: "文件头结果码异常（\(code)）")
                                    break receive
                                }
                                if let expected = state.transfer.expectedBytes, let actual = head.audioBytes,
                                   abs(expected - actual) > Slice.dataSize * 2 {
                                    skip = true
                                    skipState = .sourceChanged
                                    skipReason = "sizeMismatch"
                                    lastFailure = String(localized: "文件长度与断点不一致，已保留原片段")
                                    break receive
                                }
                                let dec = session.fileDecryptor(head: head)
                                switch state.transfer.acceptHead(head, statusCode: code, keyAvailable: dec != nil,
                                                                generation: state.transfer.generation) {
                                case .accepted:
                                    decryptor = dec
                                    headSeen = true
                                case .mismatchedFile, .rejected, .keyNotReady:
                                    skip = true
                                    lastFailure = String(localized: "文件头校验失败")
                                    break receive
                                case .staleGeneration:
                                    break
                                }
                            case (0x1A, 0x08), (0x1A, 0x12):
                                guard headSeen else { continue }
                                for slice in Slice.parse(p) {
                                    let beforeConflicts = state.transfer.coverage.conflictCount
                                    let decryptStart = DispatchTime.now().uptimeNanoseconds
                                    let plain = decryptor?.decrypt(slice.data, sequence: slice.sequence) ?? slice.data
                                    state.decryptMillis += Double(DispatchTime.now().uptimeNanoseconds - decryptStart) / 1_000_000
                                    switch state.transfer.acceptSlice(sequence: slice.sequence, decrypted: plain,
                                                                      generation: state.transfer.generation) {
                                    case .accepted:
                                        if slice.marked { state.marks.insert(slice.sequence) }
                                        if state.firstSliceAt == nil { state.firstSliceAt = .now }
                                    case .conflict:
                                        if state.transfer.coverage.conflictCount > beforeConflicts {
                                            skip = true
                                            skipState = .sourceChanged
                                            skipReason = "overlapMismatch"
                                            lastFailure = String(localized: "重叠片内容与断点不一致，已保留原片段、没有混拼")
                                            break receive
                                        }
                                    case .notReady, .staleGeneration:
                                        break
                                    case .duplicate, .outOfRange:
                                        break
                                    }
                                }
                                let now = Date.now
                                if now.timeIntervalSince(lastShown) > 0.25 {
                                    lastShown = now
                                    pull = PullProgress(id: id, received: state.transfer.progressBytes,
                                                         expected: state.transfer.expectedBytes ?? expectedGuess)
                                }
                                if now.timeIntervalSince(state.lastPersistAt) >= 1 {
                                    if !(await state.persist(store: transferStore, deviceID: device,
                                                             durationMs: remote.durationMs, createdAt: t0)) {
                                        skip = true
                                        lastFailure = String(localized: "检查点写入失败")
                                        break receive
                                    }
                                }
                            case (0x1A, 0x0A):
                                let doneID = p.raw.count >= 18 ? p.raw.u32le(14) : 0
                                guard headSeen, doneID == id else { continue }
                                let endDuration = p.raw.count >= 14 ? p.raw.u32le(10) : 0
                                if let expected = remote.durationMs, expected > 0, endDuration > 0 {
                                    let tolerance = max(1000, Int(Double(expected) * 0.02))
                                    if abs(Int(expected) - Int(endDuration)) > tolerance {
                                        skip = true
                                        skipState = .sourceChanged
                                        skipReason = "durationMismatch"
                                        lastFailure = String(localized: "结束时长与断点不一致，已保留原片段")
                                        break receive
                                    }
                                }
                                switch state.transfer.acceptEnd(fileID: doneID, durationMs: endDuration,
                                                                generation: state.transfer.generation) {
                                case .matched:
                                    if case .ready = state.transfer.readiness {
                                        done = true
                                        s.setIdleLimit(0)
                                        s.sendText(Command.wifiDoneText())
                                        break receive
                                    }
                                    skip = true
                                    lastFailure = String(localized: "设备说传完了，但连续覆盖仍有缺口")
                                    break receive
                                case .mismatched, .unknownFileID, .withoutFileHead:
                                    continue
                                case .staleGeneration:
                                    break
                                }
                            case (0x1A, 0x06):
                                cancelled = true
                                break receive
                            default:
                                break
                            }
                        }
                    }
                }
                if done || skip || cancelled { break attempt }
                // 断线：socket 已被 WiFiConnection 关掉并丢弃。先落检查点（最后 ≤1 秒的数据），
                // 再判断本文件的重连预算；即使预算刚好耗尽，最近的进展也已经在磁盘上。
                let persisted = await state.persist(store: transferStore, deviceID: device,
                                                    durationMs: remote.durationMs, createdAt: t0)
                switch file.beginReconnect(afterPersisting: persisted) {
                case .checkpointFailed:
                    lastFailure = String(localized: "检查点写入失败")
                    break attempt
                case .budgetExhausted:
                    lastFailure = String(localized: "连接反复中断")
                    break attempt
                case .reconnected(let number):
                    recovery = "wifiReconnect"
                    note("\(id)：连接断了（\(cut ?? "未知")），已收 \(state.transfer.progressBytes) 字节，准备第 \(number) 次重连")
                }
            }

            if cancelled {
                _ = await state.persist(store: transferStore, deviceID: device,
                                        durationMs: remote.durationMs, createdAt: t0)
                break
            }
            if skip {
                failure = lastFailure ?? String(localized: "这条录音没有传完")
                setWiFiTaskStates([id], state: skipState, reason: skipReason)
                pull = nil
                continue
            }
            if !done {
                failure = lastFailure ?? String(localized: "连接反复中断")
                setWiFiTaskStates([id], state: .retryPaused, reason: "wifiFailed")
                pull = nil
                continue
            }
            guard case .ready = state.transfer.readiness else {
                failure = String(localized: "连续覆盖不完整，已保留断点")
                setWiFiTaskStates([id], state: .retryPaused, reason: "wifiFailed")
                pull = nil
                continue
            }
            if !(await state.persist(store: transferStore, deviceID: device,
                                     durationMs: remote.durationMs, createdAt: t0)) {
                failure = String(localized: "最后一段检查点写入失败")
                setWiFiTaskStates([id], state: .retryPaused, reason: "wifiFailed")
                pull = nil
                continue
            }

            wifi?.phase = .verifying
            let data = Data(state.transfer.coverage.contiguousData)
            let saved = await storeAudioAsync(id: id, data: data, sliceMarks: state.marks,
                                              processNow: false, expectedDuration: rec.duration)
            let decodeMillis = saved.decodeMillis
            if saved.ok {
                stored.append(id)
                recordSuccessfulTiming("transfer.wifi", started: t0)
            } else {
                failure = String(localized: "录音保存失败，断点已保留")
            }
            addLog(state.diagnostics(id: id, deviceIDHash: device, decodeMillis: decodeMillis,
                                     totalMillis: Date.now.timeIntervalSince(t0) * 1000,
                                     recovery: recovery, outcome: saved.ok ? "completed" : "saveFailed").logLine())
            pull = nil
            try? await Task.sleep(for: .milliseconds(600))
            wifi?.phase = .transferring
        }
        connection.sendText("FINISH")
        try? await Task.sleep(for: .milliseconds(400))
        return (failure, stored, cancelled)
    }

    // MARK: - 网络恢复

    /// 恢复原来的网络：先等系统自己连回；不行才关开 Wi‑Fi。判定必须同时满足
    /// 接口/SSID/网关身份和网关可达，不能只看网关相同。
    private func restoreWiFi(before: WiFiNetworkIdentity, dev: String, note: (String) -> Void) async -> Bool {
        func isBack() async -> Bool {
            let after = await Self.networkIdentity(dev)
            let reachable = await Self.reachable(after.router)
            return WiFiIdentityPolicy.isSameNetwork(before: before, after: after, gatewayReachable: reachable)
        }
        for _ in 0..<14 {
            if await isBack() { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        note("14 秒没确认回到原网络，把 Wi‑Fi 关了再开")
        _ = await Self.run("/usr/sbin/networksetup", ["-setairportpower", dev, "off"])
        try? await Task.sleep(for: .seconds(2))
        _ = await Self.run("/usr/sbin/networksetup", ["-setairportpower", dev, "on"])
        for _ in 0..<40 {
            if await isBack() { return true }
            try? await Task.sleep(for: .seconds(1))
        }
        return false
    }

    // MARK: - 小工具

    nonisolated static func run(_ path: String, _ args: [String], timeout: Double = 15) async -> (Int32, String) {
        await Task.detached {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            let pipe = Pipe()
            p.standardOutput = pipe; p.standardError = pipe
            do { try p.run() } catch { return (-1, error.localizedDescription) }
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
            let out = pipe.fileHandleForReading.readDataToEndOfFile()
            p.waitUntilExit()
            killer.cancel()
            return (p.terminationStatus, String(decoding: out, as: UTF8.self))
        }.value
    }

    /// 返回可用的 Wi‑Fi 接口名；没有硬件、接口关闭或找不到硬件端口时返回 nil。
    nonisolated static func wifiInterface() async -> String? {
        let out = await run("/usr/sbin/networksetup", ["-listallhardwareports"]).1
        let lines = out.components(separatedBy: "\n")
        guard let i = lines.firstIndex(where: { $0.contains("Hardware Port: Wi-Fi") || $0.contains("Hardware Port: AirPort") }),
              i + 1 < lines.count,
              let name = lines[i + 1].components(separatedBy: ": ").last, !name.isEmpty else { return nil }
        let power = await run("/usr/sbin/networksetup", ["-getairportpower", name]).1.lowercased()
        return power.contains("on") ? name : nil
    }

    nonisolated static func router(_ dev: String) async -> String {
        await run("/usr/sbin/ipconfig", ["getoption", dev, "router"]).1.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated static func networkIdentity(_ dev: String) async -> WiFiNetworkIdentity {
        let ssid = await wifiSSID(dev)
        let gw = await router(dev)
        return WiFiNetworkIdentity(interface: dev, ssid: ssid, router: gw)
    }

    nonisolated static func wifiSSID(_ dev: String) async -> String {
        let first = await run("/usr/sbin/networksetup", ["-getairportnetwork", dev]).1
        if let range = first.range(of: "Current Wi-Fi Network: ") ?? first.range(of: "Current AirPort Network: ") {
            let value = first[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            if !value.isEmpty, !value.lowercased().contains("not associated") { return value }
        }
        let summary = await run("/usr/sbin/ipconfig", ["getsummary", dev]).1
        for line in summary.components(separatedBy: "\n") where line.contains("SSID") {
            let parts = line.components(separatedBy: ":")
            if parts.count >= 2 {
                let value = parts.dropFirst().joined(separator: ":").trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return ""
    }

    nonisolated static func reachable(_ router: String) async -> Bool {
        guard !router.isEmpty else { return false }
        return await run("/sbin/ping", ["-c", "1", "-W", "1000", router], timeout: 4).0 == 0
    }
}

// MARK: - 单文件状态

private final class WiFiFileState {
    var transfer: FileTransfer
    var persistedBytes: Int
    var marks: Set<UInt32> = []
    var decryptMillis = 0.0
    var checkpointMillis = 0.0
    var lastPersistAt = Date.distantPast
    var firstSliceAt: Date?
    let startedAt = Date.now

    init(fileID: UInt32, expectedBytes: Int?, stored: StoredTransfer?) {
        let generation = TransferGeneration(connection: 0, task: fileID)
        transfer = FileTransfer(fileID: fileID, expectedBytes: stored?.checkpoint.expectedBytes ?? expectedBytes,
                                generation: generation,
                                resumingFrom: stored.map { [UInt8]($0.data) })
        persistedBytes = stored?.data.count ?? 0
    }

    func persist(store: TransferStore, deviceID: String, durationMs: UInt32?,
                 createdAt: Date) async -> Bool {
        let contiguous = transfer.coverage.contiguousData
        guard contiguous.count > persistedBytes else { return true }
        let update = CheckpointUpdate(
            deviceID: deviceID, fileID: transfer.fileID,
            expectedBytes: transfer.expectedBytes, expectedSlices: transfer.expectedSlices,
            durationMs: durationMs, createdAt: createdAt,
            startOffset: persistedBytes,
            contiguousSlices: transfer.coverage.contiguousCount,
            newBytes: Data(contiguous[persistedBytes...])
        )
        do {
            let checkpoint = try await store.writeCheckpoint(update)
            persistedBytes = contiguous.count
            checkpointMillis += checkpoint.writeMillis
            lastPersistAt = .now
            return true
        } catch {
            lastPersistAt = .now
            return false
        }
    }

    func diagnostics(id: UInt32, deviceIDHash: String, decodeMillis: Double,
                     totalMillis: Double, recovery: String, outcome: String) -> TransferDiagnostics {
        let missing = transfer.expectedSlices.map { $0 > transfer.coverage.contiguousCount ? Int($0 - transfer.coverage.contiguousCount) : 0 } ?? 0
        let receiveMillis = max(0, Date.now.timeIntervalSince(startedAt) * 1000)
        let rate = receiveMillis > 0 ? Double(transfer.progressBytes) / (receiveMillis / 1000) : 0
        return TransferDiagnostics(
            build: BeanStore.buildLabel, sessionID: BeanStore.sessionID,
            deviceIDHash: deviceIDHash, fileID: id,
            expectedBytes: transfer.expectedBytes,
            uniqueAudioBytes: transfer.progressBytes,
            duplicateSlices: transfer.coverage.duplicateCount,
            missingSlices: missing,
            conflictSlices: transfer.coverage.conflictCount,
            rejectedSlices: transfer.coverage.rejectedCount,
            firstPacketWaitMillis: firstSliceAt.map { max(0, $0.timeIntervalSince(startedAt) * 1000) },
            notificationBytesPerSecondPeak: 0,
            notificationBytesPerSecondAverage: 0,
            uniqueAudioBytesPerSecond: rate,
            queueLatencyAverageMillis: 0,
            queueLatencyMaximumMillis: 0,
            decryptMillis: decryptMillis,
            checkpointWriteMillis: checkpointMillis,
            containerDecodeMillis: decodeMillis,
            totalDownloadMillis: totalMillis,
            recoveryReason: recovery,
            outcome: outcome,
            channel: "Wi‑Fi"
        )
    }
}

/// 一条到录音豆热点的 WebSocket。只走 Wi‑Fi 接口、不走系统代理。
nonisolated final class WiFiSocket: WiFiSocketTransport, @unchecked Sendable {
    typealias Event = WiFiSocketEvent

    private var pending: [Event] = []
    private var waiter: CheckedContinuation<Event, Never>?
    private var closedWhy: String?
    private let queue = DispatchQueue(label: "beanpod.wifi-socket")
    private var conn: NWConnection?
    private var lastActivity = Date()
    private var idleLimit: Double = 0
    private var timer: DispatchSourceTimer?
    private var answered = false

    /// 下一条消息。连接断了之后，每次都立刻返回「断了」。
    func next() async -> Event {
        await withCheckedContinuation { (k: CheckedContinuation<Event, Never>) in
            queue.async {
                if !self.pending.isEmpty { k.resume(returning: self.pending.removeFirst()) }
                else if let why = self.closedWhy { k.resume(returning: .closed(why)) }
                else { self.waiter = k }
            }
        }
    }

    /// 只在 queue 上调用。
    private func push(_ event: Event) {
        if case .closed(let why) = event, closedWhy == nil { closedWhy = why }
        if let w = waiter { waiter = nil; w.resume(returning: event) } else { pending.append(event) }
    }

    /// 连上返回 nil，连不上返回原因。
    func connect(host: String, port: Int, tls: Bool, timeout: Double) async -> String? {
        guard let url = URL(string: "\(tls ? "wss" : "ws")://\(host):\(port)/") else { return String(localized: "地址不对") }
        let ws = NWProtocolWebSocket.Options()
        ws.autoReplyPing = true
        ws.maximumMessageSize = 64 * 1024 * 1024
        let params: NWParameters
        if tls {
            // 录音豆的证书是自签的，官方客户端也不校验
            let options = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(options.securityProtocolOptions, { _, _, done in done(true) }, queue)
            params = NWParameters(tls: options)
        } else {
            params = .tcp
        }
        params.defaultProtocolStack.applicationProtocols.insert(ws, at: 0)
        params.requiredInterfaceType = .wifi
        params.preferNoProxies = true
        let c = NWConnection(to: .url(url), using: params)
        return await withCheckedContinuation { (k: CheckedContinuation<String?, Never>) in
            queue.async {
                self.conn = c
                let answer: (String?) -> Void = { r in
                    guard !self.answered else { return }
                    self.answered = true
                    k.resume(returning: r)
                }
                c.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        self.lastActivity = .now
                        answer(nil)
                        self.receive(c)
                    case .failed(let e):
                        answer(e.localizedDescription)
                        self.push(.closed(e.localizedDescription))
                    case .cancelled:
                        answer(String(localized: "已取消"))
                        self.push(.closed("已关闭"))
                    default: break
                    }
                }
                c.start(queue: self.queue)
                self.queue.asyncAfter(deadline: .now() + timeout) { answer(String(localized: "\(Int(timeout)) 秒没连上")) }
            }
        }
    }

    private func receive(_ c: NWConnection) {
        c.receiveMessage { [weak self] data, context, _, error in
            guard let self else { return }
            if let error { self.push(.closed(error.localizedDescription)); return }
            self.lastActivity = .now
            if let meta = context?.protocolMetadata(definition: NWProtocolWebSocket.definition) as? NWProtocolWebSocket.Metadata {
                switch meta.opcode {
                case .text: self.push(.text(String(decoding: data ?? Data(), as: UTF8.self)))
                case .binary: self.push(.binary(data ?? Data()))
                case .close: self.push(.closed("录音豆关了连接")); return
                default: break
                }
            }
            self.receive(c)
        }
    }

    func sendText(_ text: String) {
        queue.async {
            let meta = NWProtocolWebSocket.Metadata(opcode: .text)
            let context = NWConnection.ContentContext(identifier: "text", metadata: [meta])
            self.conn?.send(content: Data(text.utf8), contentContext: context, isComplete: true, completion: .contentProcessed { _ in })
        }
    }

    /// 超过这么多秒没有任何数据，就当连接断了。
    func setIdleLimit(_ seconds: Double) {
        queue.async {
            self.idleLimit = seconds
            self.lastActivity = .now
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 0.5, repeating: 0.5)
            t.setEventHandler {
                if self.idleLimit > 0, Date.now.timeIntervalSince(self.lastActivity) > self.idleLimit {
                    self.lastActivity = .now
                    self.push(.closed("\(Int(self.idleLimit)) 秒没有数据"))
                }
            }
            t.resume()
            self.timer = t
        }
    }

    func close() {
        queue.async {
            self.timer?.cancel(); self.timer = nil
            self.conn?.cancel()
        }
    }
}

/// 生产用的 socket 工厂：每次 connect 都新建一条 NWConnection。
nonisolated struct NetworkWiFiSocketFactory: WiFiSocketFactory {
    func connect(host: String, port: Int, tls: Bool, timeout: TimeInterval) async -> WiFiConnectResult {
        let socket = WiFiSocket()
        if let error = await socket.connect(host: host, port: port, tls: tls, timeout: timeout) {
            socket.close()
            return .failed(error)
        }
        return .connected(socket)
    }
}

/// 给录音豆发保活小包。官方客户端连上热点后每 100 毫秒往它的 32003 端口发一个 UDP 包；
/// 包的内容在官方代码里读不出来，这里按它日志里的「ping / pong」发 ping。
nonisolated final class WiFiPinger: @unchecked Sendable {
    private let queue = DispatchQueue(label: "beanpod.wifi-ping")
    private let conn: NWConnection
    private var timer: DispatchSourceTimer?

    init(host: String) {
        let params = NWParameters.udp
        params.requiredInterfaceType = .wifi
        params.preferNoProxies = true
        conn = NWConnection(host: NWEndpoint.Host(host), port: 32003, using: params)
    }

    func start() {
        conn.start(queue: queue)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 0.1, repeating: 0.1)
        t.setEventHandler { [conn] in conn.send(content: Data("ping".utf8), completion: .idempotent) }
        t.resume()
        queue.async { self.timer = t }
    }

    func stop() {
        queue.async {
            self.timer?.cancel(); self.timer = nil
            self.conn.cancel()
        }
    }
}
