import SwiftUI

/// 一条可展示的任务。只从下载、导入、处理阶段这些现有状态派生，
/// 不另存一份任务真相；失败历史单独记在 BeanStore.taskFailures。
struct ActiveTask: Identifiable, Equatable {
    enum Kind: String {
        case bluetooth, wifi, link, fileImport, processing, video

        var icon: String {
            switch self {
            case .bluetooth: "dot.radiowaves.left.and.right"
            case .wifi: "wifi"
            case .link: "link"
            case .fileImport: "square.and.arrow.down"
            case .processing: "sparkles"
            case .video: "play.rectangle"
            }
        }
        var name: String {
            switch self {
            case .bluetooth: String(localized: "蓝牙下载")
            case .wifi: String(localized: "Wi‑Fi 快传")
            case .link: String(localized: "链接导入")
            case .fileImport: String(localized: "本地导入")
            case .processing: String(localized: "转写整理")
            case .video: String(localized: "下载画面")
            }
        }
    }

    enum Status: Equatable {
        case waiting, running, failed, cancelled, done
    }

    var id: String
    var kind: Kind
    var title: String
    var phase: String
    var detail: String?
    var fraction: Double?
    var recordingID: UInt32?
    var isMaterial = false
    var status: Status = .running
    var canCancel = false
    var canRetry = false
    var failureMessage: String?
    var linkURL: String?
    var linkJobID: UUID?
    var fileURL: URL?
    var waitingSince: Date?
}

extension BeanStore {
    /// 正在等待、进行中的任务。顺序：正在跑的在前，其余按类型稳定排列。
    var activeTasks: [ActiveTask] {
        var out: [ActiveTask] = []

        if let pull, let rec = recordings.first(where: { $0.id == pull.id }) {
            let isWiFi = wifi != nil
            let percent = Int(pull.fraction * 100)
            let phase = isWiFi ? String(localized: "Wi‑Fi 下载 \(percent)%") : String(localized: "蓝牙下载 \(percent)%")
            out.append(ActiveTask(id: "download-\(rec.id)", kind: isWiFi ? .wifi : .bluetooth,
                                  title: rec.displayTitle, phase: phase,
                                  fraction: pull.fraction, recordingID: rec.id,
                                  isMaterial: rec.isMaterial, status: .running, canCancel: !isWiFi))
        }
        for id in queue where id != pull?.id {
            guard let rec = recordings.first(where: { $0.id == id }) else { continue }
            out.append(ActiveTask(id: "bleq-\(id)", kind: .bluetooth, title: rec.displayTitle,
                                  phase: String(localized: "排队等下载"), recordingID: id,
                                  isMaterial: rec.isMaterial, status: .waiting, canCancel: true,
                                  waitingSince: .now))
        }
        if let w = wifi {
            out.append(ActiveTask(id: "wifi", kind: .wifi,
                                  title: String(localized: "Wi‑Fi 快传 \(w.total) 条录音"),
                                  phase: w.text,
                                  status: .running, waitingSince: w.started))
        }
        for job in linkJobs {
            out.append(ActiveTask(id: "link-\(job.id)", kind: .link,
                                  title: job.title ?? job.url, phase: job.phase,
                                  fraction: job.progress, status: job.working ? .running : .waiting,
                                  canCancel: !job.working,
                                  linkURL: job.url, linkJobID: job.id, waitingSince: job.started))
        }
        for job in importJobs {
            out.append(ActiveTask(id: "import-\(job.id)", kind: .fileImport, title: job.name,
                                  phase: job.phase, fraction: job.progress,
                                  status: .running, fileURL: job.url, waitingSince: job.started))
        }
        for id in stages.keys.sorted() {
            guard let stage = stages[id], let rec = recordings.first(where: { $0.id == id }) else { continue }
            out.append(ActiveTask(id: "stage-\(id)", kind: .processing, title: rec.displayTitle,
                                  phase: stage.label, fraction: stage.progressValue,
                                  recordingID: id, isMaterial: rec.isMaterial,
                                  status: stage == .queued ? .waiting : .running, waitingSince: stageSince[id]))
        }
        for id in videoWorking.sorted() {
            guard let rec = recordings.first(where: { $0.id == id }) else { continue }
            out.append(ActiveTask(id: "video-\(id)", kind: .video, title: rec.displayTitle,
                                  phase: String(localized: "下载画面（最高 720p）"),
                                  recordingID: id, isMaterial: rec.isMaterial, status: .running))
        }
        return out
    }
}

extension BeanStore.Stage {
    var label: String {
        switch self {
        case .queued: String(localized: "排队中")
        case .diarizing(let f): String(localized: "声纹分人 \(Int(f * 100))%")
        case .transcribing(let f): f.map { String(localized: "转写 \(Int($0 * 100))%") } ?? String(localized: "转写中")
        case .analyzing(let f): f.map { String(localized: "整理纪要 \(Int($0 * 100))%") } ?? String(localized: "整理纪要")
        case .polishing(let f): String(localized: "润色文字稿 \(Int(f * 100))%")
        case .extractingPeople: String(localized: "整理人物")
        }
    }
}

/// 侧栏底部那条任务入口：一个任务就直接定位，多个任务进清单。
struct TaskSummaryChip: View {
    @Environment(BeanStore.self) private var store
    @Environment(Navigator.self) private var nav

    private var tasks: [ActiveTask] { store.activeTasks + nav.qaMockTasks }

    var body: some View {
        let list = tasks
        if !list.isEmpty || !store.taskFailures.isEmpty {
            Button {
                if store.taskFailures.isEmpty, list.count == 1, let t = list.first, let id = t.recordingID {
                    nav.openTaskRecording(id)
                } else {
                    nav.taskCenterOpen = true
                }
            } label: {
                HStack(spacing: 8) {
                    if let first = list.first {
                        ProgressView(value: first.fraction).progressViewStyle(.linear).frame(width: 64)
                            .accessibilityHidden(true)
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 12)).foregroundStyle(Theme.accent)
                            .accessibilityHidden(true)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(summary(list))
                            .font(.system(size: 11, weight: .semibold)).foregroundStyle(Theme.warm800)
                            .lineLimit(1)
                        Text(detail(list))
                            .font(.system(size: 10)).foregroundStyle(Theme.warm500).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.warm400)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Theme.warm100.opacity(0.8), in: .rect(cornerRadius: Theme.Radius.card))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.bottom, 10)
            .help(list.count > 1 ? "查看全部任务" : "定位到这条任务")
            .accessibilityLabel(accessibility(list))
        }
    }

    private func summary(_ list: [ActiveTask]) -> String {
        if list.count > 1 { return String(localized: "\(list.count) 个任务进行中") }
        if let first = list.first { return first.phase }
        return String(localized: "\(store.taskFailures.count) 条任务失败")
    }

    private func detail(_ list: [ActiveTask]) -> String {
        var parts: [String] = []
        if let first = list.first { parts.append(first.title) }
        if !store.taskFailures.isEmpty { parts.append(String(localized: "\(store.taskFailures.count) 条失败可重试")) }
        return parts.joined(separator: " · ")
    }

    private func accessibility(_ list: [ActiveTask]) -> String {
        var text = summary(list)
        if let first = list.first { text += "，" + first.title }
        if !store.taskFailures.isEmpty { text += "，" + String(localized: "\(store.taskFailures.count) 条失败") }
        return text
    }
}

/// 任务清单：同屏多条时逐条定位、取消、重试；最近失败单独一段。
struct TaskCenterView: View {
    @Environment(BeanStore.self) private var store
    @Environment(Navigator.self) private var nav
    @Environment(\.dismiss) private var dismiss

    private var tasks: [ActiveTask] { store.activeTasks + nav.qaMockTasks }

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("任务").font(.title2.weight(.semibold))
                    Text(subtitle).font(.callout).foregroundStyle(Theme.warm500)
                }
                Spacer()
                if store.activeTasks.contains(where: { $0.kind == .bluetooth }), bluetoothCount > 1 {
                    Button("取消全部下载") { store.cancelDownloads() }
                        .buttonStyle(.glass)
                }
                Button("完成") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(20)
            Divider().overlay(Theme.warm200.opacity(0.6))

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if tasks.isEmpty {
                        Text("现在没有进行中的任务。")
                            .font(.callout).foregroundStyle(Theme.warm500)
                            .frame(maxWidth: .infinity, alignment: .leading).padding(.vertical, 12)
                    }
                    ForEach(tasks) { task in
                        taskRow(task)
                    }
                    if !store.taskFailures.isEmpty {
                        HStack {
                            Text("最近失败").font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.warm500)
                            Spacer()
                            Button("清空记录") { store.clearTaskFailures() }
                                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.warm500)
                        }
                        .padding(.top, 14)
                        ForEach(store.taskFailures) { failure in
                            failureRow(failure)
                        }
                    }
                }
                .padding(20)
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .background(Theme.surface)
    }

    private var bluetoothCount: Int {
        tasks.filter { $0.kind == .bluetooth }.count
    }

    private var subtitle: String {
        var parts: [String] = []
        if !tasks.isEmpty { parts.append(String(localized: "\(tasks.count) 个进行中")) }
        if !store.taskFailures.isEmpty { parts.append(String(localized: "\(store.taskFailures.count) 条失败")) }
        return parts.isEmpty ? String(localized: "没有进行中的任务") : parts.joined(separator: " · ")
    }

    private func taskRow(_ task: ActiveTask) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: task.kind.icon)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(task.status == .waiting ? Theme.warm400 : Theme.accent)
                .frame(width: 24, height: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(task.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                HStack(spacing: 8) {
                    if !task.phase.hasPrefix(task.kind.name) {
                        Text(task.kind.name).font(.system(size: 11)).foregroundStyle(Theme.warm500)
                    }
                    Text(task.phase).font(.system(size: 11)).foregroundStyle(Theme.warm600)
                    if let f = task.fraction, !task.phase.contains("%") {
                        Text("\(Int(f * 100))%").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(Theme.accent)
                    } else if let since = task.waitingSince {
                        Text(String(localized: "已等 \(clock(Date.now.timeIntervalSince(since)))"))
                            .font(.system(size: 11)).monospacedDigit().foregroundStyle(Theme.warm400)
                    }
                }
                if let f = task.fraction {
                    ProgressView(value: f).progressViewStyle(.linear).frame(maxWidth: 260)
                }
            }
            Spacer(minLength: 8)
            if task.canCancel { Button("取消这条") { cancel(task) }.buttonStyle(.glass) }
            if task.canRetry, task.status != .running { Button("重试") { retry(task) }.buttonStyle(.glass) }
            if task.recordingID != nil {
                Button("定位") { reveal(task) }.buttonStyle(.glassProminent).tint(Theme.accent)
            }
        }
        .padding(12)
        .background(Theme.warm100.opacity(0.55), in: .rect(cornerRadius: Theme.Radius.card))
        .contextMenu {
            if task.kind == .bluetooth, let id = task.recordingID {
                Button("暂停并保留断点") { store.pauseDownload(id) }
                Button("放弃下载并清理临时片段", role: .destructive) { store.abandonTransfer(id) }
            }
        }
    }

    private func failureRow(_ failure: TaskFailure) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 14)).foregroundStyle(Theme.accent).frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(failure.title).font(.system(size: 13, weight: .semibold)).lineLimit(2)
                Text(failure.message).font(.system(size: 11)).foregroundStyle(Theme.warm500).lineLimit(3)
                Text(failure.date.formatted(.dateTime.month().day().hour().minute()))
                    .font(.system(size: 10)).foregroundStyle(Theme.warm400)
            }
            Spacer(minLength: 8)
            if failure.recordingID != nil {
                Button("定位") { reveal(failure) }.buttonStyle(.glass)
            }
            if canRetry(failure) {
                Button("重试") { retry(failure) }.buttonStyle(.glassProminent).tint(Theme.accent)
            }
            Button("移除") { store.forgetTaskFailure(failure.id) }
                .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Theme.warm500)
        }
        .padding(12)
        .background(Theme.warm100.opacity(0.35), in: .rect(cornerRadius: Theme.Radius.card))
        .contextMenu {
            if failure.kind == .download, let id = failure.recordingID {
                Button("放弃下载并清理临时片段", role: .destructive) { store.abandonTransfer(id) }
            }
        }
    }

    private func reveal(_ task: ActiveTask) {
        guard let id = task.recordingID else { return }
        nav.openTaskRecording(id)
    }

    private func reveal(_ failure: TaskFailure) {
        guard let id = failure.recordingID else { return }
        nav.openTaskRecording(id)
    }

    private func cancel(_ task: ActiveTask) {
        if nav.qaMockTasks.contains(where: { $0.id == task.id }) {
            nav.qaMockTasks.removeAll { $0.id == task.id }
            return
        }
        switch task.kind {
        case .bluetooth:
            if let id = task.recordingID { store.dropFromDownloads(id) }
        case .link:
            if let id = task.linkJobID { store.cancelQueuedLink(id) }
        default:
            break
        }
    }

    private func retry(_ task: ActiveTask) {
        switch task.kind {
        case .bluetooth:
            if let id = task.recordingID { store.download(id) }
        case .link:
            if let url = task.linkURL { store.importLinks(url) }
        case .fileImport:
            if let url = task.fileURL { store.importFile(url, consume: false) }
        case .processing:
            if let id = task.recordingID { store.process(id) }
        case .video:
            if let id = task.recordingID { store.fetchVideo(id) }
        case .wifi:
            break
        }
        nav.qaMockTasks.removeAll { $0.id == task.id }
    }

    private func canRetry(_ failure: TaskFailure) -> Bool {
        switch failure.kind {
        case .download:
            store.link == .ready && store.recordings.contains { $0.id == failure.recordingID && $0.onDevice && !$0.downloaded }
        case .process:
            store.recordings.contains { $0.id == failure.recordingID && $0.downloaded && store.stages[$0.id] == nil }
        case .link:
            failure.linkURL != nil && !store.linkJobs.contains { $0.url == failure.linkURL }
        case .fileImport:
            failure.filePath.map { FileManager.default.fileExists(atPath: $0) } == true &&
                !store.importJobs.contains { $0.url?.path == failure.filePath }
        case .video: failure.recordingID != nil
        case .other: false
        }
    }

    private func retry(_ failure: TaskFailure) {
        switch failure.kind {
        case .download:
            if let id = failure.recordingID { store.download(id) }
        case .process:
            if let id = failure.recordingID {
                if failure.resumePolishing == true {
                    store.polishRecording(id)
                } else {
                    store.process(id, retranscribe: failure.retranscribe == true,
                                  cloud: failure.useCloud == true, style: failure.noteStyle)
                }
            }
        case .link:
            if failure.isMaterial, let id = failure.recordingID {
                store.redownloadMaterialAudio(id)
            } else if let url = failure.linkURL {
                store.importLinks(url)
            }
        case .fileImport:
            if let path = failure.filePath {
                Task {
                    if await store.importFileAsync(URL(fileURLWithPath: path), consume: false) != nil {
                        store.forgetTaskFailure(failure.id)
                    }
                }
            }
        case .video:
            if let id = failure.recordingID { store.fetchVideo(id) }
        case .other:
            break
        }
    }
}

extension Navigator {
    /// QA 专用：在独立数据目录里摆四条同屏任务，验证定位、取消和任务清单。
    /// 正式运行不会走到这里（RootView 检查 QA 包标识和显式启动参数）。
    func installQAMockTasks(from store: BeanStore) {
        guard qaMockTasks.isEmpty else { return }
        let own = store.recordings.filter { !$0.isMaterial }
        guard own.count >= 2 else { return }
        let material = store.recordings.first(where: \.isMaterial)
        qaMockTasks = [
            ActiveTask(id: "qa-ble", kind: .bluetooth, title: own[0].displayTitle,
                       phase: String(localized: "蓝牙下载 37%"), fraction: 0.37,
                       recordingID: own[0].id, isMaterial: own[0].isMaterial,
                       status: .running, canCancel: true),
            ActiveTask(id: "qa-wifi", kind: .wifi, title: material?.displayTitle ?? "示例：Wi‑Fi 批次",
                       phase: String(localized: "Wi‑Fi 下载 28%"), fraction: 0.28,
                       recordingID: material?.id, isMaterial: material != nil),
            ActiveTask(id: "qa-link", kind: .link, title: String(localized: "示例：B 站链接导入"),
                       phase: String(localized: "下载音轨"), fraction: 0.62,
                       status: .running, linkURL: "https://example.com/demo"),
            ActiveTask(id: "qa-import", kind: .fileImport, title: String(localized: "示例：本地录音.m4a"),
                       phase: String(localized: "正在转换音频格式"),
                       status: .running, canRetry: true,
                       fileURL: URL(fileURLWithPath: "/tmp/beanpod-demo-import.m4a")),
            ActiveTask(id: "qa-stage", kind: .processing, title: own[1].displayTitle,
                       phase: String(localized: "转写 42%"), fraction: 0.42,
                       recordingID: own[1].id, isMaterial: own[1].isMaterial,
                       status: .running)
        ]
        store.addLog("QA 任务夹具：5 条展示任务")
    }
}
