import UserNotifications
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BeanKit
import Foundation

private nonisolated struct LLMWorkOutcome<T: Sendable>: Sendable {
    var value: T
    var usage: LLMTokenUsage
    var config: LLMConfig
}

/// 录音下载之后的流水线：转写 → 判场景、出纪要。再加上知识库的检索、问答和导出。
extension BeanStore {
    // MARK: 流水线

    func refreshASRAvailability() {
        asrAvailable = QwenASR.locateServer(custom: settings.llamaServerPath) != nil && QwenASR.locateModel() != nil
        localLLMReady = QwenASR.locateServer(custom: settings.llamaServerPath) != nil && LocalLLM.modelURL != nil
        #if os(macOS)
        speakerModelsReady = SpeakerEngine.hasSegmentationModel() && SpeakerEngine.hasEmbeddingModel()
        vadModelReady = FileManager.default.fileExists(atPath: SpeakerEngine.modelFile(SpeakerModels.sileroVAD.name).path)
        #endif
    }

    /// 云端（或用户自己填的任何服务）的配置。
    var cloudConfig: LLMConfig? {
        settings.llmConfigured ? LLMConfig(baseURL: settings.llmBaseURL, model: settings.llmModel, key: settings.llmKey) : nil
    }

    var lightCloudConfig: LLMConfig? {
        settings.lightCloudEndpoint.map { LLMConfig(baseURL: $0.baseURL, model: $0.model, key: $0.key) }
    }

    private var llmAnalysisMode: LLMAnalysisMode {
        LLMAnalysisMode(rawValue: settings.analysisMode.rawValue) ?? .auto
    }

    /// 现在有没有能用的分析模型（云端配好了，或者本机模型下好了）。
    var analysisAvailable: Bool {
        switch settings.analysisMode {
        case .cloud: cloudConfig != nil
        case .local: localLLMReady
        case .auto: cloudConfig != nil || localLLMReady
        }
    }

    var lightAnalysisAvailable: Bool {
        !LLMRouter.resolveCandidates(
            tier: .light,
            mode: llmAnalysisMode,
            primary: settings.primaryCloudEndpoint,
            light: settings.lightCloudEndpoint,
            localReady: localLLMReady,
            lightUseLocalFirst: settings.lightUseLocalFirst
        ).isEmpty
    }

    /// 轻量档是否走云端 API（本机 -np 1 必须串行，云端才有界并发 3）。
    private var lightAnalysisUsesCloud: Bool {
        LLMRouter.resolveCandidates(
            tier: .light, mode: llmAnalysisMode,
            primary: settings.primaryCloudEndpoint, light: settings.lightCloudEndpoint,
            localReady: localLLMReady, lightUseLocalFirst: settings.lightUseLocalFirst
        ).first.map { candidate in
            if case .cloud = candidate { return true }
            return false
        } ?? false
    }

    /// 按分级路由器给出的顺序依次尝试可用模型，直到有一次调用成功。
    func withLLM<T: Sendable>(tier: LLMTier = .primary, _ work: @Sendable (LLMConfig) async throws -> T) async throws -> T {
        let candidates = LLMRouter.resolveCandidates(
            tier: tier,
            mode: llmAnalysisMode,
            primary: settings.primaryCloudEndpoint,
            light: settings.lightCloudEndpoint,
            localReady: localLLMReady,
            lightUseLocalFirst: settings.lightUseLocalFirst
        )
        var lastError: Error = AnalyzerError.notConfigured
        for candidate in candidates {
            switch candidate {
            case .cloud(let endpoint):
                let config = LLMConfig(baseURL: endpoint.baseURL, model: endpoint.model, key: endpoint.key)
                do { return try await work(config) } catch {
                    lastError = error
                    addLog("云端分析模型失败（\(endpoint.model)）：\(error.localizedDescription)")
                }
            case .builtInLocal:
                do {
                    let local = try await LocalLLM.shared.ensureRunning(serverPath: settings.llamaServerPath)
                    return try await work(local)
                } catch {
                    lastError = error
                    addLog("本机分析模型失败：\(error.localizedDescription)")
                }
            }
        }
        throw lastError
    }

    func withLLM<T: Sendable>(
        task: LLMTaskKind,
        tier: LLMTier? = nil,
        recordingID: UInt32? = nil,
        _ work: @Sendable (LLMConfig) async throws -> (T, LLMTokenUsage)
    ) async throws -> T {
        let resolvedTier = tier ?? task.defaultTier
        let outcome = try await withLLM(tier: resolvedTier) { config in
            let (value, usage) = try await work(config)
            return LLMWorkOutcome(value: value, usage: usage, config: config)
        }
        recordLLMUsage(
            task: task,
            tier: resolvedTier,
            config: outcome.config,
            recordingID: recordingID,
            usage: outcome.usage
        )
        return outcome.value
    }

    /// 转写并整理一条录音。已有文字稿时只重新整理。
    func process(_ id: UInt32, retranscribe: Bool = false, cloud: Bool = false, style: String? = nil) {
        guard recordings.contains(where: { $0.id == id && $0.downloaded }),
              ProcessingGate.canStart(stageActive: stages[id] != nil, polishing: polishing.contains(id)) else { return }
        // 重新转写：旧文字稿先留着，新的转出来了再换；转失败了旧的还在
        if retranscribe { retranscribing.insert(id) }
        if cloud { viaCloud.insert(id) }
        if let style { pendingNoteStyles[id] = style }
        stages[id] = .queued
        workQueue.append(id)
        if hasActiveTransfer {
            addLog("下载进行中：转写先排队，等下载完成再开始 \(id)")
            return
        }
        startProcessingWorker()
    }

    /// 传输优先：下载/保存期间不启动新的转写任务，避免和接收抢 CPU/磁盘；
    /// 用户手动排队的任务仍在 workQueue 里，下载结束立即继续。
    private func startProcessingWorker() {
        guard worker == nil, !workQueue.isEmpty, !hasActiveTransfer else { return }
        worker = Task { [weak self] in
            while let self {
                while !self.workQueue.isEmpty {
                    let next = self.workQueue.removeFirst()
                    await self.run(next)
                    self.retranscribing.remove(next)
                    self.viaCloud.remove(next)
                    self.stages[next] = nil
                    self.announceDone(next)
                    // 外语素材：整理完顺手译成目标语言
                    if self.settings.autoTranslate, let r = self.recordings.first(where: { $0.id == next }),
                       r.isMaterial, self.needsTranslation(r) {
                        self.translate(next)
                    }
                }
                await QwenASR.shared.stop()   // 干完活就把模型从内存里放掉
                await LocalLLM.shared.stop()
                // 停模型要等一会儿，这期间新排进来的录音看到 worker 还在就不会另起一个；
                // 所以停完再看一眼队列，空了才放手，免得把它晾在「排队中」
                if self.workQueue.isEmpty { self.worker = nil; return }
            }
        }
    }

    /// 下载队列清空后由 BeanStore 调用，接着做被让路的转写。
    func pumpProcessingIfIdle() {
        startProcessingWorker()
    }

    /// 为单条录音切换笔记风格并重新整理；风格写入 noteStyle，下次打开沿用。
    func reanalyze(_ id: UInt32, style: String) {
        guard let i = index(id), recordings[i].transcript != nil, stages[id] == nil else { return }
        // 风格不在这里写库：等本次纪要真正成功后由 runBody 一并提交。
        process(id, style: style)
    }

    /// 豆仓现在是不是在前台。
    static var appIsActive: Bool {
        #if os(macOS)
        NSApp.isActive
        #else
        UIApplication.shared.applicationState == .active
        #endif
    }

    /// 一条录音整理好了。豆仓不在前台时发一条系统通知，点一下就打开那条录音。
    /// 窗口顶上滑出一句；豆仓不在最前面时（比如窗口关着、在用别的软件），同时发一条系统通知，免得错过。
    func announce(_ icon: String, _ text: String, body: String = "", seconds: Double = 5) {
        toast(icon, text, seconds: seconds)
        addLog("提示：\(text)")
        guard !Self.appIsActive else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationRouter.shared
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = text
            content.body = body
            try? await center.add(UNNotificationRequest(identifier: "bean-connect", content: content, trigger: nil))
        }
    }

    private func announceDone(_ id: UInt32) {
        guard !Self.appIsActive, let r = recordings.first(where: { $0.id == id }), r.isAnalyzed else { return }
        let center = UNUserNotificationCenter.current()
        center.delegate = NotificationRouter.shared
        let title = r.displayTitle, summary = r.summary ?? "", todos = r.todos.count
        Task {
            guard (try? await center.requestAuthorization(options: [.alert, .sound])) == true else { return }
            let content = UNMutableNotificationContent()
            content.title = String(localized: "整理好了：\(title)")
            content.body = (todos > 0 ? String(localized: "\(todos) 件待办。") : "") + summary
            content.sound = .default
            content.userInfo = ["recording": Int(id)]
            try? await center.add(UNNotificationRequest(identifier: "done-\(id)", content: content, trigger: nil))
        }
    }

    func processAllPending() {
        recordings.filter { $0.downloaded && !$0.isAnalyzed && !$0.isDictation }.forEach { process($0.id) }
    }

    private func index(_ id: UInt32) -> Int? { recordings.firstIndex { $0.id == id } }

    /// 双轨笔记风格：外部素材与个人录音分开，用户为单条选的风格优先于全局默认。
    private func noteParams(for rec: Recording, pending: String? = nil) -> (isMaterial: Bool, personal: AppSettings.PersonalNoteStyle,
                                                                            material: AppSettings.MaterialNoteStyle,
                                                                            todoMode: AppSettings.TodoExtractMode, custom: String?) {
        let resolved = NoteStyleResolver.resolve(existing: rec.noteStyle, pending: pending, isMaterial: rec.isMaterial,
                                                 defaultMaterial: settings.materialNoteStyle.rawValue,
                                                 defaultPersonal: settings.personalNoteStyle.rawValue)
        if rec.isMaterial {
            let style = AppSettings.MaterialNoteStyle(rawValue: resolved) ?? settings.materialNoteStyle
            return (true, settings.personalNoteStyle, style, settings.todoExtractMode,
                    style == .custom ? settings.customMaterialPrompt : nil)
        }
        let style = AppSettings.PersonalNoteStyle(rawValue: resolved) ?? settings.personalNoteStyle
        return (false, style, settings.materialNoteStyle, settings.todoExtractMode,
                style == .custom ? settings.customPersonalPrompt : nil)
    }

    /// 文字稿里出现过几位说话人（没分过人就是 0）。
    nonisolated static func localSpeakerCount(_ segments: [Segment]) -> Int {
        Set(segments.compactMap(\.speaker)).count
    }

    /// 跑完一条录音后统一收尾：场景已定，新声音该建卡的建卡，再把人物身份投影回录音库。
    /// 放在这里而不是各分支里，是为了整理失败、场景拦截建卡这些提前返回的情况也不会漏掉投影。
    private func run(_ id: UInt32) async {
        await runBody(id)
        // 本次没成功落定风格就丢弃待提交值，下一次仍可用同一风格重试。
        pendingNoteStyles.removeValue(forKey: id)
        guard recordings.contains(where: { $0.id == id }) else { return }
        #if os(macOS)
        finalizeStrangerCards(id)
        syncPeopleToLibrary([id])
        // 人物摘要排在润色之后、同一个串行队列里跑：模型还开着，不会被队列收尾时的 stop 打断
        let attributed = (try? peopleDB?.listUtterances(recordingID: id))?.contains { $0.personID != nil } ?? false
        if attributed, localLLMReady, LocalLLM.modelURL != nil {
            stages[id] = .extractingPeople
            await runPeopleInsights(id)
        }
        #else
        syncPeopleToLibrary([id])
        #endif
    }

    private func runBody(_ id: UInt32) async {
        guard let rec = recordings.first(where: { $0.id == id }) else { return }
        // 这次进来前就已经有文字稿、也不是来重转写的：属于「升级前转写好的存量录音」
        let alreadyTranscribed = !(rec.transcript ?? "").isEmpty && !retranscribing.contains(id)

        // 1. 转写
        if (rec.transcript ?? "").isEmpty || retranscribing.contains(id) {
            // 上一条录音的人物抽取/分析可能把 LocalLLM 留在内存里：进 QwenASR 或声纹分人前必须先停，
            // 否则两个 llama-server 并存，实测内存冲到 3.9 GB。
            await LocalLLM.shared.stop()
            do {
                let segments: [Segment], engine: String
                var bySpeaker = false      // 这次转写是不是已经按说话人切的（路径 A）
                refreshASRAvailability()
                let preferred: ASRPreferredEngine = switch settings.engine {
                case .qwen: .qwen
                case .apple: .apple
                case .cloud: .cloud
                }
                let decision = ASRRoutePolicy.resolve(
                    preferred: preferred,
                    forceCloud: viaCloud.contains(id),
                    hasCloudConfig: settings.asrConfig != nil,
                    hasQwenServer: QwenASR.locateServer(custom: settings.llamaServerPath) != nil,
                    hasQwenModel: QwenASR.locateModel() != nil,
                    retranscribing: retranscribing.contains(id)
                )
                let reportTranscription: @Sendable (Double) -> Void = { [weak self] fraction in
                    Task { @MainActor [weak self] in
                        guard let self, case .transcribing(let previous)? = self.stages[id] else { return }
                        self.stages[id] = .transcribing(ProgressGate.apply(fraction, after: previous))
                    }
                }
                switch decision {
                case .cloud:
                    guard let asr = settings.asrConfig else { return }
                    stages[id] = .transcribing(nil)
                    // 云端转写：录音会发给用户自己填的那家服务商
                    segments = try await CloudASR.transcribe(wavURL(id), config: asr, language: settings.language,
                                                             progress: reportTranscription)
                    engine = "云端 · \(asr.model)"
                case .qwen:
                    #if os(macOS)
                    // 路径 A：先分人再按说话人边界切块转写。
                    if rec.eligibleForAutoSpeaker, speakerPipelineReady {
                        segments = try await transcribeWithSpeakers(id)
                        engine = QwenASR.displayName + " · 声纹分人"
                        bySpeaker = true
                    } else {
                        stages[id] = .transcribing(nil)
                        segments = try await QwenASR.shared.transcribe(wavURL(id), serverPath: settings.llamaServerPath,
                                                                       progress: reportTranscription)
                        engine = QwenASR.displayName
                    }
                    #else
                    stages[id] = .transcribing(nil)
                    segments = try await QwenASR.shared.transcribe(wavURL(id), serverPath: settings.llamaServerPath,
                                                                   progress: reportTranscription)
                    engine = QwenASR.displayName
                    #endif
                case .apple:
                    // 系统识别不报逐段进度：显示等待态，不虚标 0%。
                    stages[id] = .transcribing(nil)
                    let text = try await Transcriber.transcribe(wavURL(id), language: settings.language)
                    segments = text.isEmpty ? [] : [Segment(start: 0, text: text)]
                    engine = "系统语音识别"
                case .appleDegraded(let reason):
                    stages[id] = .transcribing(nil)
                    let text = try await Transcriber.transcribe(wavURL(id), language: settings.language)
                    segments = text.isEmpty ? [] : [Segment(start: 0, text: text)]
                    engine = "系统语音识别（降级）"
                    addLog("转写降级为系统语音识别：\(reason)")
                    problem = Problem(
                        title: String(localized: "已临时降级为系统语音识别"),
                        detail: String(localized: "\(reason)，本次转写没有逐句时间戳。可以在设置里补齐 Qwen3‑ASR 后，在这条录音上点「重新转写」。"),
                        action: .settings
                    )
                case .blocked(let title, let detail):
                    problem = Problem(title: title, detail: detail, action: .settings)
                    addLog("转写中止：\(title)（\(detail)）")
                    return
                }
                stages[id] = .transcribing(1)
                guard let i = index(id) else { return }
                let route: String = switch decision {
                case .cloud: "cloud"
                case .qwen: bySpeaker ? "qwen.speakers" : "qwen"
                default: "apple"
                }
                recordSuccessfulTiming("transcript." + route, started: stageSince[id], audioDuration: rec.duration)
                var fresh = segments.map { Segment(start: $0.start, text: applyVocabulary($0.text), speaker: $0.speaker, end: $0.end) }
                #if os(macOS)
                // 路径 B：文字稿不是按说话人切的（云端转写、系统识别），本地有 WAV 就分人后按时间对齐
                if !bySpeaker { await alignTranscriptWithSpeakers(id, segments: &fresh) }
                #endif
                recordings[i].segments = fresh
                recordings[i].transcript = recordings[i].segments.map(\.text).joined(separator: "\n")
                recordings[i].transcribedBy = engine
                syncLocalSpeakers(id, from: fresh)
                saveLibrary()
            } catch {
                let kept = !(rec.transcript ?? "").isEmpty
                problem = Problem(title: String(localized: "「\(rec.displayTitle)」没转写出来"),
                                  detail: error.localizedDescription + (kept ? String(localized: "\n原来的文字稿和纪要都留着没动，可以再试一次。") : String(localized: "\n录音本身没问题，可以再试一次。")),
                                  action: .process(id))
                return
            }
        }

        #if os(macOS)
        // 升级前转写好的存量录音没走过声纹：本地有 WAV、这次该认人、人物库里还没有它的发言记录，补一次分人对齐
        if alreadyTranscribed, !rec.segments.isEmpty, speakerPathApplies(rec),
           ((try? peopleDB?.listUtterances(recordingID: id)) ?? []).isEmpty {
            await LocalLLM.shared.stop()
            await backfillSpeakers(id)
        }
        #endif

        // 2. 整理
        guard let i = index(id), let spoken = recordings[i].transcript else { return }
        let recSegments = recordings[i].segments   // 带真实起止时间，整理时保留 [MM:SS] 定位依据
        // 录音时标过重点的句子，单独告诉分析模型：这些是说话人自己认为要紧的
        let flagged = Self.markedSentences(recordings[i])
        // 正文仍用原话逐句（带时间戳）；重点句作为独立补充块加在整理材料末尾，不混进文字稿。
        let transcript = spoken
        guard transcript.count >= 8 else {
            recordings[i].summary = String(localized: "这条录音里没有识别到说话内容。")
            recordings[i].scene = recordings[i].scene ?? .other
            recordings[i].analyzedBy = "—"
            saveLibrary()
            return
        }
        // 短文整理没有分块进度，先显示等待态；长文分块回调会把百分比填进来。
        stages[id] = .analyzing(nil)
        let fixed = recordings[i].sceneLocked ? recordings[i].scene : nil
        var result: Analysis
        refreshASRAvailability()
        if analysisAvailable {
            // 转写模型、声纹引擎和分析模型不同时占内存
            await QwenASR.shared.stop()
            #if os(macOS)
            await SpeakerEngine.shared.reset()
            #endif
            let profession = settings.profession, duration = rec.duration
            // 本次请求的待提交风格优先；失败后 pending 保留，重试仍用同一模板。
            let params = noteParams(for: rec, pending: pendingNoteStyles[id])
            do {
                let prepared = try await Analyzer.prepareAnalysisMaterial(
                    transcript: transcript,
                    segments: recSegments,
                    cloud: lightAnalysisUsesCloud,
                    summarizeWith: { chunkIndex, chunk in
                        try await self.withLLM(task: .analyzeChunk, tier: .light, recordingID: id) { config in
                            let res = try await Analyzer.summarizeChunk(index: chunkIndex, chunk: chunk, config: config,
                                                                        isMaterial: params.isMaterial, todoMode: params.todoMode)
                            return (res.content, res.usage)
                        }
                    },
                    onProgress: { [weak self] done in
                        let next = 0.10 + 0.70 * done
                        Task { @MainActor [weak self] in
                            guard let self, case .analyzing(let old)? = self.stages[id] else { return }
                            self.stages[id] = .analyzing(ProgressGate.apply(next, after: old))
                        }
                    })
                let material = flagged.isEmpty ? prepared : prepared
                    + "\n\n【录音时用户特意标记为重点的句子，整理纪要时务必保留并优先体现】\n"
                    + flagged.map { "- " + $0 }.joined(separator: "\n")
                stages[id] = .analyzing(0.85)   // 分块摘要完成，进入终稿合成
                let outcome = try await withLLM(task: .analyzeFinal, tier: .primary, recordingID: id) { config in
                    let res = try await Analyzer.synthesizeDetailed(
                        material: material,
                        duration: duration,
                        profession: profession,
                        fixedScene: fixed,
                        config: config,
                        isMaterial: params.isMaterial,
                        personalStyle: params.personal,
                        materialStyle: params.material,
                        todoMode: params.todoMode,
                        customPrompt: params.custom
                    )
                    return ((res.analysis, config.builtIn), res.usage)
                }
                result = outcome.0
                recordSuccessfulTiming("analysis." + (outcome.1 ? "local" : "cloud"), started: stageSince[id])
            } catch {
                problem = Problem(title: String(localized: "「\(rec.displayTitle)」没出完整纪要"), detail: String(localized: "分析模型这次没接通，先按关键词粗略分了类。\n原因：\(error.localizedDescription)\n检查一下设置里的分析模型，然后在这条录音上点「重新整理纪要」。"), action: .settings)
                result = Analyzer.fallback(transcript: spoken, duration: rec.duration, fixedScene: fixed,
                                         localSpeakers: Self.localSpeakerCount(recordings[i].segments))
            }
        } else {
            result = Analyzer.fallback(transcript: spoken, duration: rec.duration, fixedScene: fixed,
                                     localSpeakers: Self.localSpeakerCount(recordings[i].segments))
        }
        guard let j = index(id) else { return }
        // 已经有模型出的纪要，这次模型没接通只能按关键词粗分：别用粗分把好的纪要、待办盖掉
        if result.source == "关键词规则", recordings[j].summary != nil,
           let before = recordings[j].analyzedBy, before != "关键词规则", before != "—" {
            problem = Problem(title: String(localized: "「\(rec.displayTitle)」这次没重新整理"),
                              detail: String(localized: "分析模型没接通，原来的纪要和待办都留着没动。检查一下设置里的分析模型，再点「重新整理纪要」。"),
                              action: .settings)
            return
        }
        recordings[j].scene = result.scene
        if !recordings[j].titleEdited, !result.title.isEmpty { recordings[j].title = result.title }
        recordings[j].summary = result.summary
        recordings[j].sections = result.sections
        // 直接保留旧待办对象（UUID、勾选状态、同名重复项都不动）；关闭待办抽取也不清空存量。
        recordings[j].todos = TodoMerge.keepingLegacy(recordings[j].todos, appending: result.todos)
        if !recordings[j].tagsEdited { recordings[j].tags = result.tags }   // 自己改过的标签不覆盖
        recordings[j].people = result.people
        recordings[j].analyzedBy = result.source
        // 风格只随成功的模型纪要一起落定；粗分类兜底不提交风格。
        if result.source != "关键词规则", let style = pendingNoteStyles.removeValue(forKey: id) {
            recordings[j].noteStyle = style
        }
        saveLibrary()

        // 3. 润色：按设置决定用规则去语气词、AI 逐句润色，或跳过；原文照旧留着
        let raw = recordings[j].segments
        guard !raw.isEmpty, raw.contains(where: { $0.clean == nil }) else { return }
        switch settings.polishMode {
        case .off:
            break
        case .rules:
            for n in recordings[j].segments.indices where recordings[j].segments[n].clean == nil {
                recordings[j].segments[n].clean = stripFillers(recordings[j].segments[n].text)
            }
            saveLibrary()
        case .llm:
            guard result.source != "关键词规则" else {
                // 没有分析模型时，至少用规则把语气词去掉
                for n in recordings[j].segments.indices where recordings[j].segments[n].clean == nil {
                    recordings[j].segments[n].clean = stripFillers(recordings[j].segments[n].text)
                }
                saveLibrary()
                return
            }
            let lines = raw.map(\.text)
            do {
                let cleaned = try await polishSegmentsWithLLM(lines, recordingID: id)
                guard let k = index(id), recordings[k].segments.map(\.text) == lines else { return }
                for n in cleaned.indices where !cleaned[n].isEmpty && recordings[k].segments[n].clean == nil {
                    recordings[k].segments[n].clean = applyVocabulary(cleaned[n])
                }
                saveLibrary()
            } catch is CancellationError {
                return
            } catch {
                showPolishFailure(id, error)
            }
        }
    }

    private func showPolishFailure(_ id: UInt32, _ error: Error) {
        problem = Problem(title: String(localized: "没能润色文字稿"),
                          detail: error.localizedDescription, action: .polish(id))
    }

    private func polishSegmentsWithLLM(_ lines: [String], recordingID: UInt32) async throws -> [String] {
        let cloud = lightAnalysisUsesCloud
        let batches = Analyzer.polishBatches(lines, size: cloud ? 30 : 12)
        stages[recordingID] = .polishing(0)
        guard cloud else {
            var out: [String] = []
            var completedBatches = 0
            for batch in batches {
                let cleaned = try await withLLM(task: .polish, tier: .light, recordingID: recordingID) { config in
                    try await Analyzer.polishBatch(batch, config: config)
                }
                out += cleaned
                completedBatches += 1
                // 只在批次成功返回后推进，失败不报进度。
                stages[recordingID] = .polishing(StageProgress.fraction(completed: completedBatches, total: batches.count))
            }
            return out
        }
        // 云端 API：最多 3 批并发，按索引回填保证句子顺序与批次严格对应。
        var results = [[String]](repeating: [], count: batches.count)
        try await withThrowingTaskGroup(of: (Int, [String], LLMTokenUsage, LLMConfig).self) { group in
            func submit(_ index: Int, _ batch: [Analyzer.PolishLine]) {
                group.addTask { [weak self] in
                    guard let self else { throw AnalyzerError.notConfigured }
                    let outcome: ([String], LLMTokenUsage, LLMConfig) = try await self.withLLM(tier: .light) { config in
                        let res = try await Analyzer.polishBatch(batch, config: config)
                        return (res.lines, res.usage, config)
                    }
                    return (index, outcome.0, outcome.1, outcome.2)
                }
            }
            var iterator = batches.enumerated().makeIterator()
            for _ in 0..<min(3, batches.count) {
                guard let (i, batch) = iterator.next() else { break }
                submit(i, batch)
            }
            var completedBatches = 0
            for try await (index, cleaned, usage, config) in group {
                results[index] = cleaned
                // index 只负责回填原顺序；进度按实际成功返回的批次数前进。
                completedBatches += 1
                stages[recordingID] = .polishing(StageProgress.fraction(completed: completedBatches, total: batches.count))
                recordLLMUsage(task: .polish, tier: .light, config: config, recordingID: recordingID, usage: usage)
                if let (i, batch) = iterator.next() { submit(i, batch) }
            }
        }
        return results.flatMap { $0 }
    }

    /// 手动对单条录音做一次 AI 逐句润色（走轻量模型层级，仅写入 `segment.clean`，保留原文）。
    func polishRecording(_ id: UInt32) {
        guard let rec = recordings.first(where: { $0.id == id }),
              !rec.segments.isEmpty,
              ProcessingGate.canStart(stageActive: stages[id] != nil, polishing: polishing.contains(id)) else { return }
        refreshASRAvailability()
        guard lightAnalysisAvailable else {
            problem = Problem(
                title: String(localized: "还没设置分析模型"),
                detail: String(localized: "先在设置里配置好分析模型，或者下好本机模型，再点「用 AI 润色文字稿」。"),
                action: .settings
            )
            return
        }
        polishing.insert(id)
        stages[id] = .polishing(0)
        let lines = rec.segments.map(\.text)
        Task {
            defer { polishing.remove(id); stages[id] = nil }
            do {
                await QwenASR.shared.stop()
                let cleaned = try await polishSegmentsWithLLM(lines, recordingID: id)
                guard let k = index(id), recordings[k].segments.map(\.text) == lines else { return }
                for n in cleaned.indices where !cleaned[n].isEmpty {
                    recordings[k].segments[n].clean = applyVocabulary(cleaned[n])
                }
                saveLibrary()
                toast("wand.and.stars", String(localized: "文字稿润色好了"))
            } catch {
                showPolishFailure(id, error)
            }
            if worker == nil { await LocalLLM.shared.stop() }
        }
    }

    // MARK: 文字稿的修改

    func applyVocabulary(_ text: String) -> String {
        settings.vocabulary.reduce(text) { $0.replacingOccurrences(of: $1.wrong, with: $1.right) }
    }

    /// 用户手动改了一句。如果只是把一个词换成了另一个词，就问他要不要全部替换并记住。
    func editSegment(_ id: UInt32, start: TimeInterval, to newText: String, clean: Bool) {
        guard let i = index(id), let n = recordings[i].segments.firstIndex(where: { $0.start == start }) else { return }
        let old = clean ? (recordings[i].segments[n].clean ?? recordings[i].segments[n].text) : recordings[i].segments[n].text
        let text = newText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text != old, !text.isEmpty else { return }
        if clean { recordings[i].segments[n].clean = text } else { recordings[i].segments[n].text = text }
        recordings[i].transcript = recordings[i].segments.map(\.text).joined(separator: "\n")
        saveLibrary()
        if let (wrong, right) = Self.changedSpan(from: old, to: text) {
            pendingFix = PendingFix(recording: id, wrong: wrong, right: right)
        }
    }

    /// 找出改动的那一小段：去掉两头相同的部分，剩下的就是「错的 → 对的」。改动太大或只是删字加字就不算。
    nonisolated static func changedSpan(from old: String, to new: String) -> (String, String)? {
        let a = Array(old), b = Array(new)
        var head = 0
        while head < a.count, head < b.count, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < a.count - head, tail < b.count - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        var wrong = String(a[head..<(a.count - tail)]), right = String(b[head..<(b.count - tail)])
        // 只改了一个字时，把前后各一个字带上，免得替换时误伤别的地方
        if wrong.count == 1, right.count >= 1, head > 0 {
            wrong = String(a[head - 1]) + wrong; right = String(a[head - 1]) + right
        }
        guard wrong.count >= 2, wrong.count <= 12, right.count >= 1, right.count <= 16, wrong != right else { return nil }
        return (wrong, right)
    }

    /// 把一个词全部换掉。remember：记进词库，以后转写出来自动改。everywhere：所有录音都改，否则只改这一条。
    @discardableResult
    func replaceWord(_ wrong: String, with right: String, in id: UInt32?, everywhere: Bool, remember: Bool) -> Int {
        guard !wrong.isEmpty, wrong != right else { return 0 }
        var count = 0
        for i in recordings.indices where everywhere || recordings[i].id == id {
            for n in recordings[i].segments.indices {
                count += recordings[i].segments[n].text.components(separatedBy: wrong).count - 1
                recordings[i].segments[n].text = recordings[i].segments[n].text.replacingOccurrences(of: wrong, with: right)
                recordings[i].segments[n].clean = recordings[i].segments[n].clean?.replacingOccurrences(of: wrong, with: right)
            }
            if !recordings[i].segments.isEmpty {
                recordings[i].transcript = recordings[i].segments.map(\.text).joined(separator: "\n")
            } else if let t = recordings[i].transcript {
                count += t.components(separatedBy: wrong).count - 1
                recordings[i].transcript = t.replacingOccurrences(of: wrong, with: right)
            }
        }
        if remember {
            settings.vocabulary.removeAll { $0.wrong == wrong }
            settings.vocabulary.append(.init(wrong: wrong, right: right))
        }
        saveLibrary()
        return count
    }

    // MARK: 说话人

    func setSpeaker(_ id: UInt32, start: TimeInterval, to speaker: Int?) {
        guard let i = index(id), let n = recordings[i].segments.firstIndex(where: { $0.start == start }) else { return }
        recordings[i].segments[n].speaker = speaker
        saveLibrary()
    }

    /// 新增一位说话人，并把这一句标给他。
    func addSpeaker(_ id: UInt32, start: TimeInterval) {
        guard let i = index(id) else { return }
        recordings[i].speakers.append(String(localized: "说话人 \(recordings[i].speakers.count + 1)"))
        setSpeaker(id, start: start, to: recordings[i].speakers.count - 1)
    }

    func renameSpeaker(_ id: UInt32, _ speaker: Int, to name: String) {
        guard let i = index(id), recordings[i].speakers.indices.contains(speaker) else { return }
        let n = name.trimmingCharacters(in: .whitespaces)
        guard !n.isEmpty else { return }
        // 有权威人物归属时写回人物库，否则下次同步会把名字覆盖回「未记名」。
        if let pid = try? peopleDB?.personID(recordingID: id, localSpeaker: speaker),
           let p = people.first(where: { $0.id == pid }) {
            switch PersonInteractionRules.renameAction(status: p.status, isMe: p.isMe, hasPerson: true) {
            case .myVoiceHint:
                toast("person.fill", String(localized: "我的声音在人物页管理"))
                return
            case .writePerson:
                if p.status == .pending { namePendingPerson(id: pid, name: n) }
                else { renamePerson(id: pid, to: n) }
            case .localOnly: break
            }
        }
        recordings[i].speakers[speaker] = n
        saveLibrary()
    }

    // MARK: 手动修改

    func setScene(_ id: UInt32, _ scene: Scene) {
        guard let i = index(id), recordings[i].scene != scene || !recordings[i].sceneLocked else { return }
        recordings[i].scene = scene
        recordings[i].sceneLocked = true
        saveLibrary()
        // 场景换了，栏目也跟着换，重新整理一遍
        if recordings[i].transcript != nil, analysisAvailable { process(id) }
    }

    func toggleTodo(_ id: UInt32, _ todo: UUID) {
        guard let i = index(id), let t = recordings[i].todos.firstIndex(where: { $0.id == todo }) else { return }
        recordings[i].todos[t].done.toggle()
        saveLibrary()
    }

    func toggleStar(_ id: UInt32) {
        guard let i = index(id) else { return }
        recordings[i].starred.toggle()
        saveLibrary()
    }

    // MARK: 知识库

    struct KnowledgeItem: Identifiable {
        let id: String
        let text: String
        let heading: String
        let recordingID: UInt32
        let title: String
        let scene: Scene
        let date: Date?
        let tags: [String]
    }

    /// 所有整理过的录音里抽出来的要点，就是知识库的全部内容，不用手动添加。
    var knowledge: [KnowledgeItem] {
        recordings.filter(\.isAnalyzed).flatMap { r in
            r.sections.flatMap { s in
                s.items.enumerated().map { n, item in
                    KnowledgeItem(id: "\(r.id)-\(s.heading)-\(n)", text: item, heading: s.heading, recordingID: r.id,
                                  title: r.displayTitle, scene: r.scene ?? .other, date: r.date, tags: r.tags)
                }
            }
        }
    }

    /// 所有标签和各自用在几条上，多的排前面（去掉井号，同一条里重复的只算一次）。
    var allTags: [(tag: String, count: Int)] {
        var counts: [String: Int] = [:]
        for r in recordings {
            for t in Set(r.tags.map(Self.cleanTag)) where !t.isEmpty { counts[t, default: 0] += 1 }
        }
        return counts.map { (tag: $0.key, count: $0.value) }.sorted { ($0.count, $1.tag) > ($1.count, $0.tag) }
    }

    var openTodos: [(recording: Recording, todo: Todo)] {
        recordings.flatMap { r in r.todos.filter { !$0.done }.map { (recording: r, todo: $0) } }
    }

    struct SearchHit: Identifiable {
        let id: String
        let recordingID: UInt32
        let title: String
        let scene: Scene
        let snippet: String
        let time: TimeInterval?
    }

    struct SearchFilter: Equatable {
        var scene: Scene?
        var person: String?
        /// 只看最近多少天，nil 是不限。
        var days: Int?
        var isEmpty: Bool { scene == nil && person == nil && days == nil }
    }

    var allPeople: [String] {
        Dictionary(recordings.flatMap(\.people).map { ($0, 1) }, uniquingKeysWith: +).sorted { $0.value > $1.value }.map(\.key)
    }

    /// 在标题、摘要、要点和文字稿里找，可以再按场景、人物、时间收窄。
    /// 文字稿的命中带时间，可以直接跳过去听。关键词留空时列出符合筛选条件的录音。
    func search(_ query: String, filter: SearchFilter = SearchFilter()) -> [SearchHit] {
        let words = query.split(separator: " ").map(String.init)
        guard !words.isEmpty || !filter.isEmpty else { return [] }
        let since = filter.days.map { Calendar.current.date(byAdding: .day, value: -$0, to: Calendar.current.startOfDay(for: .now))! }
        var hits: [SearchHit] = []
        for r in knowledgeRecordings {
            let scene = r.scene ?? .other
            if let s = filter.scene, s != scene { continue }
            if let p = filter.person, !(r.people.contains(p) || (r.transcript ?? "").contains(p)) { continue }
            if let since, (r.date ?? .distantPast) < since { continue }
            if words.isEmpty {
                hits.append(SearchHit(id: "\(r.id)", recordingID: r.id, title: r.displayTitle, scene: scene,
                                      snippet: r.summary ?? String((r.transcript ?? "").prefix(80)), time: nil))
                continue
            }
            // 多个词要求都在这条录音里出现，再把每处命中列出来
            let whole = [r.displayTitle, r.summary ?? "", r.sections.flatMap(\.items).joined(separator: " "), r.transcript ?? "",
                         r.people.joined(separator: " "), r.tags.joined(separator: " ")].joined(separator: " ")
            guard words.allSatisfy({ whole.range(of: $0, options: .caseInsensitive) != nil }) else { continue }
            func add(_ text: String, _ key: String, time: TimeInterval? = nil) {
                guard let range = words.lazy.compactMap({ text.range(of: $0, options: .caseInsensitive) }).first else { return }
                let from = text.index(range.lowerBound, offsetBy: -30, limitedBy: text.startIndex) ?? text.startIndex
                let to = text.index(range.upperBound, offsetBy: 50, limitedBy: text.endIndex) ?? text.endIndex
                hits.append(SearchHit(id: "\(r.id)-\(key)", recordingID: r.id, title: r.displayTitle, scene: scene,
                                      snippet: (from > text.startIndex ? "…" : "") + text[from..<to] + (to < text.endIndex ? "…" : ""), time: time))
            }
            let before = hits.count
            add(r.displayTitle, "title")
            if let s = r.summary { add(s, "summary") }
            for sec in r.sections { for (n, item) in sec.items.enumerated() { add(item, "\(sec.heading)\(n)") } }
            for seg in r.segments { add(seg.text, "seg\(seg.start)", time: seg.start) }
            if hits.count == before, r.segments.isEmpty, let t = r.transcript { add(t, "text") }
        }
        return hits
    }

    func loadDigests() {
        digests = DailyDigest.loadAll(in: dataRoot)
    }

    /// 汇总当日已分析的非素材个人录音，生成独立存储的「今日数字人生复盘」。
    func generateDailyDigest(for date: Date = .now) async {
        let dayKey = DailyDigest.key(for: date)
        guard analysisAvailable, generatingDigestDay == nil else { return }
        let cal = Calendar.current
        let todays = recordings.filter { r in
            guard let d = r.date, cal.isDate(d, inSameDayAs: date), r.isAnalyzed, !r.isMaterial, !r.isDictation else { return false }
            return (r.summary ?? "").count > 4
        }.sorted { ($0.date ?? .distantPast) < ($1.date ?? .distantPast) }
        guard !todays.isEmpty else {
            problem = Problem(title: String(localized: "今天还没有可复盘的录音"),
                              detail: String(localized: "先整理一条今天录的、非素材的录音，再来生成今日复盘。"))
            return
        }
        generatingDigestDay = dayKey
        defer { generatingDigestDay = nil }
        let material = todays.map { r in
            let facts = r.sections.filter { $0.kind == .fact }.flatMap(\.items).joined(separator: "；")
            let reflections = r.sections.filter { $0.kind == .reflection || $0.kind == .advice }.flatMap(\.items).joined(separator: "；")
            return "《\(r.displayTitle)》\n事实：\(r.summary ?? "")\(facts.isEmpty ? "" : "；\(facts)")\nAI 视角：\(reflections)"
        }.joined(separator: "\n\n")
        let ids = todays.map(\.id)
        do {
            let outcome: (String, LLMTokenUsage, LLMConfig) = try await withLLM(tier: .primary) { config in
                let system = """
                你是克制的私人复盘顾问。只基于下面今天自己的录音记录，用简体中文输出一个 JSON 对象：
                今日一句话总结、关键事件脉络、有效决策与认知沉淀、跨对话观察到的模式与盲区建议、明日改善聚焦。
                信息不足就留空数组，不要编造，不说教。事实与 AI 观察分开写。
                {"headline":"一句话总结","timeline":[],"highlights":[],"blindSpotsAndAdvice":[],"focusTomorrow":[]}
                """
                let res = try await Analyzer.chatDetailed(config, system: system, user: material, json: true)
                return (res.content, res.usage, config)
            }
            let digest = try DailyDigest.parse(outcome.0, dayKey: dayKey, recordingIDs: ids,
                                               source: outcome.2.model, tokens: outcome.1.totalTokens)
            // 先落盘成功，再更新内存卡片并提示；写失败时旧复盘保持可读、卡片不变。
            guard DailyDigest.save(digest, in: dataRoot) else {
                problem = Problem(title: String(localized: "今日复盘没能保存"),
                                  detail: String(localized: "原来的复盘还在。检查磁盘空间后再试一次。"), action: .settings)
                return
            }
            digests[dayKey] = digest
            recordLLMUsage(task: .analyzeFinal, tier: .primary, config: outcome.2, recordingID: nil, usage: outcome.1)
            addLog("今日数字人生复盘已生成：\(dayKey)")
            toast("sparkles", String(localized: "今日复盘生成好了"))
        } catch {
            problem = Problem(title: String(localized: "今日复盘没生成"), detail: error.localizedDescription, action: .settings)
        }
    }

    /// 问知识库：先按问题里的字词把相关的录音挑出来，再让分析模型只根据这些材料回答。
    func ask(_ question: String) {
        guard analysisAvailable, !asking else { return }
        let q = question.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return }
        let grams = Self.bigrams(q)
        let ranked = knowledgeRecordings.filter { $0.isAnalyzed || $0.isDictation }.map { r -> (Recording, Int) in
            let body = [r.displayTitle, r.summary ?? "", r.sections.flatMap(\.items).joined(separator: " "),
                        r.tags.joined(separator: " "), r.transcript ?? ""].joined(separator: " ")
            return (r, grams.reduce(0) { $0 + (body.contains($1) ? 1 : 0) })
        }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }.prefix(6)
        // 「最近聊了什么」「还有哪些没做的事」这类问题不带具体的词，按字面找不到：把最近的几条也带上
        let general = ["最近", "这几天", "这周", "本周", "今天", "昨天", "哪些", "总结", "待办", "没做", "答应"].contains { q.contains($0) }
        var picked = ranked.map(\.0)
        if general || picked.isEmpty {
            for r in knowledgeRecordings.filter({ $0.isAnalyzed || $0.isDictation }).prefix(8) where !picked.contains(where: { $0.id == r.id }) && picked.count < 8 { picked.append(r) }
        }
        guard !picked.isEmpty else { answer = String(localized: "记录里没有找到和这个问题相关的内容。"); answerSources = []; return }

        asking = true; answer = nil
        let context = picked.map { r in
            (title: r.displayTitle + (r.date.map { "（" + $0.formatted(date: .abbreviated, time: .omitted) + "）" } ?? ""),
             text: [r.summary ?? "", r.sections.map { "\($0.heading)：" + $0.items.joined(separator: "；") }.joined(separator: "\n"),
                    r.todos.isEmpty ? "" : "待办：" + r.todos.map { ($0.done ? "（已完成）" : "（未完成）") + $0.text }.joined(separator: "；"),
                    String((r.transcript ?? "").prefix(1500))].joined(separator: "\n"))
        }
        // 今日/近期复盘也作为独立材料进入问答上下文，和 NoteSection 的事实/AI 视角一起被检索。
        let digestContext = digests.values.sorted { $0.dayKey > $1.dayKey }.prefix(3).map { d in
            (title: String(localized: "每日复盘") + " \(d.dayKey)",
             text: "\(d.headline)\n脉络：\(d.timeline.joined(separator: "；"))\n盲区：\(d.blindSpotsAndAdvice.joined(separator: "；"))")
        }
        let combined = context + digestContext
        answerSources = picked.map(\.id)
        Task {
            defer { asking = false }
            let targetID = picked.count == 1 ? picked[0].id : nil
            do {
                answer = try await withLLM(task: .ask, tier: .primary, recordingID: targetID) { config in
                    let res = try await Analyzer.answerDetailed(question: q, context: combined, config: config)
                    return (res.content, res.usage)
                }
            } catch { answer = nil; notice = error.localizedDescription }
            if worker == nil { await LocalLLM.shared.stop() }
        }
    }

    nonisolated static func bigrams(_ text: String) -> Set<String> {
        let chars = Array(text.filter { !$0.isWhitespace && !$0.isPunctuation })
        guard chars.count >= 2 else { return chars.isEmpty ? [] : [String(chars)] }
        return Set((0..<(chars.count - 1)).map { String(chars[$0...($0 + 1)]) })
    }

    // MARK: 导出

    func markdown(_ r: Recording) -> String {
        var md = "---\n"
        if let d = r.date { md += "date: \(d.formatted(.iso8601.year().month().day()))\n" }
        md += "scene: \((r.scene ?? .other).name)\n"
        md += "duration: \(clock(r.duration))\n"
        if !r.tags.isEmpty { md += "tags: [\(r.tags.joined(separator: ", "))]\n" }
        if !r.people.isEmpty { md += "people: [\(r.people.joined(separator: ", "))]\n" }
        md += "---\n\n# \(r.displayTitle)\n\n"
        if let s = r.summary {
            md += "## \(r.isMaterial ? String(localized: "核心观点") : String(localized: "核心脉络"))\n\n\(s)\n\n"
        }
        func write(_ title: String, _ kind: NoteSection.Kind) {
            let sections = r.sections.filter { $0.kind == kind }
            guard !sections.isEmpty else { return }
            md += "## \(title)\n\n"
            for sec in sections { md += "### \(sec.heading)\n\n" + sec.items.map { "- \($0)" }.joined(separator: "\n") + "\n\n" }
        }
        write(String(localized: "事实与要点"), .fact)
        write(String(localized: "原话金句"), .quote)
        write(String(localized: "复盘与 AI 视角"), .reflection)
        write(String(localized: "复盘与 AI 视角 · 改善建议"), .advice)
        if !r.todos.isEmpty { md += "## " + String(localized: "待办") + "\n\n" + r.todos.map { "- [\($0.done ? "x" : " ")] \($0.text)" }.joined(separator: "\n") + "\n\n" }
        if !r.segments.isEmpty {
            md += "## " + String(localized: "文字稿") + "\n\n" + r.segments.map { "**\(clock($0.start))** \($0.text)" }.joined(separator: "\n\n") + "\n"
        }
        return md
    }

    #if os(macOS)
    /// 把整理过的录音各存成一个 Markdown 文件，可以直接放进 Obsidian 之类的笔记库。
    func exportMarkdown(_ items: [Recording]) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.prompt = String(localized: "导出到这里")
        if !settings.exportFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: settings.exportFolder) }
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        settings.exportFolder = folder.path
        var written = 0
        for r in items {
            let day = r.date.map { $0.formatted(.iso8601.year().month().day()) + " " } ?? ""
            let safe = (day + r.displayTitle).map { "/:\\?%*|\"<>".contains($0) ? "-" : $0 }
            let url = folder.appendingPathComponent(String(safe) + ".md")
            if (try? markdown(r).write(to: url, atomically: true, encoding: .utf8)) != nil { written += 1 }
        }
        toast("checkmark.circle.fill", String(localized: "已导出 \(written) 个文件到「\(folder.lastPathComponent)」"))
    }
    #endif

    /// 重点标记落在哪几句话上。
    nonisolated static func markedSentences(_ r: Recording) -> [String] {
        guard !r.marks.isEmpty, !r.segments.isEmpty else { return [] }
        var picked: [TimeInterval] = []
        for m in r.marks {
            let seg = r.segments.last { $0.start <= m } ?? r.segments[0]
            if !picked.contains(seg.start) { picked.append(seg.start) }
        }
        return r.segments.filter { picked.contains($0.start) }.map { $0.clean ?? $0.text }
    }

    // MARK: 实时转写

    /// 开始录音时调用：让录音豆边录边把声音传过来，攒够一句就转成字。
    /// 这只是给现场看的即时字幕；录音结束后仍会下载完整音频，再整体转写、整理一遍，以那一份为准。
    func beginLiveTranscript(reset: Bool = true) {
        refreshASRAvailability()
        guard settings.liveTranscribe, asrAvailable, encryptionReady, pull == nil, live == nil else {
            liveNote = settings.liveTranscribe && !asrAvailable ? String(localized: "还没有转写模型，这次不能实时出字。") : nil
            return
        }
        var capture = LiveCapture()
        capture.scratch = false
        // 暂停过的录音再开始，是接着同一条录，设备不会再报编号，直接向它要实时声音
        if currentDeviceFile != 0, !scratchFiles.contains(currentDeviceFile) {
            capture.fileID = currentDeviceFile
            send(Command.pullFile(currentDeviceFile, offset: 0, realtime: true))
        }
        live = capture
        if reset { liveSegments = []; liveLevels = []; liveLevelTotal = 0 }
        livePending = 0
        liveNote = nil
        liveActive = true
        let server = settings.llamaServerPath
        // 音量单独算，五分之一秒一次：转写一句要好几秒，波形不能跟着停
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            var cursor: UInt32?
            while let self, self.liveActive, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                await self.meterStep(&cursor)
            }
        }
        liveTask?.cancel()
        liveTask = Task { [weak self] in
            await QwenASR.shared.warmUp(serverPath: server)
            var cursor: UInt32?            // 下一段从哪一帧开始
            var origin: UInt32?            // 这次录音收到的第一帧，用来算时间
            while let self, self.liveActive, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(700))
                let flush = self.liveFlush
                if flush { try? await Task.sleep(for: .milliseconds(500)); self.liveFlush = false }
                await self.liveStep(cursor: &cursor, origin: &origin, final: flush)
            }
            await self?.liveStep(cursor: &cursor, origin: &origin, final: true)
        }
    }

    /// 停止录音时调用：把最后没出完的那一段补上。
    func endLiveTranscript() async {
        guard liveActive else { return }
        // 等最后一点声音传到
        try? await Task.sleep(for: .milliseconds(600))
        liveActive = false
        await liveTask?.value
        liveTask = nil
        live = nil
        livePending = 0
        if worker == nil { await QwenASR.shared.stop() }
    }

    /// 把新到的声音换算成音量，接到波形后面。
    private func meterStep(_ cursor: inout UInt32?) async {
        guard let capture = live, let first = capture.firstSequence else { return }
        var start = cursor ?? first
        // 丢了的帧等一秒还不来，就跳过去，别让波形卡死在那
        if capture.frames[start] == nil, let next = capture.frames.keys.filter({ $0 > start }).min(),
           (capture.frames.keys.max() ?? 0) > start + 50 { start = next }
        var frames = Data()
        var n: UInt32 = 0
        while n < 500, let f = capture.frames[start + n] { frames.append(contentsOf: f); n += 1 }
        n -= n % 5                                   // 五帧正好 0.1 秒，一个音量值
        guard n > 0 else { cursor = start; return }
        let chunk = frames.prefix(Int(n) * 160)
        let samples = await Task.detached { Self.decodeFrames(Data(chunk)) }.value
        cursor = start + n
        guard let samples, !samples.isEmpty, liveActive else { return }
        let levels = Self.levels(samples)
        liveLevels = Array((liveLevels + levels).suffix(240))
        liveLevelTotal += levels.count
    }

    /// 看看攒下的声音够不够切一段：说话停顿了，或者已经攒了 12 秒，就转成字。
    private func liveStep(cursor: inout UInt32?, origin: inout UInt32?, final: Bool) async {
        guard let capture = live, let first = capture.firstSequence else { return }
        if cursor == nil { cursor = first; origin = first }
        guard let start = cursor, let base = origin else { return }
        var frames = Data()
        var n: UInt32 = 0
        while let f = capture.frames[start + n] { frames.append(contentsOf: f); n += 1 }
        livePending = Double(n) * 0.02
        guard n >= 10 else { return }

        let samples = await Task.detached { Self.decodeFrames(frames) }.value
        guard let samples, !samples.isEmpty else { cursor = start + n; return }
        guard n >= (final ? 15 : 100) else { return }          // 不到 2 秒先不切（收尾时 0.3 秒也算）

        // 找一个停顿来切：在停顿处断句，字幕才是一句一句的，不会把话拦腰截断。
        // 找不到停顿就继续攒；攒满 12 秒还没有，就在最后几秒里最安静的地方切。
        let cut: Int
        if final {
            cut = Int(n)
        } else if let pause = Self.lastPause(in: samples, forced: n >= 600) {
            cut = min(pause, Int(n))
        } else {
            return
        }
        guard cut > 0 else { return }
        let piece = Array(samples.prefix(cut * 320))

        cursor = start + UInt32(cut)
        if var kept = live {                                                  // 用过的声音不留着占内存
            kept.frames = kept.frames.filter { $0.key >= start + UInt32(cut) }
            live = kept
        }
        livePending = Double(Int(n) - cut) * 0.02
        guard Self.hasSpeech(piece) else { return }                         // 这一段没人说话，不送去识别
        guard let text = try? await QwenASR.shared.transcribe(samples: piece, serverPath: settings.llamaServerPath),
              !text.isEmpty, !Self.isFiller(text) else { return }
        liveSegments.append(Segment(start: Double(start - base) * 0.02, text: applyVocabulary(text)))
        addLog("实时转写 [\(clock(Double(start - base) * 0.02))] \(cut) 帧：\(text)")
    }

    /// 在一段声音里找最后一个停顿，返回它所在的帧号（每帧 20 毫秒）；没有就返回 nil。
    /// 「停顿」的标准跟着这段声音自己的音量走：连续 0.3 秒明显比说话时安静。
    /// 房间里有底噪也能用，因为比的是相对音量，不是绝对值。
    nonisolated static func lastPause(in samples: [Float], forced: Bool) -> Int? {
        let frame = 320, span = 15                      // 20 毫秒一帧，停顿至少 15 帧
        let count = samples.count / frame
        guard count > 75 + span else { return nil }     // 至少先攒 1.5 秒
        var energy = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var e: Float = 0
            for j in (i * frame)..<((i + 1) * frame) { e += samples[j] * samples[j] }
            energy[i] = (e / Float(frame)).squareRoot()
        }
        let speech = energy.sorted()[count * 8 / 10]    // 这段里「说话时」的音量
        guard speech > 0.002 else { return forced ? count : nil }
        // 滑动窗口算每 0.3 秒的平均音量
        var window = energy[0..<span].reduce(0, +)
        var smooth = [Float](repeating: 0, count: count - span + 1)
        smooth[0] = window / Float(span)
        for i in 1..<smooth.count {
            window += energy[i + span - 1] - energy[i - 1]
            smooth[i] = window / Float(span)
        }
        let from = 75
        // 留出最后 0.2 秒不看：那里可能只是还没说完的换气
        let to = smooth.count - 10
        guard to > from else { return nil }
        if let i = (from..<to).last(where: { smooth[$0] < speech * 0.3 }) { return i + span / 2 }
        guard forced else { return nil }
        // 没有明显停顿：在后三分之一里挑最安静的地方
        let begin = max(from, count * 2 / 3)
        guard begin < to else { return count }
        let quietest = (begin..<to).min { smooth[$0] < smooth[$1] } ?? to
        return quietest + span / 2
    }

    /// 这一段里有没有人说话。安静的房间也有底噪，模型在纯底噪上会凭空编出「啊」「嗯」。
    /// 判断方法：最响的那部分要明显比最安静的那部分响，而且绝对音量够大。
    nonisolated static func hasSpeech(_ samples: [Float], profile: RecordingAudioProfile? = nil) -> Bool {
        let frame = 320, count = samples.count / frame
        guard count >= 10 else { return false }
        // 有全篇参考电平时用它判断；短片段仍用下面的能量比例，避免误杀单字回答。
        if samples.count >= 16_000, !SpeechQuality.passes(samples, gate: .asr, profile: profile) { return false }
        var energy = [Float](repeating: 0, count: count)
        for i in 0..<count {
            var e: Float = 0
            for j in (i * frame)..<((i + 1) * frame) { e += samples[j] * samples[j] }
            energy[i] = (e / Float(frame)).squareRoot()
        }
        energy.sort()
        let loud = energy[count * 9 / 10], quiet = energy[count / 5]
        // 比例放得宽一点：商场这种吵的地方，人声和底噪的差距没那么大。纯语气词的结果后面还会再滤一次
        return loud > 0.005 && loud > quiet * 1.8
    }

    /// 只有一两个语气词的结果不要。
    nonisolated static func isFiller(_ text: String) -> Bool {
        let core = text.filter { !$0.isPunctuation && !$0.isWhitespace }
        return core.count <= 2 && core.allSatisfy { "啊嗯呃哦唉哎嘿噢额".contains($0) }
    }

    // MARK: 调试

    /// 试探设备有没有「结束录音」的指令。官方客户端只用到 1（继续）和 2（暂停）。
    /// 设备上报的状态里有 0 代表「已停止」，所以先试 0，再试 3。每试一个就看设备的回应和当前文件有没有变。
    func probeStopCommand() {
        guard link == .ready else { return }
        Task {
            for op in [UInt8(0), 3] {
                addLog("试探：发送录音控制参数 \(op)")
                send(Frame.encode(type: 0x18, id: 0x82, payload: [op]))
                try? await Task.sleep(for: .seconds(2))
                send(Command.deviceInfo())
                try? await Task.sleep(for: .seconds(1))
                refreshFiles()
                try? await Task.sleep(for: .seconds(2))
                addLog("试探：参数 \(op) 之后，设备的当前文件 = \(currentDeviceFile)，录音中 = \(info?.recording == true)")
                if currentDeviceFile == 0 { addLog("试探：当前文件已清空，参数 \(op) 看起来能结束录音"); break }
            }
        }
    }

    /// 每 0.1 秒一个音量值（0…1 之间，做过压缩，小声也看得见起伏）。
    nonisolated static func levels(_ samples: [Float]) -> [Float] {
        let step = 1600
        return stride(from: 0, to: samples.count - step + 1, by: step).map { i in
            var e: Float = 0
            for j in i..<(i + step) { e += samples[j] * samples[j] }
            return min(1, (e / Float(step)).squareRoot().squareRoot() * 2.2)
        }
    }

    /// 给已经录好的录音算一条波形，用在播放条上（分块扫描并带缓存）。
    nonisolated static func waveform(of url: URL, bars: Int = 160) -> [Float] {
        AudioStream.waveform(of: url, bars: bars)
    }

    // MARK: 改写

    /// 把一条录音改写成口播稿、文章等。素材优先用润色过的文字稿。
    func rewrite(_ id: UInt32, template: RewriteTemplate, extra: String) {
        guard let rec = recordings.first(where: { $0.id == id }), !rewriting.contains(id), analysisAvailable else { return }
        let body = rec.segments.isEmpty ? (rec.transcript ?? "") : rec.segments.map { $0.clean ?? $0.text }.joined(separator: "\n")
        guard !body.isEmpty else { return }
        let material = "标题：\(rec.displayTitle)\n" + (rec.summary.map { "摘要：\($0)\n" } ?? "") + "\n内容：\n" + body
        var instruction = template.prompt
        let more = extra.trimmingCharacters(in: .whitespacesAndNewlines)
        if !more.isEmpty { instruction += (instruction.isEmpty ? "" : "\n另外：") + more }
        guard !instruction.isEmpty else { toast("pencil", String(localized: "先写下你想把它改成什么样")); return }
        rewriting.insert(id)
        let profession = settings.profession
        let finalInstruction = instruction
        Task {
            defer { rewriting.remove(id) }
            do {
                let text = try await withLLM(task: .rewrite, tier: .primary, recordingID: id) { config in
                    let res = try await Analyzer.rewriteDetailed(material: material, instruction: finalInstruction, profession: profession, config: config)
                    return (res.content, res.usage)
                }
                if let i = recordings.firstIndex(where: { $0.id == id }) {
                    recordings[i].rewrites.insert(Rewrite(name: template == .custom ? String(localized: "自定义") : template.name, text: text), at: 0)
                    saveLibrary()
                }
                if worker == nil { await LocalLLM.shared.stop() }
            } catch {
                problem = Problem(title: String(localized: "这次改写没成功"), detail: error.localizedDescription + String(localized: "\n检查一下设置里的分析模型。"), action: .settings)
            }
        }
    }

    func addVideo(_ id: UInt32, _ clip: VideoClip) {
        guard let i = index(id) else { return }
        recordings[i].videos.insert(clip, at: 0)
        saveLibrary()
    }

    /// 旧版交付的成片没有封面：打开时补一张。
    func setVideoCover(_ id: UInt32, _ video: UUID, cover: String) {
        guard let i = index(id), let n = recordings[i].videos.firstIndex(where: { $0.id == video }) else { return }
        recordings[i].videos[n].cover = cover
        saveLibrary()
    }

    func deleteVideo(_ id: UInt32, _ video: UUID) {
        guard let i = index(id), let n = recordings[i].videos.firstIndex(where: { $0.id == video }) else { return }
        let clip = recordings[i].videos[n]
        if !clip.file.isEmpty { try? FileManager.default.trashItem(at: folder.appendingPathComponent(clip.file), resultingItemURL: nil) }
        if let cover = clip.cover { try? FileManager.default.removeItem(at: folder.appendingPathComponent(cover)) }
        recordings[i].videos.remove(at: n)
        saveLibrary()
    }

    func deleteRewrite(_ id: UInt32, _ rewrite: UUID) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].rewrites.removeAll { $0.id == rewrite }
        saveLibrary()
    }

    nonisolated static func decodeFrames(_ raw: Data) -> [Float]? {
        let wav = FileManager.default.temporaryDirectory.appendingPathComponent("beanpod-live-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wav) }
        guard (try? OpusDecoder.writeWAV(packets: OggOpus.frames(fromRaw: raw), to: wav)) != nil else { return nil }
        return try? QwenASR.loadMono16k(wav)
    }

    // MARK: 对外接口

    static let mcpPort = 8791
    static var mcpAddress: String { "http://127.0.0.1:\(mcpPort)/mcp" }
    #if os(macOS)
    static var cliPath: String { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/beanpod").path }
    /// App 包里带的那份（Contents/Helpers/beanpod）。
    static var bundledCLI: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/beanpod")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    var mcpMaskedAddress: String { "\(Self.mcpAddress)?token=••••••••" }

    func mcpToken(createIfMissing: Bool = false) -> String {
        let existing = Keychain.get("mcpToken")
        if MCPHTTPPolicy.isValidTokenFormat(existing) { return existing }
        guard createIfMissing else { return "" }
        let fresh = MCPHTTPPolicy.generateToken()
        guard Keychain.set(fresh, for: "mcpToken") else {
            addLog("无法将本机 HTTP MCP 令牌存入钥匙串")
            return ""
        }
        return fresh
    }

    func mcpAuthenticatedAddress() -> String? {
        let token = mcpToken(createIfMissing: true)
        guard !token.isEmpty else { return nil }
        return "\(Self.mcpAddress)?token=\(token)"
    }

    func setHTTPMCPEnabled(_ enabled: Bool) {
        settings.httpMCPEnabled = enabled
        if enabled { startMCPServer() } else { stopMCPServer() }
    }

    @discardableResult
    func rotateMCPToken() -> Bool {
        let fresh = MCPHTTPPolicy.generateToken()
        guard Keychain.set(fresh, for: "mcpToken") else {
            addLog("重置本机 HTTP MCP 令牌失败")
            return false
        }
        addLog("已重置本机 HTTP MCP 令牌")
        if settings.httpMCPEnabled {
            stopMCPServer()
            startMCPServer()
        }
        return true
    }

    /// 把 App 自带的命令行工具装到 ~/.local/bin/beanpod（AI 助手的 MCP 配置指向这里）。
    /// 没装或和自带的不一样（App 升级了）才复制。要先删再拷：原地覆盖会让新文件一启动就被系统杀掉。
    @discardableResult
    func installCLI() -> Bool {
        guard let src = Self.bundledCLI else { return FileManager.default.isExecutableFile(atPath: Self.cliPath) }
        let fm = FileManager.default
        let dst = URL(fileURLWithPath: Self.cliPath)
        if fm.contentsEqual(atPath: src.path, andPath: dst.path) { return true }
        do {
            try fm.createDirectory(at: dst.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: dst.path) { try fm.removeItem(at: dst) }
            try fm.copyItem(at: src, to: dst)
            addLog("命令行工具已装到 \(Self.cliPath)")
            return true
        } catch {
            addLog("命令行工具没装上：\(error.localizedDescription)")
            return false
        }
    }

    func stopMCPServer() {
        guard let proc = mcpServerProcess else {
            mcpServerRunning = false
            return
        }
        mcpServerProcess = nil
        mcpServerRunning = false
        if proc.isRunning { proc.terminate() }
        addLog("已关闭本机 MCP 网址入口")
    }

    /// 豆仓开着且用户开启开关时，才在 127.0.0.1 启动带令牌鉴权的 HTTP MCP 入口。
    func startMCPServer() {
        stopMCPServer()
        guard FileManager.default.isExecutableFile(atPath: Self.cliPath) else { return }
        let token = mcpToken(createIfMissing: true)
        guard MCPHTTPPolicy.isValidTokenFormat(token) else { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: Self.cliPath)
        p.arguments = ["serve", "--port", String(Self.mcpPort), "--parent-pid", String(ProcessInfo.processInfo.processIdentifier)]
        var env = ProcessInfo.processInfo.environment
        env["BEANPOD_MCP_TOKEN"] = token
        p.environment = env
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor [weak self] in
                if self?.mcpServerProcess === proc {
                    self?.mcpServerProcess = nil
                    self?.mcpServerRunning = false
                }
            }
        }
        do {
            try p.run()
            mcpServerProcess = p
            mcpServerRunning = true
            addLog("MCP 网址入口已启动：\(Self.mcpAddress)（已启用本机令牌鉴权）")
        } catch {
            addLog("MCP 网址入口没启动起来：\(error.localizedDescription)")
        }
    }
    #endif

    // MARK: 导入

    #if os(macOS)
    /// 让用户挑音频或文字文件导进来。原文件不动。（手机上用系统的文件选择器，在界面那边。）
    func chooseFilesToImport() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.audio, .movie, .plainText, .text]
        panel.prompt = String(localized: "导入")
        panel.message = String(localized: "选择录音文件（m4a、mp3、wav 等）或文字文件，豆仓会转写并整理。")
        guard panel.runModal() == .OK else { return }
        panel.urls.forEach { importFile($0, consume: false) }
    }
    #endif

    /// 有了分析模型之后，把之前只按关键词粗分过类的录音补上完整纪要。
    func upgradeRoughNotes() {
        guard analysisAvailable else { return }
        recordings.filter { $0.transcript != nil && ($0.analyzedBy == nil || $0.analyzedBy == "关键词规则") && stages[$0.id] == nil && !$0.isDictation }
            .forEach { process($0.id) }
    }

    var roughCount: Int { recordings.filter { $0.transcript != nil && $0.analyzedBy == "关键词规则" && !$0.isDictation }.count }

    // MARK: 收件箱

    /// 别的工具（命令行、MCP、微信机器人）往这个文件夹里放音频或文字，豆仓自动收进来整理。
    var inboxFolder: URL { folder.deletingLastPathComponent().appendingPathComponent("Inbox", isDirectory: true) }

    func watchInbox() {
        try? FileManager.default.createDirectory(at: inboxFolder, withIntermediateDirectories: true)
        Task { [weak self] in
            while let self {
                self.drainInbox()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func drainInbox() {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: inboxFolder, includingPropertiesForKeys: [.contentModificationDateKey]) else { return }
        for file in files where !file.lastPathComponent.hasPrefix(".") {
            // 还在写入或正在后台导入的文件先不碰：两秒内改过的等下一轮
            guard !importingFiles.contains(file.standardizedFileURL.path) else { continue }
            let modified = (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            guard Date.now.timeIntervalSince(modified) > 2, !file.hasDirectoryPath else { continue }
            importFile(file)
        }
    }

    func allocateRecordingID(near date: Date = .now) -> UInt32 {
        var id = UInt32(max(0, date.timeIntervalSince1970))
        while recordings.contains(where: { $0.id == id })
            || trash.contains(where: { $0.recording.id == id })
            || reservedImportIDs.contains(id) {
            id += 1
        }
        reservedImportIDs.insert(id)
        return id
    }

    /// consume：处理完把原文件删掉。收件箱里的文件是这样；用户自己选的文件不动它。
    func importFile(_ file: URL, consume: Bool = true, processNow: Bool = true, securityScoped: Bool = false) {
        let granted = securityScoped ? file.startAccessingSecurityScopedResource() : false
        Task {
            defer { if granted { file.stopAccessingSecurityScopedResource() } }
            _ = await self.importFileAsync(file, consume: consume, processNow: processNow)
        }
    }

    @discardableResult
    func importFileAsync(_ file: URL, consume: Bool = true, processNow: Bool = true,
                         recordFailure: Bool = true, onProgress: (@Sendable (Double?) -> Void)? = nil) async -> UInt32? {
        let key = file.standardizedFileURL.path
        guard importingFiles.insert(key).inserted else { return nil }
        importingCount += 1
        defer {
            importingFiles.remove(key)
            importingCount = max(0, importingCount - 1)
        }

        let ext = file.pathExtension.lowercased()
        // 文件名前面的「时间戳-」是命令行加的防重名前缀，标题里不要
        var name = file.deletingPathExtension().lastPathComponent
        if let dash = name.firstIndex(of: "-"), name[..<dash].allSatisfy(\.isNumber) { name = String(name[name.index(after: dash)...]) }

        if ["md", "txt"].contains(ext) {
            let rawText: String? = await Task.detached(priority: .userInitiated) {
                try? String(contentsOf: file, encoding: .utf8)
            }.value
            guard var text = rawText else { reject(file, String(localized: "读不出文字"), consume); return nil }
            var title: String?
            if text.hasPrefix("# "), let end = text.firstIndex(of: "\n") {
                title = String(text[text.index(text.startIndex, offsetBy: 2)..<end]).trimmingCharacters(in: .whitespaces)
                text = String(text[end...])
            }
            text = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { reject(file, String(localized: "内容是空的"), consume); return nil }
            let id = allocateRecordingID()
            defer { reservedImportIDs.remove(id) }
            var rec = Recording(id: id, size: UInt32(text.utf8.count), date: .now, duration: 0)
            rec.downloaded = true; rec.textOnly = true; rec.origin = "文字笔记"
            rec.title = title; rec.transcript = text; rec.transcribedBy = "外部文字"
            recordings.insert(rec, at: 0)
            if consume { try? FileManager.default.removeItem(at: file) }
            addLog("导入文字笔记 \(id)")
            saveLibrary()
            if processNow { process(id) }
            return id
        }

        let id = allocateRecordingID()
        defer { reservedImportIDs.remove(id) }
        let dest = wavURL(id)
        // 创建、更新、清理必须用同一个 id：直接复用 ImportJob 自带的 id。
        let importJob = ImportJob(name: name, url: file)
        let jobID = importJob.id
        importJobs.append(importJob)
        defer { importJobs.removeAll { $0.id == jobID } }
        let report: @Sendable (Double?) -> Void = { [weak self] p in
            Task { @MainActor in
                if let k = self?.importJobs.firstIndex(where: { $0.id == jobID }) {
                    let previous = self?.importJobs[k].progress
                    self?.importJobs[k].progress = ProgressGate.apply(p, after: previous)
                    if p == nil { self?.importJobs[k].phase = "正在转换音频格式（等待模型/工具）" }
                }
            }
            onProgress?(p)
        }
        if !consume {
            toast("arrow.down.doc", String(localized: "正在后台导入「\(file.lastPathComponent)」…"))
        }
        do {
            let result = try await Task.detached(priority: .userInitiated) {
                try AudioStream.transcodeToMono16kWAV(from: file, to: dest, minSamples: 1601, onProgress: report)
            }.value
            var rec = Recording(id: id, size: UInt32(clamping: result.byteSize), date: .now, duration: result.duration)
            rec.downloaded = true; rec.origin = "导入的音频"; rec.title = name
            recordings.insert(rec, at: 0)
            if consume { try? FileManager.default.removeItem(at: file) }
            addLog("导入音频 \(file.lastPathComponent) → \(id)")
            saveLibrary()
            if processNow, settings.autoProcess { process(id) }
            return id
        } catch AudioStreamError.writeFailed, AudioStreamError.wavTooLarge {
            try? FileManager.default.removeItem(at: dest)
            reject(file, String(localized: "写不进磁盘"), consume, recordFailure: recordFailure)
            return nil
        } catch {
            try? FileManager.default.removeItem(at: dest)
            reject(file, String(localized: "不是能识别的音频"), consume, recordFailure: recordFailure)
            return nil
        }
    }

    /// 处理不了的文件挪到「没能导入」里，不删，也不反复重试。
    private func reject(_ file: URL, _ why: String, _ consume: Bool = true, recordFailure: Bool = true) {
        var retryURL = file
        if consume {
            let dir = inboxFolder.appendingPathComponent("没能导入", isDirectory: true)
            let rejected = dir.appendingPathComponent(file.lastPathComponent)
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                try FileManager.default.moveItem(at: file, to: rejected)
                retryURL = rejected
            } catch {
                addLog("收件箱：无法移走未导入的文件（错误代码 \((error as NSError).code)）")
            }
        }
        let title = String(localized: "「\(file.lastPathComponent)」没能导入")
        problem = Problem(title: title, detail: why)
        if recordFailure {
            recordTaskFailure(TaskFailure(kind: .fileImport, title: file.lastPathComponent, message: why,
                                          filePath: retryURL.path))
        }
    }

    /// 系统能直接解的格式自己解；解不了的（ogg、amr、微信的 silk 等）交给 ffmpeg，没装 ffmpeg 就放弃。
    nonisolated static func decodeAnyAudio(_ url: URL) -> [Float]? {
        if let s = try? QwenASR.loadMono16k(url) { return s }
        #if os(macOS)
        guard let ffmpeg = ["/opt/homebrew/bin/ffmpeg", "/usr/local/bin/ffmpeg"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: ffmpeg)
        p.arguments = ["-v", "error", "-y", "-i", url.path, "-ar", "16000", "-ac", "1", tmp.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        p.waitUntilExit()
        return p.terminationStatus == 0 ? try? QwenASR.loadMono16k(tmp) : nil
        #else
        return nil      // 手机上没有 ffmpeg，系统解不了的格式就放弃
        #endif
    }

    // MARK: 模型下载

    /// 转写模型：Qwen3‑ASR 0.6B（约 1 GB），固定版本，SHA‑256 校验。
    static let asrFiles = [
        ModelFile(name: QwenASR.projectorName, repo: "ggml-org/Qwen3-ASR-0.6B-GGUF", revision: "928ab958557df9aa2ef1c93e0e83c7ad0933fae2",
                  size: 214_392_480, sha256: "41a342b5e4c514e968cb756de6cd1b7be39eff43c44c57a2ef5fc6522e36603d"),
        ModelFile(name: QwenASR.modelName, repo: "ggml-org/Qwen3-ASR-0.6B-GGUF", revision: "928ab958557df9aa2ef1c93e0e83c7ad0933fae2",
                  size: 804_749_248, sha256: "bca259818b50ca7c4c05e9bdb35a5dc04fa039653a6d6f3f0f331f96f6aa1971"),
    ]
    /// 本机整理模型：Qwen3‑4B Q4_K_M（约 2.5 GB）。
    static let llmFiles = [
        ModelFile(name: LocalLLM.fileName, repo: "Qwen/Qwen3-4B-GGUF", revision: "bc640142c66e1fdd12af0bd68f40445458f3869b",
                  size: 2_497_280_256, sha256: "7485fe6f11af29433bc51cab58009521f205840f5b4ae3a32fa7f92e8534fdf5"),
    ]

    /// 下载（或接着下载）转写模型。断了从断点接着下，HuggingFace 慢就换国内镜像。
    func downloadASRModel() {
        if let job = asrJob { job.start(); return }
        let job = DownloadJob(files: Self.asrFiles, folder: QwenASR.modelFolder)
        job.onFinish = { [weak self] ok in self?.asrJob = nil; self?.refreshASRAvailability(); if ok { self?.addLog("转写模型下载好了") } }
        asrJob = job
        job.start()
    }

    /// 下载（或接着下载）本机整理模型。
    func downloadLocalLLM() {
        if let job = llmJob { job.start(); return }
        let job = DownloadJob(files: Self.llmFiles, folder: LocalLLM.folder)
        job.onFinish = { [weak self] ok in self?.llmJob = nil; self?.refreshASRAvailability(); if ok { self?.addLog("本机整理模型下载好了") } }
        llmJob = job
        job.start()
    }

    #if os(macOS)
    /// 下载（或接着下载）声纹模型：说话人分割 + 中英声纹向量（CAM++）。
    func downloadSpeakerModels() {
        if let job = speakerJob { job.start(); return }
        let job = DownloadJob(files: SpeakerModels.defaults, folder: SpeakerEngine.modelFolder)
        job.onFinish = { [weak self] ok in self?.speakerJob = nil; self?.refreshASRAvailability(); if ok { self?.addLog("声纹模型下载好了") } }
        speakerJob = job
        job.start()
    }

    /// 只补 1.8 MB 的 Silero VAD；已有两件套的用户不需要重下 34 MB。
    func downloadSileroVAD() {
        if vadJob != nil { return }
        guard !vadModelReady else { return }
        let job = DownloadJob(files: [SpeakerModels.sileroVAD], folder: SpeakerEngine.modelFolder)
        job.onFinish = { [weak self] ok in
            guard let self else { return }
            self.vadJob = nil
            self.refreshASRAvailability()
            if ok { self.addLog("语音降噪模型（Silero VAD）下载好了") }
        }
        vadJob = job
        job.start()
    }
    #endif

    /// 上次没下完的（模型文件夹里有 .part），打开设置时显示成「已暂停」，点继续就接着下。
    func restorePausedDownloads() {
        func paused(_ files: [ModelFile], _ folder: URL) -> DownloadJob? {
            guard files.contains(where: { FileManager.default.fileExists(atPath: DownloadJob.part($0, in: folder).path) }) else { return nil }
            let job = DownloadJob(files: files, folder: folder)
            job.state = .paused
            return job
        }
        if asrJob == nil, let j = paused(Self.asrFiles, QwenASR.modelFolder) {
            j.onFinish = { [weak self] _ in self?.asrJob = nil; self?.refreshASRAvailability() }
            asrJob = j
        }
        if llmJob == nil, let j = paused(Self.llmFiles, LocalLLM.folder) {
            j.onFinish = { [weak self] _ in self?.llmJob = nil; self?.refreshASRAvailability() }
            llmJob = j
        }
        #if os(macOS)
        if speakerJob == nil, let j = paused(SpeakerModels.defaults, SpeakerEngine.modelFolder) {
            j.onFinish = { [weak self] _ in self?.speakerJob = nil; self?.refreshASRAvailability() }
            speakerJob = j
        }
        if vadJob == nil, let j = paused([SpeakerModels.sileroVAD], SpeakerEngine.modelFolder) {
            j.onFinish = { [weak self] _ in self?.vadJob = nil; self?.refreshASRAvailability() }
            vadJob = j
        }
        #endif
    }

    #if os(macOS)
    static var brewPath: String? {
        ["/opt/homebrew/bin/brew", "/usr/local/bin/brew"].first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// 用 Homebrew 装 llama.cpp（本机转写和本机整理模型都靠它）。用户在设置里点「安装」才会跑。
    func installLlamaServer() {
        guard serverInstall == nil, let brew = Self.brewPath else { return }
        serverInstall = String(localized: "正在安装…")
        addLog("开始用 Homebrew 安装 llama.cpp")
        Task {
            let r = await VideoMaker.shell("'\(brew)' install llama.cpp 2>&1 | tail -20")
            serverInstall = nil
            refreshASRAvailability()
            if QwenASR.locateServer(custom: settings.llamaServerPath) != nil {
                addLog("llama.cpp 装好了")
            } else {
                addLog("llama.cpp 没装上：\(VideoMaker.tail(r.output))")
                problem = Problem(title: String(localized: "llama.cpp 没装上"), detail: String(localized: "可以在终端里运行 brew install llama.cpp 看看报什么错。\n") + VideoMaker.tail(r.output), action: .settings)
            }
        }
    }
    #endif
}

/// 点系统通知时，把人带到那条录音。
final class NotificationRouter: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationRouter()
    static let open = Notification.Name("BeanPodOpenRecording")

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let id = response.notification.request.content.userInfo["recording"] as? Int
        await MainActor.run {
            #if os(macOS)
            NSApp.activate(ignoringOtherApps: true)
            #endif
            if let id { NotificationCenter.default.post(name: Self.open, object: UInt32(id)) }
        }
    }
}
