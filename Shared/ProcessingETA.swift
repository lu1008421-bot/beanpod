import Foundation

/// 「正在处理」的进度：每条在哪一步、用了多久、还要多久、整批什么时候做完（设计稿 design/ui/ui_progress.png）。
///
/// 怎么估：
/// - 转写：进度过了 8% 就按「已用时 ÷ 进度」往后推；刚开始时按这台 Mac 以前的速度（每秒能转几秒音频）估。
/// - 整理纪要：模型不报进度，按以前整理一条平均用多久估。
/// - 排队的：前面的都做完才轮到它，所以「多久后开始」是前面所有剩余时间加起来。
/// 成功样本按阶段与执行路线记录，排队与失败不纳入估时。
extension BeanStore {
    struct ETA: Identifiable, Equatable {
        let id: UInt32
        var stage: Stage
        /// 这一步已经用了多久
        var elapsed: TimeInterval
        /// 这一条还要多久做完
        var remaining: TimeInterval
        /// 排队的：多久后轮到它
        var startsIn: TimeInterval?
        /// 转写进度（0…1），整理和排队时为空
        var fraction: Double?
        /// 距最近一次百分比前移的时间；没有过百分比时从阶段开始计时。
        var progressAge: TimeInterval
        /// 模型等待超过历史均值 2 倍或 90 秒时提示；终稿停在 85% 也算。排队不计。
        var waitingTooLong: Bool {
            guard stage != .queued else { return false }
            let baseline = max(
                UserDefaults.standard.double(forKey: "taskTiming.analysis.local.seconds"),
                UserDefaults.standard.double(forKey: "taskTiming.analysis.cloud.seconds")
            )
            return WaitGate.tooLong(progressAge: progressAge, baseline: baseline)
        }
    }

    /// 每秒能转写几秒音频（本机模型通常十几倍速）。没测过时先按 8 倍估。
    var asrSpeed: Double {
        let route = settings.engine == .qwen && !asrAvailable ? "apple" : settings.engine.rawValue
        let learned = UserDefaults.standard.double(forKey: "taskTiming.transcript.\(route).audioPerSecond")
        return learned > 0 ? learned : 8
    }
    /// 整理一条纪要平均几秒。没测过时先按 25 秒估。
    var analysisSeconds: Double {
        let route = settings.analysisMode == .local || (settings.analysisMode == .auto && cloudConfig == nil)
            ? "local" : "cloud"
        let learned = UserDefaults.standard.double(forKey: "taskTiming.analysis.\(route).seconds")
        return learned > 0 ? learned : 25
    }

    /// stages 变了：记下每一步开始的时间。
    func trackStages(from old: [UInt32: Stage]) {
        let now = Date.now
        for (id, new) in stages {
            let prev = old[id]
            let kindChanged = StageTiming.isNewStage(oldKind: prev?.kind, newKind: new.kind)
            if kindChanged {
                stageSince[id] = now
            } else if StageTiming.shouldRefreshWaitClock(oldKind: prev?.kind, oldProgress: prev?.progressValue,
                                                         newKind: new.kind, newProgress: new.progressValue) {
                // 同阶段只有进度真正前移才刷新等待时钟；stageSince 与 learn 都不动。
            } else {
                continue
            }
            stageProgressAt[id] = now
        }
        for id in old.keys where stages[id] == nil {
            stageSince[id] = nil
            stageProgressAt[id] = nil
        }
        if stages.isEmpty { batchSince = nil } else if batchSince == nil { batchSince = now }
    }

    /// 只从明确成功的阶段入口调用。保留脱敏的样本数、平均耗时及单位音频速度。
    func recordSuccessfulTiming(_ route: String, started: Date?, audioDuration: TimeInterval? = nil) {
        guard !Task.isCancelled, let started else { return }
        let seconds = Date.now.timeIntervalSince(started)
        guard seconds > 0 else { return }
        let defaults = UserDefaults.standard
        let prefix = "taskTiming." + route
        let count = defaults.integer(forKey: prefix + ".count")
        func update(_ value: Double, key: String) {
            let old = defaults.double(forKey: key)
            defaults.set(old > 0 ? old * 0.6 + value * 0.4 : value, forKey: key)
        }
        update(seconds, key: prefix + ".seconds")
        if let duration = audioDuration, duration > 5 {
            update(duration / seconds, key: prefix + ".audioPerSecond")
        }
        defaults.set(count + 1, forKey: prefix + ".count")
    }

    /// 还要转写的话要多久（按以前的速度）
    private func transcribeEstimate(_ r: Recording) -> TimeInterval {
        let needs = (r.transcript ?? "").isEmpty || retranscribing.contains(r.id)
        return needs ? max(5, r.duration / asrSpeed) : 0
    }

    /// 全局进度优先显示正在处理的一条。多条活跃时按录音 ID 稳定选取。
    var foregroundStage: Stage? {
        stages.lazy.filter { $0.value != .queued }.min { $0.key < $1.key }?.value
            ?? (stages.isEmpty ? nil : .queued)
    }

    /// 现在这一批的进度：正在做的在前，排队的按顺序在后。
    func processingPlan(now: Date = .now) -> (items: [ETA], total: TimeInterval) {
        var items: [ETA] = []
        var ahead: TimeInterval = 0
        let running = stages.filter { $0.value != .queued }.keys.sorted()
        for id in running {
            guard let stage = stages[id], let r = recordings.first(where: { $0.id == id }) else { continue }
            let elapsed = now.timeIntervalSince(stageSince[id] ?? now)
            var remaining: TimeInterval
            var fraction: Double?
            switch stage {
            case .diarizing(let f):
                fraction = f
                remaining = f > 0.08 ? elapsed * (1 - f) / f : max(3, transcribeEstimate(r) * 0.4 - elapsed)
                remaining += analysisSeconds
            case .transcribing(let f):
                fraction = f
                remaining = f.map { $0 > 0.08 ? elapsed * (1 - $0) / $0 : max(3, transcribeEstimate(r) - elapsed) }
                    ?? max(3, transcribeEstimate(r) - elapsed)
                remaining += analysisSeconds
            case .analyzing(let f):
                fraction = f
                remaining = f.map { max(3, analysisSeconds * (1 - $0)) } ?? max(3, analysisSeconds - elapsed)
            case .polishing, .extractingPeople:
                remaining = max(3, analysisSeconds * 0.4 - elapsed)
            case .queued:
                remaining = 0
            }
            let progressAge = now.timeIntervalSince(stageProgressAt[id] ?? stageSince[id] ?? now)
            items.append(ETA(id: id, stage: stage, elapsed: elapsed, remaining: remaining,
                             fraction: fraction, progressAge: progressAge))
            ahead += remaining
        }
        for id in workQueue where stages[id] == .queued {
            guard let r = recordings.first(where: { $0.id == id }) else { continue }
            let own = transcribeEstimate(r) + analysisSeconds
            items.append(ETA(id: id, stage: .queued, elapsed: 0, remaining: ahead + own,
                             startsIn: ahead, fraction: nil, progressAge: 0))
            ahead += own
        }
        return (items, ahead)
    }

    /// 「1 分 30 秒」「约 4 分钟」「20 秒」这样的说法
    /// approx：粗略说法前面要不要带「约」（只说音频多长时不带）
    nonisolated static func spokenSpan(_ t: TimeInterval, rough: Bool = false, approx: Bool = true) -> String {
        let s = max(0, Int(t.rounded()))
        if s < 60 { return rough ? String(localized: "\(max(5, (s + 4) / 5 * 5)) 秒") : String(localized: "\(s) 秒") }
        if s < 3600 {
            let m = s / 60, sec = s % 60
            if rough { let r = sec >= 30 ? m + 1 : m; return approx ? String(localized: "约 \(r) 分钟") : String(localized: "\(r) 分钟") }
            return sec == 0 ? String(localized: "\(m) 分钟") : String(localized: "\(m) 分 \(sec) 秒")
        }
        return approx ? String(localized: "约 \(s / 3600) 小时 \(s % 3600 / 60) 分钟") : String(localized: "\(s / 3600) 小时 \(s % 3600 / 60) 分钟")
    }
}

extension BeanStore.Stage {
    /// 当前阶段的百分比；nil 表示等待态。
    var progressValue: Double? {
        switch self {
        case .queued, .extractingPeople: nil
        case .diarizing(let f), .polishing(let f): f
        case .transcribing(let f), .analyzing(let f): f
        }
    }

    /// 只看是哪一步，不管转写进度的数字
    var kind: Int {
        switch self {
        case .queued: 0
        case .diarizing: 1
        case .transcribing: 2
        case .analyzing: 3
        case .polishing: 4
        case .extractingPeople: 5
        }
    }
}
