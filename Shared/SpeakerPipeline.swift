import AVFoundation
import Foundation

// MARK: - 双层来源筛选（第一层确定性元数据拦截 + 第二层声学信道门控）

extension Recording {
    /// 第一层：确定性元数据拦截。以下录音不自动参与声纹分人/建卡——
    /// 链接素材、语音输入、纯文字笔记、Mac「电脑声音」、用户手动排除出「人物」的录音。
    /// 场景（大会/课程/自媒体/灵感）要等整理出 `scene` 之后才拦（见 `blocksStrangerCreation`）。
    nonisolated var eligibleForAutoSpeaker: Bool {
        if isMaterial || isDictation || textOnly || peopleExcluded { return false }
        if let d = sourceDetail, d.contains("电脑声音") { return false }
        return true
    }

    /// 后置建卡拦截：整理出场景后，这几类场景不自动建陌生人卡（仍保留录音内说话人标签）。
    nonisolated func blocksStrangerCreation(_ scene: Scene?) -> Bool {
        guard let scene else { return false }
        return [.conference, .lesson, .media, .memo].contains(scene)
    }

    /// 第二层：声学信道。外放/系统混音只作辅助，不写标准声纹库；其余按近场直录处理。
    nonisolated var speakerChannel: VoiceChannel {
        if let d = sourceDetail, d.contains("电脑声音") { return .speakerLoopback }
        return .nearField
    }
}

// MARK: - 长音频按需读窗

/// 只在 16 kHz 单声道 WAV 上使用：按样本区间从磁盘读一小段，绝不把整条录音驻留内存。
private final class WindowedAudioSource {
    private let file: AVAudioFile
    let totalFrames: Int

    init(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        guard file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1 else {
            throw SpeakerPipelineError.badWindowedAudio
        }
        self.file = file
        self.totalFrames = Int(file.length)
    }

    func samples(in range: Range<Int>) -> [Float] {
        let lo = max(0, min(range.lowerBound, totalFrames))
        let hi = max(lo, min(range.upperBound, totalFrames))
        guard hi > lo, let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(hi - lo)) else { return [] }
        file.framePosition = Int64(lo)
        do { try file.read(into: buffer, frameCount: AVAudioFrameCount(hi - lo)) } catch { return [] }
        guard let channel = buffer.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: channel[0], count: Int(buffer.frameLength)))
    }
}

// MARK: - 先分人后转写流水线

extension BeanStore {
    /// 把一条录音里出现的本地说话人编号补进 `Recording.speakers`（默认「说话人 N」标签）。
    func syncLocalSpeakers(_ id: UInt32, from segments: [Segment]) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        let used = Set(segments.compactMap(\.speaker))
        guard let top = used.max() else { return }
        while recordings[i].speakers.count < top + 1 {
            recordings[i].speakers.append(String(localized: "说话人 \(recordings[i].speakers.count + 1)"))
        }
    }

    /// 永久删除一条录音时，级联清理人物库里的派生数据（发言归属、人物资料、源自该录音的声音样本）。
    func purgePeopleForRecording(_ id: UInt32) {
        guard let db = peopleDB else { return }
        do {
            for s in suggestions() where s.recordingID == id { try db.deleteJob(id: s.id) }
            try db.deleteRecordingData(recordingID: id)
        }
        catch { peopleError = error.localizedDescription }
    }

    #if os(macOS)
    /// 声纹链路是否就绪（分割模型 + 声纹向量模型都已下载）。
    nonisolated var speakerPipelineReady: Bool {
        SpeakerEngine.hasSegmentationModel() && SpeakerEngine.hasEmbeddingModel()
    }

    /// 这条录音这次要不要走声纹：链路就绪 + 本地有 WAV + 第一层筛选通过。
    func speakerPathApplies(_ rec: Recording) -> Bool {
        speakerPipelineReady && rec.eligibleForAutoSpeaker && FileManager.default.fileExists(atPath: wavURL(rec.id).path)
    }

    /// 路径 A：先声纹分割、提取声纹并与人物库匹配、再按「说话人切换边界 + 停顿」切块送本机 ASR。
    /// 返回带 `speaker` 与 `end` 的句子；分人区间（发言归属）幂等写入人物库，人工归属保留并重新套到新句子上。
    func transcribeWithSpeakers(_ id: UInt32) async throws -> [Segment] {
        stages[id] = .diarizing(0)   // VAD 扫窗起点
        let url = wavURL(id)
        let isLong = (recordings.first(where: { $0.id == id })?.duration ?? 0) > 15 * 60
        let source = isLong ? try? WindowedAudioSource(url) : nil
        let samples: [Float]?
        let diar: [SpeakerEngine.DiarizedSegment]
        if source != nil {
            // 超长录音：逐窗读盘 + 逐窗分割，内存不随录音时长增长。
            diar = try await SpeakerEngine.shared.diarizeStreaming(url) { [weak self] f in
                let next = 0.15 + 0.65 * f
                Task { @MainActor [weak self] in
                    guard let self, case .diarizing(let old)? = self.stages[id] else { return }
                    self.stages[id] = .diarizing(ProgressGate.apply(next, after: old) ?? next)
                }
            }
            samples = nil
        } else {
            let loaded = try SpeakerEngine.loadMono16k(url)
            diar = await SpeakerEngine.shared.diarize(samples: loaded)
            samples = loaded
        }
        guard !diar.isEmpty else { throw SpeakerPipelineError.noSpeakerSegments }

        // 短音频用内存采样，长音频走磁盘抽样；全篇参考电平让相对响度门控对远场轻声也生效。
        let profile = samples.map { SpeechQuality.profile($0) } ?? SpeechQuality.profile(url: url)
        // 顺序：分人 + 声纹（过质量门控）→ 释放 ONNX → QwenASR → 用转写结果回筛 → 匹配与写库。
        stages[id] = .diarizing(0.90)   // Pyannote 完成，声纹提取收尾
        let embeddings = await extractEmbeddings(samples: samples, source: source, diar: diar, profile: profile)
        await SpeakerEngine.shared.reset()
        // 先完成分人，再等待首个转写片段。
        recordSuccessfulTiming("speaker.pyannote", started: stageSince[id])
        stages[id] = .diarizing(1)
        stages[id] = .transcribing(nil)

        var segments: [Segment] = []
        let server = settings.llamaServerPath
        let rate = 16000
        let runs = Self.speakerRuns(diar)
        for (n, run) in runs.enumerated() {
            try Task.checkCancellation()
            if n > 0 { stages[id] = .transcribing(StageProgress.fraction(completed: n, total: runs.count)) }
            // 分人模型的段尾可能略超出音频时长（浮点/帧估算），夹到采样数以内，避免数组越界
            let end = min(run.end, source?.totalFrames ?? samples?.count ?? 0)
            guard end > run.start else { continue }
            let piece: [Float]
            if let source { piece = source.samples(in: run.start..<end) }
            else { piece = Array(samples![run.start..<end]) }
            guard Self.hasSpeech(piece, profile: profile) else { continue }
            if end - run.start <= 15 * rate {
                let text = try await QwenASR.shared.transcribe(samples: piece, serverPath: server)
                if !text.isEmpty, !Self.isFiller(text) {
                    segments.append(Segment(start: Double(run.start) / Double(rate), text: text,
                                            speaker: run.speaker, end: Double(end) / Double(rate)))
                }
            } else {
                // 单人连续发言超过 15 秒：沿停顿切细，仍归属同一说话人
                for c in QwenASR.sentenceChunks(piece) {
                    let text = try await QwenASR.shared.transcribe(samples: Array(piece[c]), serverPath: server)
                    if !text.isEmpty, !Self.isFiller(text) {
                        segments.append(Segment(start: Double(run.start + c.lowerBound) / Double(rate), text: text,
                                                speaker: run.speaker, end: Double(run.start + c.upperBound) / Double(rate)))
                    }
                }
            }
        }
        applyManualAttribution(id, to: &segments)
        attributeSpeakers(id, embeddings: embeddings, diar: diar, segments: segments)
        return segments
    }

    /// 路径 B：文字稿不是按说话人切的（云端转写、系统识别）。本地有 WAV 时分人，再与现有句子按时间交集对齐。
    /// 整篇只有 `start = 0` 一句时没有逐句时间戳：不逐句归人，只留下可回听的声学时间线。
    func alignTranscriptWithSpeakers(_ id: UInt32, segments: inout [Segment]) async {
        guard let i = recordings.firstIndex(where: { $0.id == id }), speakerPathApplies(recordings[i]), !segments.isEmpty else { return }
        stages[id] = .diarizing(0)
        let duration = recordings[i].duration
        let url = wavURL(id)
        let source = duration > 15 * 60 ? try? WindowedAudioSource(url) : nil
        let samples: [Float]?
        let diar: [SpeakerEngine.DiarizedSegment]
        if source != nil {
            diar = (try? await SpeakerEngine.shared.diarizeStreaming(url) { [weak self] f in
                let next = 0.15 + 0.65 * f
                Task { @MainActor [weak self] in
                    guard let self, case .diarizing(let old)? = self.stages[id] else { return }
                    self.stages[id] = .diarizing(ProgressGate.apply(next, after: old) ?? next)
                }
            }) ?? []
            samples = nil
        } else {
            let loaded = try? SpeakerEngine.loadMono16k(url)
            samples = loaded
            if let loaded { diar = await SpeakerEngine.shared.diarize(samples: loaded) } else { diar = [] }
        }
        guard !diar.isEmpty else { return }
        let profile = samples.map { SpeechQuality.profile($0) } ?? SpeechQuality.profile(url: url)
        stages[id] = .diarizing(0.90)
        let embeddings = await extractEmbeddings(samples: samples, source: source, diar: diar, profile: profile)
        await SpeakerEngine.shared.reset()

        stages[id] = .diarizing(1)
        let whole = segments.count == 1 && segments[0].start == 0
        guard !whole else { return }
        let runs = Self.speakerRuns(diar).map { (span: SpeakerAlignment.Span(start: Double($0.start) / 16000, end: Double($0.end) / 16000), speaker: $0.speaker) }
        // 老文字稿的句子只有开头时间：句尾用下一句的开头，最后一句用到录音结束
        let spans = SpeakerAlignment.withEnds(segments.map { (start: $0.start, end: $0.end) }, duration: duration)
        let speakers = SpeakerAlignment.segmentSpeakers(segments: spans, runs: runs)
        for n in segments.indices where speakers[n] != nil { segments[n].speaker = speakers[n] }
        applyManualAttribution(id, to: &segments)
        attributeSpeakers(id, embeddings: embeddings, diar: diar, segments: segments)
    }

    /// 升级前就转写好的存量录音（没走过声纹）：本地有 WAV、人物库里还没有它的发言记录时，补一次分人对齐。
    func backfillSpeakers(_ id: UInt32) async {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        var segments = recordings[i].segments
        await alignTranscriptWithSpeakers(id, segments: &segments)
        guard !segments.isEmpty else { return }
        recordings[i].segments = segments
        syncLocalSpeakers(id, from: segments)
        saveLibrary()
    }

    /// 第一步：分人结果上提声纹（过声学质量门控），此后再释放 ONNX 引擎。
    private func extractEmbeddings(samples: [Float]?, source: WindowedAudioSource?,
                                   diar: [SpeakerEngine.DiarizedSegment],
                                   profile: RecordingAudioProfile?) async -> [SpeakerEngine.Embedding] {
        if let source { return await embeddingsFromSource(source, diar: diar, profile: profile) }
        if let samples { return await SpeakerEngine.shared.embeddings(for: samples, segments: diar, profile: profile) }
        return []
    }

    /// 最后一步：ASR 出字后回筛，再与人物库比对并把区间写进发言表。
    private func attributeSpeakers(_ id: UInt32, embeddings: [SpeakerEngine.Embedding],
                                   diar: [SpeakerEngine.DiarizedSegment], segments: [Segment]) {
        let stats = Self.intelligibility(diar: diar, segments: segments)
        let matches = matchSpeakers(id, diar: diar, embeddings: embeddings, stats: stats, segments: segments)
        persistSpeakerRuns(id, diar: diar, matches: matches)
    }

    /// 按本地说话人统计「有效转写时长 / 总时长 / 有效字速」，0 字噪声段不计入。
    nonisolated static func intelligibility(diar: [SpeakerEngine.DiarizedSegment], segments: [Segment]) -> [Int: SpeechIntelligibility.Stats] {
        var out: [Int: SpeechIntelligibility.Stats] = [:]
        for s in diar {
            if s.overlap { continue }
            out[s.speaker, default: .init()].totalSeconds += max(0, s.end - s.start)
        }
        for seg in segments {
            guard let spk = seg.speaker else { continue }
            let chars = SpeechIntelligibility.effectiveCharCount(seg.text)
            let duration = max(0, (seg.end ?? seg.start + 1) - seg.start)
            var st = out[spk, default: .init()]
            if chars >= 2 {
                st.effectiveSeconds += min(duration, 12)   // 单段只按一句的量计，避免长静音被算成有效发言
                st.effectiveChars += chars
            }
            out[spk] = st
        }
        return out
    }

    /// 逐段按需读窗提声纹：每段算完就释放，整条 4.5h 录音不会同时驻留 1 GB PCM。
    private func embeddingsFromSource(_ source: WindowedAudioSource, diar: [SpeakerEngine.DiarizedSegment],
                                      profile: RecordingAudioProfile?) async -> [SpeakerEngine.Embedding] {
        var out: [SpeakerEngine.Embedding] = []
        for seg in diar where !seg.overlap && seg.end - seg.start >= 1.2 {
            let piece = source.samples(in: Int(seg.start * 16000)..<Int(seg.end * 16000))
            guard piece.count >= 16000 / 4 else { continue }
            let local = SpeakerEngine.DiarizedSegment(start: 0, end: Double(piece.count) / 16000, speaker: seg.speaker)
            for var e in await SpeakerEngine.shared.embeddings(for: piece, segments: [local], profile: profile) {
                e.start = seg.start; e.end = seg.end
                out.append(e)
            }
        }
        return out
    }

    /// 把每个本地说话人的声纹与人物库比对，得出「自动署名 / 建议确认 / 新人」三档结论。
    /// 没认出的缓存进 `pendingStrangerCandidates`，等场景确定后再决定是否建卡。
    private func matchSpeakers(_ id: UInt32, diar: [SpeakerEngine.DiarizedSegment], embeddings: [SpeakerEngine.Embedding],
                               stats: [Int: SpeechIntelligibility.Stats], segments: [Segment]) -> [Int: SpeakerMatchResult] {
        guard let db = peopleDB, let rec = recordings.first(where: { $0.id == id }) else { return [:] }

        var bySpeaker: [Int: [SpeakerEngine.Embedding]] = [:]
        for e in embeddings { bySpeaker[e.speaker, default: []].append(e) }

        // 候选：confirmed + pending（排除 ignored）；优先用已确认样本的中心向量
        let candidates = people.filter { $0.status != .ignored }.compactMap { p -> SpeakerCandidate? in
            let confirmed = (try? db.confirmedEmbeddings(personID: p.id)) ?? []
            let vecs = confirmed.isEmpty ? ((try? db.embeddings(personID: p.id)) ?? []) : confirmed
            guard let c = SpeakerMatcher.centroid(vecs) else { return nil }
            return SpeakerCandidate(personID: p.id, centroid: c)
        }
        let rejected = Set((try? db.rejectedPairs()) ?? [])
        let channel = rec.speakerChannel

        var results: [Int: SpeakerMatchResult] = [:]
        var strangers: [StrangerCandidate] = []
        // 上一次跑留下的旧建议作废，以这次为准
        for old in (try? db.listSuggestions()) ?? [] where old.recordingID == id { try? db.deleteJob(id: old.id) }
        for (spk, embs) in bySpeaker {
            guard let centroid = SpeakerMatcher.centroid(embs.map(\.vector)) else { continue }
            let res = SpeakerMatcher.match(centroid: centroid, candidates: candidates, rejectedKeys: rejected) { pid in
                "\(pid.uuidString)|\(id)-\(spk)"
            }
            results[spk] = res

            switch res.tier {
            case .auto:
                if let pid = res.personID { try? db.setLastMet(id: pid, rec.date) }
            case .suggest:
                // 像某位已有人物但分数不够：记一条「建议确认」，人物页给出「就是 TA / 不是」
                if let top = res.topCandidateID, let cand = stranger(spk, embs, channel, stats: stats[spk], segments: segments), let clip = cand.longestClip {
                    // 回听入口给最长的那一段
                    try? db.recordJob(kind: "speaker_suggestion",
                                      payload: SpeakerSuggestion(id: "", recordingID: id, localSpeaker: spk, candidateID: top, score: res.score,
                                                                 vector: centroid, startMs: clip.startMs, endMs: clip.endMs).payload)
                    strangers.append(cand)
                }
            case .newPerson:
                if let c = stranger(spk, embs, channel, stats: stats[spk], segments: segments) { strangers.append(c) }
            }
        }
        pendingStrangerCandidates[id] = strangers
        return results
    }

    private func stranger(_ spk: Int, _ embs: [SpeakerEngine.Embedding], _ channel: VoiceChannel,
                          stats: SpeechIntelligibility.Stats?, segments: [Segment]) -> StrangerCandidate? {
        // 有转写回筛结果时严格按可懂度门槛；0 字噪声段直接不建卡。
        if let stats, !stats.qualifies { return nil }
        // 只从通过声学门控的 emb 出发，按区间交集关联转写句，带入真实质量分与精确向量。
        let candidates = embs.map { emb -> StrangerClips.Candidate in
            let chars = segments.filter { seg in
                seg.speaker == spk && seg.start < emb.end && (seg.end ?? seg.start + 0.3) > emb.start
            }.reduce(0) { $0 + SpeechIntelligibility.effectiveCharCount($1.text) }
            return StrangerClips.Candidate(start: emb.start, end: emb.end, vector: emb.vector,
                                           effectiveChars: chars, quality: emb.qualityScore)
        }
        let eligibleSeconds = StrangerClips.eligibleSeconds(candidates)
        let seconds = min(eligibleSeconds, stats?.effectiveSeconds ?? eligibleSeconds)
        guard seconds >= SpeakerMatcher.minStrangerSeconds else { return nil }
        return StrangerCandidate(localSpeaker: spk, seconds: seconds,
                                 clips: StrangerClips.representative(candidates), channel: channel)
    }

    /// 场景确定后调用：对达标（≥ 30 秒清晰发言）、场景允许的近场声音建待认识卡并记代表样本。
    func finalizeStrangerCards(_ id: UInt32) {
        guard let db = peopleDB, let rec = recordings.first(where: { $0.id == id }),
              let candidates = pendingStrangerCandidates.removeValue(forKey: id) else { return }
        guard !rec.blocksStrangerCreation(rec.scene) else { return }

        for c in candidates where c.seconds >= SpeakerMatcher.minStrangerSeconds && !c.clips.isEmpty {
            do {
                let person = try db.createPerson(displayName: "", status: .pending)
                // 代表原声逐段入库：每段是这句录音里连续的一句话，试听时听到的就是这一个人的声音
                for (n, clip) in c.clips.enumerated() {
                    let sample = VoiceSample(id: UUID(), personID: person.id, sourceKind: .recordingSpan, recordingID: id,
                                             startMs: clip.startMs, endMs: clip.endMs, managedFile: nil, channel: c.channel,
                                             confirmed: false, modelVersion: Self.embeddingModelName,
                                             contentHash: "recording-\(id)-\(c.localSpeaker)-\(n)-\(clip.startMs)")
                    try db.addSample(sample, embedding: clip.vector)
                }
                try db.assignUtterancesByLocalSpeaker(recordingID: id, localSpeaker: c.localSpeaker, personID: person.id)
                try db.setLastMet(id: person.id, rec.date)
            } catch { peopleError = error.localizedDescription }
        }
        reloadPeople()
    }

    /// 把相邻同说话人、间隔 < 0.5 秒的分割段并成「说话人轮次」，区间以 16 kHz 样本下标表示。
    nonisolated static func speakerRuns(_ diar: [SpeakerEngine.DiarizedSegment]) -> [(start: Int, end: Int, speaker: Int, overlap: Bool)] {
        let rate = 16000
        var runs: [(start: Int, end: Int, speaker: Int, overlap: Bool)] = []
        for s in diar {
            let lo = max(0, Int((s.start * Double(rate)).rounded(.down)))
            let hi = max(lo, Int((s.end * Double(rate)).rounded(.up)))
            if var last = runs.last, last.speaker == s.speaker, lo - last.end < rate / 2 {
                last.end = max(last.end, hi)
                last.overlap = last.overlap || s.overlap
                runs[runs.count - 1] = last
            } else {
                runs.append((lo, hi, s.speaker, s.overlap))
            }
        }
        return runs
    }

    /// 把分人结果写进人物表：只替换自动归属，人工 `manual` 区间保留，自动区间让开人工区间。
    private func persistSpeakerRuns(_ id: UInt32, diar: [SpeakerEngine.DiarizedSegment], matches: [Int: SpeakerMatchResult]) {
        guard let db = peopleDB else { return }
        let manualSpans = ((try? db.listUtterances(recordingID: id)) ?? []).filter { $0.source == "manual" }
            .map { SpeakerAlignment.Span(start: Double($0.startMs) / 1000, end: Double($0.endMs) / 1000) }
        let auto = Self.speakerRuns(diar).map { run in
            let m = matches[run.speaker]
            return Utterance(id: UUID(), recordingID: id, audioFingerprint: "recording-\(id)",
                             startMs: run.start * 1000 / 16000, endMs: run.end * 1000 / 16000,
                             localSpeaker: run.speaker, overlap: run.overlap,
                             personID: m?.tier == .auto ? m?.personID : nil,
                             source: "auto", score: Double(m?.score ?? 0), modelVersion: SpeakerEngine.embeddingCAMPPName)
        }
        let clipped = SpeakerAlignment.clipAuto(auto, manual: manualSpans,
                                                span: { SpeakerAlignment.Span(start: Double($0.startMs) / 1000, end: Double($0.endMs) / 1000) }) { u, s in
            var v = u; v.startMs = Int(s.start * 1000); v.endMs = Int(s.end * 1000); return v
        }
        do { try db.replaceAutoUtterances(recordingID: id, clipped) }
        catch { peopleError = error.localizedDescription }
    }

    /// 人工改过的句子（`manual` 归属）重新套到新转出来的句子上：中点落在人工区间内的，用人工指定的说话人槽位。
    func applyManualAttribution(_ id: UInt32, to segments: inout [Segment]) {
        guard let db = peopleDB, let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        let manual = ((try? db.listUtterances(recordingID: id)) ?? []).filter { $0.source == "manual" }
        guard !manual.isEmpty, !segments.isEmpty else { return }
        let mapped = SpeakerAlignment.applyManual(
            segments: segments.map { SpeakerAlignment.Span(start: $0.start, end: $0.end ?? $0.start) },
            manual: manual.map { (span: SpeakerAlignment.Span(start: Double($0.startMs) / 1000, end: Double($0.endMs) / 1000), speaker: $0.localSpeaker) })
        let top = (manual.map(\.localSpeaker).max() ?? -1) + 1
        while recordings[i].speakers.count < top { recordings[i].speakers.append(String(localized: "说话人 \(recordings[i].speakers.count + 1)")) }
        for n in segments.indices where mapped[n] != nil { segments[n].speaker = mapped[n] }
    }
    #endif
}

enum SpeakerPipelineError: LocalizedError {
    case noSpeakerSegments
    case badWindowedAudio

    var errorDescription: String? {
        switch self {
        case .noSpeakerSegments: String(localized: "声纹模型没分出说话人，先按整段转写。")
        case .badWindowedAudio: String(localized: "这段音频不是 16 kHz 单声道，无法按窗读取。")
        }
    }
}
