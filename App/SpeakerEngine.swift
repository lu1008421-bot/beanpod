import AVFoundation
import Foundation
import SherpaOnnx

/// 说话人分割与声纹识别引擎。
///
/// 为什么单独一个 actor：`sherpa-onnx` 的 Swift 封装持有 C `OpaquePointer`，既不是 `Sendable`
/// 也不该在 MainActor 上跑；BeanPod 工程默认把代码隔离到 MainActor，所以把推理收敛进这个 actor，
/// 让 C 推理在后台串行执行，只把 `Sendable` 的纯值类型结果交还给界面和 `BeanStore`。
actor SpeakerEngine {
    static let shared = SpeakerEngine()

    // MARK: - 模型文件（在 BeanPod/Models/speaker/ 下，由 ModelDownloader 下载）

    /// 说话人分割模型（首选 Pyannote 3.0）。文件名须与 `Shared/SpeakerModels.swift` 保持一致。
    static let segmentationName = "model.onnx"
    /// 中英声纹向量（首选，192 维 CAM++）。文件名须与 `Shared/SpeakerModels.swift` 保持一致。
    static let embeddingCAMPPName = "3dspeaker_speech_campplus_sv_zh_en_16k-common_advanced.onnx"
    /// 中文声纹向量（P1 对照组，ERes2Net）。文件名须与 `Shared/SpeakerModels.swift` 保持一致。
    static let embeddingERes2NetName = "3dspeaker_speech_eres2net_base_sv_zh-cn_3dspeaker_16k.onnx"

    nonisolated static var modelFolder: URL {
        BeanPodPaths.modelRoot.appendingPathComponent("speaker", isDirectory: true)
    }

    // MARK: - 纯值类型（Sendable，跨隔离边界安全）

    /// 一条录音内分出的一段话。`speaker` 是录音内临时编号；`overlap` 表示它与另一人的区间有交叠。
    struct DiarizedSegment: Sendable, Equatable {
        var start: TimeInterval
        var end: TimeInterval
        var speaker: Int
        var overlap: Bool = false
    }

    /// 一段纯净单人语音提取到的声纹向量（已归一化）。
    struct Embedding: Sendable, Equatable {
        var vector: [Float]
        var start: TimeInterval
        var end: TimeInterval
        var speaker: Int
        /// 通过 `.speakerCard` 声学门控后的真实质量分；精选代表原声时用。
        var qualityScore: Double = 1.0
        var duration: TimeInterval { end - start }
    }

    // MARK: - 缓存（非 Sendable，只在 actor 内）

    private var diarizer: SherpaOnnxOfflineSpeakerDiarizationWrapper?
    private var diarizerSegModel: URL?
    private var diarizerEmbModel: URL?
    private var extractor: SherpaOnnxSpeakerEmbeddingExtractorWrapper?
    private var extractorModel: URL?
    private var vad: SherpaOnnxVoiceActivityDetectorWrapper?

    // MARK: - 就绪状态

    /// 需要的模型文件是否都已下载。
    nonisolated static func modelFile(_ name: String) -> URL {
        modelFolder.appendingPathComponent(name)
    }

    nonisolated static func hasSegmentationModel() -> Bool {
        FileManager.default.fileExists(atPath: modelFile(segmentationName).path)
    }

    nonisolated static func hasEmbeddingModel(_ name: String = embeddingCAMPPName) -> Bool {
        FileManager.default.fileExists(atPath: modelFile(name).path)
    }

    /// Silero VAD 是可选补充件：没有它不阻断旧两件套用户分人。
    nonisolated static func hasVADModel() -> Bool {
        FileManager.default.fileExists(atPath: modelFile("silero_vad.onnx").path)
    }

    /// 释放缓存的 C 引擎，重跑实验或切换模型前调用（含 VAD 句柄）。
    func reset() {
        diarizer = nil
        extractor = nil
        vad = nil
        diarizerSegModel = nil
        diarizerEmbModel = nil
        extractorModel = nil
    }

    private func ensureVAD() -> SherpaOnnxVoiceActivityDetectorWrapper? {
        if let vad { return vad }
        let url = Self.modelFile("silero_vad.onnx")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        var cfg = sherpaOnnxVadModelConfig(
            sileroVad: sherpaOnnxSileroVadModelConfig(
                model: url.path, threshold: 0.50, minSilenceDuration: 0.35,
                minSpeechDuration: 0.40, windowSize: 512, maxSpeechDuration: 30.0),
            sampleRate: 16000, numThreads: 1)
        let wrapper = SherpaOnnxVoiceActivityDetectorWrapper(config: &cfg, buffer_size_in_seconds: 30.0)
        vad = wrapper
        return wrapper
    }

    /// 对一段 16 kHz 单声道采样做 VAD，返回带 0.15 秒保护的首尾语音区间（相对这段采样）。
    func detectSpeechRegions(_ samples: [Float], padSeconds: Double = 0.15) -> [Range<Int>] {
        guard let vad = ensureVAD() else { return [] }
        vad.reset()
        var regions: [Range<Int>] = []
        func drain() {
            // sherpa-onnx 在静音收尾或 flush() 后才把语音段压入队列，此时 isSpeechDetected() 已经是 false；
            // 凡 front() 读出的段都是有效语音段，不能再用这个标志过滤，否则整段语音会被丢光。
            while !vad.isEmpty() {
                let seg = vad.front()
                let pad = Int(padSeconds * 16000)
                regions.append(max(0, seg.start - pad)..<min(samples.count, seg.start + seg.n + pad))
                vad.pop()
            }
        }
        let chunk = 512
        for start in stride(from: 0, to: samples.count, by: chunk) {
            vad.acceptWaveform(samples: Array(samples[start..<min(start + chunk, samples.count)]))
            drain()
        }
        vad.flush()
        drain()
        // 重叠/相邻的区间合并，避免同一句话被切成多段。
        return regions.sorted { $0.lowerBound < $1.lowerBound }.reduce(into: []) { out, r in
            if let last = out.last, r.lowerBound <= last.upperBound {
                out[out.count - 1] = last.lowerBound..<max(last.upperBound, r.upperBound)
            } else { out.append(r) }
        }
    }

    /// 把非语音采样置零，保留绝对时间轴（数组长度与下标不变），再送 Pyannote 分割。
    nonisolated static func masking(_ samples: [Float], to regions: [Range<Int>]) -> [Float] {
        guard !regions.isEmpty else { return [Float](repeating: 0, count: samples.count) }
        var out = samples
        var cursor = 0
        for r in regions where r.upperBound > cursor {
            if r.lowerBound > cursor {
                for i in cursor..<min(r.lowerBound, out.count) { out[i] = 0 }
            }
            cursor = max(cursor, r.upperBound)
        }
        if cursor < out.count { for i in cursor..<out.count { out[i] = 0 } }
        return out
    }

    // MARK: - 音频读取

    /// 用系统原生 `AVAudioFile`/`AVAudioConverter` 把任意 CoreAudio 支持格式读到 16 kHz 单声道浮点，
    /// 不依赖 `ffmpeg`。供说话人分割与声纹提取统一使用。
    nonisolated static func loadMono16k(_ url: URL) throws -> [Float] {
        guard let file = try? AVAudioFile(forReading: url),
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16000, channels: 1, interleaved: false) else {
            throw SpeakerEngineError.badAudio
        }
        if file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1 {
            // 原样就是 16k 单声道：分块读进一个数组。整段读进缓冲再拷一份的话，1 小时录音要多占 200 多 MB
            let chunk: AVAudioFrameCount = 16000 * 30
            guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk),
                  let d = buffer.floatChannelData else { throw SpeakerEngineError.badAudio }
            var out = [Float]()
            out.reserveCapacity(Int(file.length))
            while file.framePosition < file.length {
                try file.read(into: buffer, frameCount: chunk)
                if buffer.frameLength == 0 { break }
                out.append(contentsOf: UnsafeBufferPointer(start: d[0], count: Int(buffer.frameLength)))
            }
            return out
        }
        guard let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)) else {
            throw SpeakerEngineError.badAudio
        }
        try file.read(into: input)
        guard let converter = AVAudioConverter(from: file.processingFormat, to: target),
              let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(input.frameLength) * 16000 / file.processingFormat.sampleRate) + 1024) else {
            throw SpeakerEngineError.badAudio
        }
        nonisolated(unsafe) var pending: AVAudioPCMBuffer? = input
        var error: NSError?
        converter.convert(to: output, error: &error) { _, status in
            if let b = pending { pending = nil; status.pointee = .haveData; return b }
            status.pointee = .endOfStream; return nil
        }
        guard error == nil, let d = output.floatChannelData else { throw SpeakerEngineError.badAudio }
        return Array(UnsafeBufferPointer(start: d[0], count: Int(output.frameLength)))
    }

    // MARK: - 说话人分割

    /// 对整段 16 kHz 单声道采样做离线说话人分割，按开始时间排序，并标记交叠区间。
    /// - Parameters:
    ///   - samples: 16 kHz 单声道浮点采样
    ///   - numClusters: 已知说话人数，`-1` 表示自动
    ///   - threshold: FastClustering 阈值
    func diarize(samples: [Float], numClusters: Int = -1, threshold: Float = 0.5, numThreads: Int = 1) -> [DiarizedSegment] {
        let segURL = Self.modelFile(Self.segmentationName)
        let embURL = Self.modelFile(Self.embeddingCAMPPName)
        guard FileManager.default.fileExists(atPath: segURL.path),
              FileManager.default.fileExists(atPath: embURL.path) else { return [] }

        let d = ensureDiarizer(segmentation: segURL, embedding: embURL, numClusters: numClusters, threshold: threshold, numThreads: numThreads)
        guard let d else { return [] }

        // 有 VAD 时先把非语音采样置零（时间轴不变），整窗无语音直接跳过 Pyannote 推理。
        let fed: [Float]
        if Self.hasVADModel() {
            let regions = detectSpeechRegions(samples)
            guard !regions.isEmpty else { return [] }
            fed = Self.masking(samples, to: regions)
        } else {
            fed = samples
        }
        // 长录音：分窗推理，内存只跟窗口大小有关，不跟整条录音走。先按长度选路线，不一整遍跑完再丢
        if fed.count > Int(Self.windowSeconds * 16000) + 1600 { return diarizeWindowed(samples: fed, diarizer: d) }
        return Self.markOverlaps(d.process(samples: fed).map { DiarizedSegment(start: Double($0.start), end: Double($0.end), speaker: $0.speaker) })
    }

    /// 分窗参数：每窗 5 分钟，相邻窗重叠 15 秒（单窗约 19 MB Float32）。
    nonisolated static let windowSeconds: Double = 300
    nonisolated static let windowOverlap: Double = 15

    nonisolated static func windows(sampleCount: Int, rate: Int = 16000) -> [Range<Int>] {
        let window = Int(windowSeconds * Double(rate)), step = window - Int(windowOverlap * Double(rate))
        var out: [Range<Int>] = []
        var start = 0
        while start < sampleCount {
            let end = min(sampleCount, start + window)
            out.append(start..<end)
            if end >= sampleCount { break }
            start += step
        }
        return out
    }

    /// 分窗做说话人分割，再用各窗里每个说话人的声纹中心把同一个人跨窗连起来（见 `WindowLinker`）。
    /// 每个窗只保留「中点不落在与上一窗重叠区」的区间，边界上的话只算一次。
    private func diarizeWindowed(samples: [Float], diarizer d: SherpaOnnxOfflineSpeakerDiarizationWrapper) -> [DiarizedSegment] {
        let rate = 16000
        var windows: [WindowLinker.Window] = []
        for (n, r) in Self.windows(sampleCount: samples.count).enumerated() {
            let t0 = Double(r.lowerBound) / Double(rate)
            let local = d.process(samples: Array(samples[r])).map {
                DiarizedSegment(start: t0 + Double($0.start), end: t0 + Double($0.end), speaker: $0.speaker)
            }
            // 每个本地说话人：向量求和后取中心
            var sums: [Int: [Float]] = [:], counts: [Int: Int] = [:]
            for e in embeddings(for: samples, segments: local) {
                var s = sums[e.speaker] ?? [Float](repeating: 0, count: e.vector.count)
                for i in 0..<min(s.count, e.vector.count) { s[i] += e.vector[i] }
                sums[e.speaker] = s; counts[e.speaker, default: 0] += 1
            }
            var centroids: [Int: [Float]] = [:]
            for (spk, s) in sums {
                let len = s.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
                if len > 0 { centroids[spk] = s.map { $0 / len } }
            }
            windows.append(WindowLinker.Window(turns: local.map { WindowLinker.Turn(start: $0.start, end: $0.end, speaker: $0.speaker) },
                                               centroids: centroids, keepFrom: n == 0 ? 0 : t0 + Self.windowOverlap,
                                               cutAt: r.upperBound >= samples.count ? nil : t0 + Self.windowSeconds))
        }
        let linked = WindowLinker.merge(windows) { Self.cosine($0, $1) }
        return Self.markOverlaps(linked.map { DiarizedSegment(start: $0.start, end: $0.end, speaker: $0.speaker) })
    }

    /// 超长录音走这里：按 framePosition 逐窗读盘，一窗算完立刻释放 PCM，峰值内存不随录音时长增长。
    /// 时间轴始终按绝对样本下标换算，和一次性读入再分窗的结果对齐。
    func diarizeStreaming(_ url: URL, numClusters: Int = -1, threshold: Float = 0.5, numThreads: Int = 1,
                          onProgress: (@Sendable (Double) -> Void)? = nil) throws -> [DiarizedSegment] {
        let segURL = Self.modelFile(Self.segmentationName)
        let embURL = Self.modelFile(Self.embeddingCAMPPName)
        guard FileManager.default.fileExists(atPath: segURL.path),
              FileManager.default.fileExists(atPath: embURL.path),
              let file = try? AVAudioFile(forReading: url),
              file.processingFormat.sampleRate == 16000, file.processingFormat.channelCount == 1,
              let d = ensureDiarizer(segmentation: segURL, embedding: embURL,
                                     numClusters: numClusters, threshold: threshold, numThreads: numThreads) else { return [] }
        let windowFrames = Int(Self.windowSeconds * 16000)
        let stepFrames = Int((Self.windowSeconds - Self.windowOverlap) * 16000)
        guard let sampleBuffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(windowFrames)) else { return [] }

        var windows: [WindowLinker.Window] = []
        var start: AVAudioFramePosition = 0
        var index = 0
        let totalWindows = max(1, Int((file.length + Int64(stepFrames) - 1) / Int64(stepFrames)))
        // index 在循环里已经先 +1，这里直接用已完成窗数，不再二次加一。
        func reportWindow() { onProgress?(WindowProgress.fraction(completed: index, total: totalWindows)) }
        while start < file.length {
            let count = AVAudioFrameCount(min(Int64(windowFrames), file.length - start))
            file.framePosition = start
            sampleBuffer.frameLength = 0
            try file.read(into: sampleBuffer, frameCount: count)
            guard let channel = sampleBuffer.floatChannelData else { break }
            let samples = Array(UnsafeBufferPointer(start: channel[0], count: Int(sampleBuffer.frameLength)))
            let t0 = Double(start) / 16000
            // 无语音整窗跳过；有语音窗把非语音采样置零，保持数组下标即绝对时间的一部分。
            let fed: [Float]
            if Self.hasVADModel() {
                let regions = detectSpeechRegions(samples)
                if regions.isEmpty {
                    start += Int64(stepFrames); index += 1
                    reportWindow()
                    continue
                }
                fed = Self.masking(samples, to: regions)
            } else {
                fed = samples
            }
            // d.process 返回窗内 0-based 时间；提声纹必须传相对分段，只有 WindowLinker 用绝对时间。
            let relative = d.process(samples: fed).map {
                DiarizedSegment(start: Double($0.start), end: Double($0.end), speaker: $0.speaker)
            }
            let relativeTurns = relative.map { WindowLinker.Turn(start: $0.start, end: $0.end, speaker: $0.speaker) }
            var sums: [Int: [Float]] = [:]
            for e in embeddings(for: fed, segments: relative) {
                var s = sums[e.speaker] ?? [Float](repeating: 0, count: e.vector.count)
                for i in 0..<min(s.count, e.vector.count) { s[i] += e.vector[i] }
                sums[e.speaker] = s
            }
            var centroids: [Int: [Float]] = [:]
            for (spk, s) in sums {
                let len = s.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
                if len > 0 { centroids[spk] = s.map { $0 / len } }
            }
            windows.append(WindowLinker.Window(
                turns: WindowLinker.absoluteTurns(relativeTurns, windowStart: t0),
                centroids: centroids,
                keepFrom: index == 0 ? 0 : t0 + Self.windowOverlap,
                cutAt: start + Int64(count) >= file.length ? nil : t0 + Self.windowSeconds))
            start += Int64(stepFrames)
            index += 1
            reportWindow()
        }
        let linked = WindowLinker.merge(windows) { Self.cosine($0, $1) }
        return Self.markOverlaps(linked.map { DiarizedSegment(start: $0.start, end: $0.end, speaker: $0.speaker) })
    }

    private func ensureDiarizer(segmentation: URL, embedding: URL, numClusters: Int, threshold: Float, numThreads: Int) -> SherpaOnnxOfflineSpeakerDiarizationWrapper? {
        if let diarizer, diarizerSegModel == segmentation, diarizerEmbModel == embedding {
            // 只改聚类参数时复用引擎；sherpa-onnx 的 setConfig 只吃 clustering 字段
            var cfg = sherpaOnnxOfflineSpeakerDiarizationConfig(
                segmentation: sherpaOnnxOfflineSpeakerSegmentationModelConfig(
                    pyannote: sherpaOnnxOfflineSpeakerSegmentationPyannoteModelConfig(model: segmentation.path),
                    numThreads: numThreads),
                embedding: sherpaOnnxSpeakerEmbeddingExtractorConfig(model: embedding.path, numThreads: numThreads),
                clustering: sherpaOnnxFastClusteringConfig(numClusters: numClusters, threshold: threshold),
                minDurationOn: 0.6, minDurationOff: 0.5)
            diarizer.setConfig(config: &cfg)
            return diarizer
        }

        var cfg = sherpaOnnxOfflineSpeakerDiarizationConfig(
            segmentation: sherpaOnnxOfflineSpeakerSegmentationModelConfig(
                pyannote: sherpaOnnxOfflineSpeakerSegmentationPyannoteModelConfig(model: segmentation.path),
                numThreads: numThreads),
            embedding: sherpaOnnxSpeakerEmbeddingExtractorConfig(model: embedding.path, numThreads: numThreads),
            clustering: sherpaOnnxFastClusteringConfig(numClusters: numClusters, threshold: threshold),
            minDurationOn: 0.6, minDurationOff: 0.5)
        let d = SherpaOnnxOfflineSpeakerDiarizationWrapper(config: &cfg)
        diarizer = d
        diarizerSegModel = segmentation
        diarizerEmbModel = embedding
        return d
    }

    /// 对不同临时说话人的时间区间两两求交集，凡有交叠就标记 `overlap = true`。
    nonisolated static func markOverlaps(_ segments: [DiarizedSegment]) -> [DiarizedSegment] {
        var out = segments
        for i in 0..<out.count {
            for j in (i + 1)..<out.count where out[i].speaker != out[j].speaker {
                let a = out[i], b = out[j]
                let s = max(a.start, b.start), e = min(a.end, b.end)
                if s < e { out[i].overlap = true; out[j].overlap = true }
            }
        }
        return out
    }

    // MARK: - 声纹提取

    /// 对分好的段落提取声纹向量。交叠段、过短段、能量过低的静音/噪声段会剔除。
    /// - Parameters:
    ///   - samples: 16 kHz 单声道采样（与 diarize 同一份）
    ///   - segments: diarize 的结果
    ///   - embeddingModel: 声纹模型文件名
    ///   - minDuration: 最短有效语音时长（秒）
    func embeddings(for samples: [Float], segments: [DiarizedSegment], profile: RecordingAudioProfile? = nil,
                    embeddingModel: String = SpeakerEngine.embeddingCAMPPName,
                    minDuration: TimeInterval = 1.2, minRMS: Float = 0.0015) -> [Embedding] {
        let modelURL = Self.modelFile(embeddingModel)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return [] }

        let ex = ensureExtractor(model: modelURL)
        guard let ex else { return [] }

        let rate = 16000
        var out: [Embedding] = []
        for seg in segments {
            guard !seg.overlap, seg.end - seg.start >= minDuration else { continue }
            let lo = min(samples.count, max(0, Int(seg.start * Double(rate))))
            let hi = min(samples.count, max(lo, Int(seg.end * Double(rate))))
            guard hi - lo > rate / 4 else { continue }
            let piece = Array(samples[lo..<hi])
            guard Self.rms(piece) > minRMS else { continue }
            // 第二关声学门控：用建卡档 + 全篇参考电平，纯噪声/远场轻声不给建卡也不做匹配。
            let quality = SpeechQuality.assess(piece, gate: .speakerCard, profile: profile)
            guard quality.passes else { continue }
            let stream = ex.createStream()
            stream.acceptWaveform(samples: piece, sampleRate: rate)
            stream.inputFinished()
            let vector = ex.compute(stream: stream)
            guard !vector.isEmpty else { continue }
            out.append(Embedding(vector: vector, start: seg.start, end: seg.end, speaker: seg.speaker,
                                 qualityScore: quality.qualityScore))
        }
        return out
    }

    private func ensureExtractor(model: URL) -> SherpaOnnxSpeakerEmbeddingExtractorWrapper? {
        if let extractor, extractorModel == model { return extractor }
        var cfg = sherpaOnnxSpeakerEmbeddingExtractorConfig(model: model.path)
        let ex = SherpaOnnxSpeakerEmbeddingExtractorWrapper(config: &cfg)
        extractor = ex
        extractorModel = model
        return ex
    }

    /// 把整段语音当作一个人，提取一个声纹向量（用于跨录音比对 / 导入样本建档）。
    func embedWhole(_ samples: [Float], embeddingModel: String = SpeakerEngine.embeddingCAMPPName) -> [Float]? {
        let modelURL = Self.modelFile(embeddingModel)
        guard FileManager.default.fileExists(atPath: modelURL.path) else { return nil }
        let ex = ensureExtractor(model: modelURL)
        guard let ex else { return nil }
        let stream = ex.createStream()
        stream.acceptWaveform(samples: samples, sampleRate: 16000)
        stream.inputFinished()
        let v = ex.compute(stream: stream)
        return v.isEmpty ? nil : v
    }

    // MARK: - 余弦相似度与匹配

    /// 两个等长向量的余弦相似度（[-1, 1]，越接近 1 越像同一个人）。
    nonisolated static func cosine(_ a: [Float], _ b: [Float]) -> Float {
        guard a.count == b.count, !a.isEmpty else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<a.count {
            dot += a[i] * b[i]
            na += a[i] * a[i]
            nb += b[i] * b[i]
        }
        guard na > 0, nb > 0 else { return 0 }
        return dot / (na.squareRoot() * nb.squareRoot())
    }

    /// 两个声纹向量的余弦距离（方便按阈值判断，越小越像）。
    nonisolated static func distance(_ a: [Float], _ b: [Float]) -> Float { 1 - cosine(a, b) }

    nonisolated static func rms(_ s: [Float]) -> Float {
        guard !s.isEmpty else { return 0 }
        var e: Float = 0
        for v in s { e += v * v }
        return (e / Float(s.count)).squareRoot()
    }
}

enum SpeakerEngineError: LocalizedError {
    case badAudio

    var errorDescription: String? {
        switch self {
        case .badAudio: String(localized: "这段音频读不出来或格式不支持")
        }
    }
}
