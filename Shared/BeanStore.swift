import AVFoundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif
import BeanKit
import Foundation
import Observation

@Observable
final class BeanStore {
    // 连接
    var link: BLEClient.Link = .idle
    var found: [FoundDevice] = []
    var deviceName = String(localized: "录音豆")
    /// 界面上显示的名字：用户起过名就用用户的。
    var displayDeviceName: String { settings.deviceAlias.isEmpty ? deviceName : settings.deviceAlias }
    /// 这次录音是什么时候开始的，用来显示已录时长。
    var recordingSince: Date?
    var elapsedBase: TimeInterval = 0
    /// 设备上有一条开着的录音（正在录，或暂停着还没结束）。
    var sessionOpen = false
    @ObservationIgnored var pullWhenListed = false
    /// 项目（见 Projects.swift）。存在录音库旁边的 projects.json。
    var projects: [Project] = []
    /// 正在从链接导入的内容（见 App/LinkImport.swift，目前只有 Mac 上有）。
    var linkJobs: [LinkJob] = []
    /// 本地文件转码导入任务（真实转码进度）。
    var importJobs: [ImportJob] = []
    @ObservationIgnored var linkWorker: Task<Void, Never>?
    /// 有一条链接要登录才能下，等用户去登录。
    var linkLogin: LinkLoginRequest?
    /// 刚录完、等用户说「留着」还是「不要」的那一条（见 KeepOrDiscard.swift）。
    var justRecorded: JustRecorded?
    /// Wi‑Fi 快传：正在进行的那一次（没有就是 nil），以及录音豆对「开热点」命令的回包。
    var wifi: WiFiSync?
    @ObservationIgnored var wifiReply: Packet?
    /// 刚连上录音豆，还没把「在外面录的」同步下来。列表和密钥都到位后才动手。
    @ObservationIgnored var syncOnConnect = false
    /// 刚连上、第一份清单还没回来：回来后一定说一句（有几条新录音 / 都同步过了 / 有录音被别处取走）。
    @ObservationIgnored var reportOnConnect = false
    /// 上次连接时录音豆里有哪些录音。下次连上对比：少了的又不是豆仓删的，多半是手机那边连过、同步走了。
    @ObservationIgnored var lastDeviceFiles: Set<UInt32> = Set((UserDefaults.standard.array(forKey: "lastDeviceFiles") as? [NSNumber] ?? []).map(\.uint32Value)) {
        didSet { UserDefaults.standard.set(lastDeviceFiles.map { NSNumber(value: $0) }, forKey: "lastDeviceFiles") }
    }
    /// 豆仓自己发过删除命令的录音，对比时不算「被取走」。
    @ObservationIgnored var deletedOnDevice: Set<UInt32> = []

    /// 语音输入时的实时收音：录音豆边录边把音频传过来。
    struct LiveCapture {
        var fileID: UInt32?
        var decryptor: FileDecryptor?
        /// 按序号存每一帧。实时传输是从请求那一刻开始的，开头的几帧要事后单独补。
        var frames: [UInt32: [UInt8]] = [:]
        var lastActivity = Date()
        var packets = 0
        /// 正在补开头：补到这个序号为止。
        var fillUntil: UInt32?
        /// 语音输入用的是临时录音，用完要删；实时转写录的是正式录音，不能删。
        var scratch = true

        var firstSequence: UInt32? { frames.keys.min() }

        /// 从 0 号帧开始、连续不断的那一段。
        var contiguous: Data {
            var out = Data()
            var n: UInt32 = 0
            while let f = frames[n] { out.append(contentsOf: f); n += 1 }
            return out
        }
    }
    @ObservationIgnored var live: LiveCapture?

    // 实时转写
    var liveActive = false
    var liveSegments: [Segment] = []
    /// 还没出字的那一小段已经攒了多少秒声音。
    var livePending: TimeInterval = 0
    var liveNote: String?
    @ObservationIgnored var liveTask: Task<Void, Never>?
    /// 暂停时把还没出字的那一小段立刻转出来，不等下一个停顿。
    @ObservationIgnored var liveFlush = false
    /// 实时音量，每 0.1 秒一格，给录音条上的波形用。
    var liveLevels: [Float] = []
    /// 回听的速度。
    var playRate: Float = { let r = UserDefaults.standard.float(forKey: "playRate"); return r > 0 ? r : 1 }()
    /// 这次录音一共算出过多少个音量值。liveLevels 只留最后一段，靠这个数知道它们各自是第几个。
    var liveLevelTotal = 0
    @ObservationIgnored var meterTask: Task<Void, Never>?
    /// 这次录音里打过的重点标记（秒）。
    var liveMarks: [TimeInterval] = []
    /// 这条录音是什么时候点的开始，用来把豆仓里点的标记对回下载下来的那条录音。
    @ObservationIgnored private var sessionStart: Date?
    /// 在豆仓里点的标记，等这条录音下载下来再写进去。
    @ObservationIgnored var pendingMarks: [(start: Date, file: UInt32, marks: [TimeInterval])] = []
    var rewriting: Set<UInt32> = []
    /// 正在让 AI 重新起标题的录音。
    var retitling: Set<UInt32> = []
    /// 正在翻译的录音，和翻到第几成了（0…1）。
    var translating: [UInt32: Double] = [:]
    /// 正在做英语学习整理的录音（Study.swift）
    var studying: Set<UInt32> = []

    /// 用户刚手动改了一个词，问他要不要全部替换并记住。
    var pendingFix: PendingFix?
    struct PendingFix: Equatable { var recording: UInt32; var wrong: String; var right: String }
    /// 语音输入用完要从设备上清掉的临时录音。
    /// 记在本机，下次连上还认得；设备不肯删「当前文件」，要等它不再是当前文件时再删。
    @ObservationIgnored var scratchFiles: Set<UInt32> = Set((UserDefaults.standard.array(forKey: "scratchFiles") as? [NSNumber] ?? []).map(\.uint32Value)) {
        didSet { UserDefaults.standard.set(scratchFiles.map { NSNumber(value: $0) }, forKey: "scratchFiles") }
    }
    @ObservationIgnored var scratchTried: Set<UInt32> = []
    var info: DeviceInfo?
    @ObservationIgnored private var rememberedDeviceSerial = UserDefaults.standard.string(forKey: "lastDeviceSerial")
    /// 最近一次收到设备信息包的时刻；快传前用它判断电量查询是否真的回了。
    @ObservationIgnored var deviceInfoAt: Date?
    var encryptionReady = false
    /// Wi‑Fi 快传收到取消请求：走到统一下一检查点后清理。
    @ObservationIgnored var wifiCancelRequested = false
    /// 最近删除（Trash.swift）：本机删掉的录音放 7 天，可以恢复。
    var trash: [TrashedRecording] = []

    // 人物（PeopleDB.swift / PeopleStore.swift）：跨录音人物身份的唯一权威源
    /// 打开失败时为 nil，界面降级为手工人物维护，不阻断原有转写/播放。
    @ObservationIgnored var peopleDB: PeopleDB?
    var people: [Person] = [] { didSet { refreshPeopleVisibilityCache() } }
    var peopleError: String?
    var startupUpgradeError: String?
    /// 侧栏计数与人物页待认识列表只读这两个内存缓存，渲染期不再逐卡查 SQLite。
    var visiblePendingIDs: Set<UUID> = []
    var pendingPeopleCountCache = 0
    var pendingPeopleCount: Int { pendingPeopleCountCache }
    #if os(macOS)
    /// 声纹分人后尚未建卡、等场景确定再决定是否升格的新声音（按录音 id 缓存）。
    @ObservationIgnored var pendingStrangerCandidates: [UInt32: [StrangerCandidate]] = [:]
    #endif

    // 录音
    @ObservationIgnored var personTimelineCache: [UUID: [PersonTimelineRow]] = [:]
    var recordings: [Recording] = [] {
        didSet {
            personTimelineCache.removeAll(keepingCapacity: true)
            refreshPeopleVisibilityCache()
        }
    }
    /// 自己录的（不含从链接导入的素材）。录音页、总览只看这些；素材只在素材库里
    var ownRecordings: [Recording] { recordings.filter { !$0.isMaterial && !$0.isDictation } }
    /// 语音输入记下的（侧栏「语音输入」）。
    var dictations: [Recording] { recordings.filter(\.isDictation) }
    /// 知识库和 AI 助手查询用的：默认不含语音输入。
    var knowledgeRecordings: [Recording] {
        recordings.filter { $0.downloaded && (settings.dictationInKnowledge || !$0.isDictation) }
    }
    var loadingList = false
    var pull: PullProgress?
    /// library.json 的后台防抖写盘：主 actor 只做值快照，编码与原子写都在这条队列上。
    @ObservationIgnored private let saveQueue = DispatchQueue(label: "com.beanpod.library-save", qos: .utility)
    @ObservationIgnored private var saveWork: DispatchWorkItem?
    /// 哪一次编辑已经落盘；失败时保留最新待写数据，供顶部横幅和退出拦截使用。
    private(set) var librarySave = LibrarySaveTracker()
    var saveFailureMessage: String? {
        if case .failed(let message) = librarySave.state { return message }
        return nil
    }
    var hasUnsavedLibraryChanges: Bool { librarySave.hasUnsavedChanges }
    var queue: [UInt32] = []
    /// 每条录音当前处在流水线的哪一步；不在表里就是空闲。
    var stages: [UInt32: Stage] = [:] { didSet { trackStages(from: oldValue) } }
    /// 等待本次成功纪要落定后才写入 noteStyle 的风格；失败不提交，可用同一风格重试。
    var pendingNoteStyles: [UInt32: String] = [:]
    /// 每条录音当前这一步是什么时候开始的（ProcessingETA.swift 估剩余时间用）
    @ObservationIgnored var stageSince: [UInt32: Date] = [:]
    /// 最近一次阶段百分比前移的时刻；终稿停在 85% 时用它判断是否超时等待。
    @ObservationIgnored var stageProgressAt: [UInt32: Date] = [:]
    /// 这一批从什么时候开始处理的；都处理完了为空
    var batchSince: Date?
    /// 模型下载（ModelDownloader.swift）：转写模型、本机整理模型、声纹模型各一个。
    var asrJob: DownloadJob?
    var llmJob: DownloadJob?
    #if os(macOS)
    var speakerJob: DownloadJob?
    /// 语音降噪模型（Silero VAD）是可选补充件：缺它不阻断旧两件套用户分人。
    var vadJob: DownloadJob?
    var vadModelReady = false
    /// 声纹模型是否就绪（分割 + 声纹向量都在）。存起来而不是每次查磁盘，界面才跟得上下载完成。
    var speakerModelsReady = false
    #endif
    /// 人物库有增删改时加一，界面据此刷新样本数、时间线和资料。
    var peopleRevision = 0 {
        didSet {
            personTimelineCache.removeAll(keepingCapacity: true)
            refreshPeopleVisibilityCache()
        }
    }
    var modelDownload: Double? { asrJob?.fraction }
    var llmDownload: Double? { llmJob?.fraction }
    /// 正在保存或下载画面的素材（VideoKeep.swift）。
    var videoWorking: Set<UInt32> = []
    /// 画面文件有变化时加一，界面据此刷新「有没有画面」和占用。
    var videoRevision = 0
    /// 正在用 Homebrew 装 llama.cpp 时的进度说明；nil 表示没在装。
    var serverInstall: String?
    var localLLMReady = false
    var asrAvailable = false
    var polishing: Set<UInt32> = []
    var usageEntries: [LLMUsageEntry] = []
    /// 独立存储的今日数字人生复盘，按 dayKey 索引；不写进 library.json。
    var digests: [String: DailyDigest] = [:]
    var generatingDigestDay: String?

    // 知识库问答
    var answer: String?
    var answerSources: [UInt32] = []
    var asking = false

    let settings = AppSettings()

    enum Stage: Equatable {
        case queued
        case diarizing(Double)        // VAD 0–15%，Pyannote 15–80%，声纹 80–100%
        case transcribing(Double?)    // 本机/云端有进度；系统识别 nil 显示流动条
        case analyzing(Double?)       // 分块 0.10+0.70*done/total，终稿 0.85；短文 nil
        case polishing(Double)        // 按 30 句批次
        case extractingPeople
    }

    // 播放
    var playingID: UInt32?
    /// 正在播的受管声音样本文件名（和录音播放互斥）。
    var playingSampleFile: String?
    var isPlaying = false
    var playhead: TimeInterval = 0

    /// 出了问题时弹出来的说明：发生了什么、为什么、下一步能做什么。
    struct Problem: Equatable {
        var title: String
        var detail = ""
        var action: Action?
        var secondaryAction: Action?
        enum Action: Equatable {
            case settings, device, download(UInt32), process(UInt32), polish(UInt32), screenPermission, micPermission
            case wifiRetry([UInt32]), resumeBLE([UInt32])
            var label: String {
                switch self {
                case .settings: String(localized: "打开设置")
                case .device: String(localized: "去设备页")
                case .download: String(localized: "重新下载")
                case .process, .polish: String(localized: "再试一次")
                case .screenPermission, .micPermission: String(localized: "打开系统设置")
                case .wifiRetry: String(localized: "重试 Wi‑Fi 快传")
                case .resumeBLE: String(localized: "改用蓝牙继续")
                }
            }
        }
    }
    var problem: Problem? {
        didSet { noteTaskFailure(for: problem) }
    }
    /// 最近失败的任务（最多 20 条），给侧栏「任务」和重试入口用。存在 UserDefaults，重开还在。
    var taskFailures: [TaskFailure] = []
    /// 只有一句话的提示。
    var notice: String? {
        get { problem?.title }
        set { problem = newValue.map { Problem(title: $0) } }
    }

    private static let taskFailuresKey = "taskFailures"

    private func loadTaskFailures() {
        guard let data = UserDefaults.standard.data(forKey: Self.taskFailuresKey),
              let list = try? JSONDecoder().decode([TaskFailure].self, from: data) else { return }
        taskFailures = Array(list.prefix(20))
    }

    private func persistTaskFailures() {
        guard let data = try? JSONEncoder().encode(taskFailures) else { return }
        UserDefaults.standard.set(data, forKey: Self.taskFailuresKey)
    }

    /// 失败后留一条可重试的记录；同一任务短时间重复报同一个错只留一条。
    func recordTaskFailure(_ failure: TaskFailure) {
        if let last = taskFailures.first, last.kind == failure.kind, last.title == failure.title,
           abs(last.date.timeIntervalSince(failure.date)) < 5 { return }
        taskFailures.insert(failure, at: 0)
        if taskFailures.count > 20 { taskFailures.removeLast(taskFailures.count - 20) }
        persistTaskFailures()
    }

    func forgetTaskFailure(_ id: UUID) {
        taskFailures.removeAll { $0.id == id }
        persistTaskFailures()
    }

    func clearTaskFailures() {
        taskFailures.removeAll()
        persistTaskFailures()
    }

    /// 从现有错误里认出是哪条任务失败了。只记有明确任务上下文的错误，设置类提示不进来。
    private func noteTaskFailure(for problem: Problem?) {
        guard let problem else { return }
        let message = problem.detail.isEmpty ? problem.title : problem.detail
        guard let action = problem.action else { return }
        switch action {
        case .download(let id):
            let rec = recordings.first { $0.id == id }
            recordTaskFailure(TaskFailure(kind: .download, title: rec?.displayTitle ?? String(localized: "录音 \(id)"),
                                          message: message, recordingID: id, isMaterial: rec?.isMaterial ?? false))
        case .process(let id), .polish(let id):
            let rec = recordings.first { $0.id == id }
            recordTaskFailure(TaskFailure(kind: .process, title: rec?.displayTitle ?? String(localized: "录音 \(id)"),
                                          message: message, recordingID: id, isMaterial: rec?.isMaterial ?? false,
                                          retranscribe: retranscribing.contains(id), useCloud: viaCloud.contains(id),
                                          noteStyle: pendingNoteStyles[id], resumePolishing: action == .polish(id)))
        default:
            break
        }
    }
    /// 窗口顶部滑出来的一条轻提示，几秒后自己消失。
    var banner: Banner?
    /// `undo`：这条提示能撤销时，要恢复的「最近删除」条目。
    struct Banner: Equatable { var icon: String; var text: String; var undo: [UUID] = []; var id = UUID() }

    /// 照着提示里给的办法去做。
    func resolve(_ action: Problem.Action) {
        switch action {
        case .download(let id): download(id)
        case .process(let id): process(id)
        case .polish(let id): polishRecording(id)
        case .wifiRetry(let ids):
            #if os(macOS)
            startWiFiSync(ids: ids)
            #endif
        case .resumeBLE(let ids): ids.forEach { download($0) }
        #if os(macOS)
        case .screenPermission:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        case .micPermission:
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!)
        #else
        case .screenPermission, .micPermission:
            // 手机上只能跳到豆仓自己的那一页设置
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #endif
        case .settings, .device: break      // 这两个要换页面，由界面自己处理
        }
    }

    func toast(_ icon: String, _ text: String, undo: [UUID] = [], seconds: Double? = nil) {
        let b = Banner(icon: icon, text: text, undo: undo)
        banner = b
        // 能撤销的多留一会儿，给人反应的时间
        Task { try? await Task.sleep(for: .seconds(seconds ?? (undo.isEmpty ? 3.5 : 7))); if banner == b { banner = nil } }
    }

    /// 录音豆是不是在充电盒里（在盒里时它在充电）。
    var inCase: Bool { info?.micCharging == true }
    /// 从菜单「小豆」里临时指定一个样子来看效果；nil 表示跟着真实状态走
    var mascotPreview: (mood: MascotMood, power: MascotPower)?
    /// 小豆该摆出哪种电量状态
    var mascotPower: MascotPower {
        if let mascotPreview { return mascotPreview.power }
        guard link == .ready, let info else { return .unknown }
        return MascotPower(battery: info.micBattery, charging: info.micCharging)
    }
    var log: [String] = []

    @ObservationIgnored private let ble = BLEClient()
    /// 得到 AI 录音卡（CardSync.swift）：和录音豆各连各的，下载下来的录音进同一个录音库。
    let card = CardSync()
    @ObservationIgnored private var crypto = CryptoSession()
    @ObservationIgnored private var job: PullJob?
    /// BLE 回调把完整帧直接送进接收管线，不再逐片回主线程。
    private nonisolated let receiveSlot = TransferReceiveSlot()
    /// 上一条管线的接收屏障：换文件前等它把已排队的包处理完。
    @ObservationIgnored private var lastPipeline: TransferReceivePipeline?
    /// 正在落盘的任务；此时断线不打断保存。
    @ObservationIgnored private var savingTransferID: UInt32?
    /// 正常接收/保存期间阻止空闲系统睡眠；完成、暂停、失败立即释放。
    @ObservationIgnored private let transferActivity = TransferActivityKeeper()
    /// 断点、片段和队列都放在数据根的 Transfers/ 下。BLE 与 Wi‑Fi 共用同一份。
    @ObservationIgnored lazy var transferStore = TransferStore(
        root: dataRoot.appendingPathComponent("Transfers", isDirectory: true))
    /// 启动时读到的用户原有任务；连接并核对设备清单后再恢复。
    @ObservationIgnored private var persistedTasks: [TransferTaskRecord] = []
    /// 连接、任务、续传尝试的代次：异步结果回主线程时用它挡住旧任务的数据。
    @ObservationIgnored private var connectionGeneration: UInt32 = 0
    @ObservationIgnored private var taskGeneration: UInt32 = 0
    /// 上一条没有正常收完：换文件前先让设备停下，再请求新文件。
    @ObservationIgnored private var stopBeforeNextPull = false
    /// 正在异步读断点/建管线；避免重复进入 startNextPull。
    @ObservationIgnored private var startingPull = false
    /// 正在异步准备中的任务 ID，供断线或取消全部下载时一并更新记录状态。
    @ObservationIgnored private var startingPullID: UInt32?
    /// 中止离线传输后，设备的传输会话不会随 stopTransfer 立即结束；
    /// 在链路重置完成前不能再请求下一个文件，否则设备会用结果码 4 拒绝。
    @ObservationIgnored private var sessionResetPending = false
    @ObservationIgnored private var sessionResetTask: Task<Void, Never>?
    /// 本次任务最近一次断开的 error domain/code 与恢复原因。
    @ObservationIgnored private var lastDisconnectError: (domain: String, code: Int)?
    @ObservationIgnored private var recoveryReason: String?
    /// 本次任务期间的 BLE 原始通知吞吐与队列延迟。
    @ObservationIgnored private var blePeakBytesPerSecond = 0.0
    @ObservationIgnored private var bleRateWeightedSum = 0.0
    @ObservationIgnored private var bleRateSeconds = 0.0
    @ObservationIgnored private var bleLatencyWeightedSum = 0.0
    @ObservationIgnored private var bleLatencyMaximum = 0.0
    @ObservationIgnored private var listPages: [RemoteFile] = []
    @ObservationIgnored private var listPage = 0
    @ObservationIgnored private var activeFileID: UInt32 = 0
    /// 设备眼里的「当前录音」：暂停不算结束，再开始会接着往这条里录。0 表示没有。
    @ObservationIgnored var currentDeviceFile: UInt32 = 0
    @ObservationIgnored private var listToken = 0
    @ObservationIgnored private var player: AVAudioPlayer?
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored var worker: Task<Void, Never>?
    @ObservationIgnored var workQueue: [UInt32] = []
    /// 要重新转写的录音：旧文字稿留到新的转出来为止
    @ObservationIgnored var retranscribing: Set<UInt32> = []
    /// 这几条重新转写时走云端（录音页「交给云端重转」），不管平时用哪个引擎。
    @ObservationIgnored var viaCloud: Set<UInt32> = []
    @ObservationIgnored var importingFiles: Set<String> = []
    @ObservationIgnored var reservedImportIDs: Set<UInt32> = []
    var importingCount = 0
    #if os(macOS)
    @ObservationIgnored var mcpServerProcess: Process?
    @ObservationIgnored var terminationObserver: NSObjectProtocol?
    var mcpServerRunning = false
    #endif

    private struct PullJob {
        /// 串行接收管线：头/切片/结束、解密、覆盖与检查点都在它自己的队列上。
        var pipeline: TransferReceivePipeline
        let started = Date.now
        var createdAt: Date
        var queueIndex: Int
        /// 带标记的切片序号在管线里；主线程只保留重试预算与断点进度基线。
        var progressBudget: TransferProgressBudget
        var retryBudget: RetryBudget { progressBudget.retryBudget }
        var lastReceivedBytes: Int { progressBudget.baselineBytes }
        var id: UInt32 { pipeline.fileID }
    }

    /// 示例数据模式（启动参数 -demo）：用 BeanPod/Demo/Recordings 里的示例录音库，不连蓝牙、不开 MCP、不同步飞书。
    /// 给 README 截图用，不碰真实录音（示例库由 scripts/make-demo-library.py 生成）。
    nonisolated static let demo = (BeanPodPaths.isQA && !CommandLine.arguments.contains("-qa-device"))
        || CommandLine.arguments.contains("-demo")
        || ProcessInfo.processInfo.environment["BEANPOD_DEMO"] == "1"

    /// 隔离数据根目录：启动参数 `-data-dir <绝对路径>`（优先）或环境变量 `BEANPOD_DATA_DIR`。
    /// 测试与自动化验收完全写入该目录（Recordings/、People/ 等都在其下），不碰正式库。优先级高于 `-demo`。
    /// QA 启动请用 `--args -demo -data-dir <独立测试目录>`：`-demo` 关蓝牙/MCP/飞书，`-data-dir` 指到临时库，二者缺一不可
    /// （只传 `-data-dir` 会照常连录音豆、列出设备录音；只传 `-demo` 会读固定的示例库）。
    nonisolated static var dataDir: URL? {
        let args = CommandLine.arguments
        let argument = args.firstIndex(of: "-data-dir").flatMap { args.dropFirst($0 + 1).first }
        let path = argument ?? ProcessInfo.processInfo.environment["BEANPOD_DATA_DIR"]
        let requested = path.flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        guard BeanPodPaths.isQA else { return requested }

        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let formal = support.appendingPathComponent("BeanPod").resolvingSymlinksInPath().pathComponents
        if let requested, path?.hasPrefix("/") == true {
            let resolved = requested.standardizedFileURL.resolvingSymlinksInPath()
            let candidate = resolved.pathComponents
            if !candidate.starts(with: formal), !formal.starts(with: candidate) {
                return resolved
            }
        }
        return support.appendingPathComponent("BeanPod QA", isDirectory: true)
    }

    /// 延迟到首次读取录音库时再解析路径：`-data-dir` 的隔离目录必须在
    /// `BeanStore` 的存储属性初始化之后仍然生效，不能退回正式库。
    @ObservationIgnored
    lazy var folder: URL = {
        let dir = dataRoot.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    /// 数据根目录：Recordings 与其平行的 People 等目录都放这里。
    var dataRoot: URL {
        if let dataDir = BeanStore.dataDir { return dataDir }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent(BeanStore.demo ? "BeanPod/Demo" : "BeanPod", isDirectory: true)
    }

    /// 本次启动的短标识；诊断日志用它把同一次运行的多条任务串起来。
    nonisolated static let sessionID = String(UUID().uuidString.prefix(8)).lowercased()

    nonisolated static var buildLabel: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        return "\(version)(\(build))"
    }

    /// BLE 回调在 bleQueue 上调用：传输帧直接进接收管线，其余控制帧按 FIFO 回主线程。
    private nonisolated func route(_ packet: Packet) {
        if receiveSlot.ingest(packet) { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.handle(packet) }
        }
    }

    private func recordBLETelemetry(_ telemetry: BLETelemetry) {
        guard job != nil, telemetry.seconds > 0 else { return }
        blePeakBytesPerSecond = max(blePeakBytesPerSecond, telemetry.bytesPerSecond)
        bleRateWeightedSum += telemetry.bytesPerSecond * telemetry.seconds
        bleRateSeconds += telemetry.seconds
        bleLatencyWeightedSum += telemetry.averageQueueLatencyMillis * telemetry.seconds
        bleLatencyMaximum = max(bleLatencyMaximum, telemetry.maximumQueueLatencyMillis)
    }

    private func recordDisconnect(domain: String?, code: Int) {
        guard let domain else { return }
        lastDisconnectError = (domain, code)
    }

    private func startWakeObserver() {
        #if os(macOS)
        let center = NSWorkspace.shared.notificationCenter
        _ = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.transferActivity.end()
                self.addLog("系统将要睡眠：释放活动断言，不阻止主动睡眠；连接中断按断点恢复")
            }
        }
        _ = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.addLog("系统已唤醒，检查蓝牙连接和断点")
                if self.job != nil {
                    self.recoveryReason = "wake"
                    self.transferActivity.begin()
                }
                if self.link == .ready {
                    self.refreshFiles()
                } else {
                    self.ble.reconnect()
                }
            }
        }
        #endif
    }

    init() {
        loadLibrary()
        // 上次退出时的下载队列在第一次列文件前就要拿到；示例模式不碰正式/示例库的断点。
        persistedTasks = Self.demo ? [] : transferStore.loadQueue()
        loadTrash()
        loadProjects()
        loadPeople()
        loadTaskFailures()
        guard startupUpgradeError == nil else { return }
        // 人物卡上次关闭前可能改过名/合并过：启动时把录音里的说话人标签和人物名单对齐一次
        syncPeopleToLibrary()
        loadUsageLedger()
        loadDigests()
        refreshASRAvailability()
        watchInbox()
        #if os(macOS)
        if !Self.demo, !BeanPodPaths.isQA {
            installCLI()
            if settings.httpMCPEnabled { startMCPServer() }
        }
        terminationObserver = NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.flushLibrarySync()   // 300 ms 防抖窗口内的修改也在退出前落盘
                self?.flushTransfersSync()  // 正常退出：最后一个检查点和队列同步落盘
                if !Self.demo { self?.stopMCPServer() }
            }
        }
        #endif
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if self?.settings.autoProcess == true { self?.upgradeRoughNotes() }
        }
        // 最近删除：到期的彻底删掉。启动时一次，之后每 6 小时一次
        Task { [weak self] in
            while let self {
                self.purgeTrash()
                self.purgeDictationAudio()
                try? await Task.sleep(for: .seconds(6 * 3600))
            }
        }
        ble.onLink = { [weak self] in self?.linkChanged($0) }
        ble.onFound = { [weak self] in self?.found = $0; self?.autoConnectIfObvious() }
        ble.onPacket = { [weak self] packet in self?.route(packet) }
        ble.onLog = { [weak self] in self?.addLog($0) }
        ble.onWriteError = { [weak self] in self?.addLog($0) }
        ble.onTelemetry = { [weak self] in self?.recordBLETelemetry($0) }
        ble.onDisconnectError = { [weak self] domain, code in self?.recordDisconnect(domain: domain, code: code) }
        addLog("会话 \(Self.sessionID) · 构建 \(Self.buildLabel)")
        guard !Self.demo else { addLog("示例数据模式：\(recordings.count) 条示例录音，不连设备"); return }
        startWakeObserver()
        ble.start()
        card.attach(self)
        // 没有记住的设备时，一打开就开始找，不用先点进设备页
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            if let self, self.link == .idle { self.scan() }
            self?.card.scanBriefly()
        }
        addLog("豆仓启动，本地录音 \(recordings.count) 条")
    }

    // MARK: 连接

    func scan() { ble.scan(); if card.link == .idle { card.scan() } }

    /// 附近只有一颗录音豆时，不用再点一下，直接连。用户主动断开过就不自动连，免得刚断开又连上。
    @ObservationIgnored var autoConnectAllowed = true
    @ObservationIgnored private var autoConnectTask: Task<Void, Never>?

    private func autoConnectIfObvious() {
        guard autoConnectAllowed, link == .scanning, autoConnectTask == nil else { return }
        guard found.filter(\.isBean).count == 1 else { return }
        autoConnectTask = Task { [weak self] in
            // 等一秒多，确认附近真的只有这一颗
            try? await Task.sleep(for: .milliseconds(1200))
            guard let self else { return }
            self.autoConnectTask = nil
            let beans = self.found.filter(\.isBean)
            if self.link == .scanning, beans.count == 1, let only = beans.first { self.connect(only) }
        }
    }
    func stopScan() { ble.stopScan(); card.stopScan() }

    // Wi‑Fi 快传要用到的几样（见 WiFiSync.swift）
    var sessionCrypto: CryptoSession { crypto }
    func dropBLEForWiFi() {
        cancelTransferSessionReset()
        autoConnectAllowed = false
        ble.disconnect(forget: false)
    }
    func resumeBLEAfterWiFi() { autoConnectAllowed = true; ble.reconnect() }
    /// BLE/Wi‑Fi 共用的活动断言入口。
    func beginTransferActivity() { transferActivity.begin() }
    func endTransferActivity() { transferActivity.end() }

    /// 切到 Wi‑Fi 前：把当前 BLE 传输停在检查点，排空接收管线，并把 BLE 队列挂起。
    /// 不清空片段、不自动标取消；后续用户选择“改用蓝牙”时还能从这里继续。
    @discardableResult
    func pauseActiveBLEForWiFi() async -> Bool {
        cancelTransferSessionReset()
        let active = job != nil
        if let running = job {
            let id = running.id
            let pipeline = running.pipeline
            job = nil; pull = nil; savingTransferID = nil
            stopBeforeNextPull = true
            receiveSlot.deactivate(pipeline)
            lastPipeline = pipeline
            transferActivity.end()
            ble.send(Command.stopTransfer())
            pipeline.stop(flush: true)
            await pipeline.drain()
            upsertRecord(id, state: .retryPaused, reason: "wifiHandoff")
        }
        let queued = queue
        queue.removeAll()
        for id in queued { upsertRecord(id, state: .retryPaused, reason: "wifiHandoff") }
        savePersistedTasks()
        return active
    }

    /// Wi‑Fi 任务状态使用同一份 queue.json；retryPaused 会阻止回连后自动被 BLE 拉起。
    func setWiFiTaskStates(_ ids: [UInt32], state: TransferTaskState, reason: String,
                           preservingSourceErrors: Bool = false) {
        for id in ids {
            if preservingSourceErrors,
               let existing = record(for: id)?.state,
               existing == .sourceChanged || existing == .sourceMissing {
                continue
            }
            upsertRecord(id, state: state, reason: reason)
        }
        savePersistedTasks()
    }
    /// 把一条录音从下载里拿掉：排着队的取消排队，正在传的停下。
    func dropFromDownloads(_ id: UInt32) {
        queue.removeAll { $0 == id }
        if job?.id == id {
            cancelPull(id)
        } else {
            upsertRecord(id, state: .cancelled, reason: "cancelled")
            savePersistedTasks()
        }
    }
    /// 这条录音是不是在排队等下载（蓝牙的队列，或者这一次快传里还没轮到的）。
    func isQueued(_ id: UInt32) -> Bool {
        queue.contains(id) || (wifi.map { $0.waiting.contains(id) } ?? false)
    }
    func connect(_ device: FoundDevice) {
        cancelTransferSessionReset()
        deviceName = device.name
        ble.connect(device.id)
    }
    func disconnect(forget: Bool = false) {
        cancelTransferSessionReset()
        autoConnectAllowed = false
        ble.disconnect(forget: forget)
        if forget {
            rememberedDeviceSerial = nil
            UserDefaults.standard.removeObject(forKey: "lastDeviceSerial")
        }
    }
    var waitingForKnownDevice: Bool { link == .connecting && ble.hasRememberedDevice }

    private func linkChanged(_ new: BLEClient.Link) {
        let old = link
        link = new
        if new == .ready, old != .ready {
            if sessionResetPending { addLog("录音豆回连，离线传输会话已重置，等待密钥协商") }
            cancelTransferSessionReset()
            toast("checkmark.circle.fill", String(localized: "录音豆已连接"))
            Self.chime()
        }
        if old == .ready, new != .ready, wifi == nil, !sessionResetPending {
            toast("wifi.slash", String(localized: "录音豆已断开"))
        }
        poller?.cancel()
        guard new == .ready else {
            connectionGeneration &+= 1
            // 正在保存时不打断：文件已经收齐，落盘不依赖蓝牙。
            if let job, savingTransferID != job.id { suspendPull(job.id) }
            // 排队的任务连同顺序一起落到 Transfers/queue.json，回连后恢复；不依赖自动下载开关。
            if !Self.demo {
                if let sid = startingPullID { upsertRecord(sid, state: .waitingForDevice, reason: "disconnected") }
                for id in queue { upsertRecord(id, state: .waitingForDevice, reason: "disconnected") }
            }
            // 录音中断线：实时字幕收个尾关掉。不关的话它会一直挂着，以后每次录音都开不起来
            if liveActive { Task { await endLiveTranscript() } }
            queue.removeAll()
            info = nil; encryptionReady = false; loadingList = false
            syncOnConnect = false
            // Wi‑Fi 快传是自己主动断开蓝牙的：还没下载的那几条正要传，不能从列表里清掉
            if wifi != nil { return }
            for i in recordings.indices { recordings[i].onDevice = false }
            // 正在保存的那条 downloaded 还是 false，但文件已经收齐；移除它会让保存成功后找不到记录。
            let saving = savingTransferID
            recordings.removeAll {
                RecordingRetention.shouldRemoveOnDisconnect(downloaded: $0.downloaded, id: $0.id, savingID: saving)
            }
            return
        }
        if let name = ble.connectedName, !name.isEmpty { deviceName = name }
        connectionGeneration &+= 1
        crypto = CryptoSession()
        syncOnConnect = settings.autoDownload
        reportOnConnect = true
        scratchTried = []
        currentDeviceFile = 0
        // 用 Mac 录到一半时录音豆自己连上了：计时属于 Mac 那条录音，不能清零
        if macRec == .off && !macStarting { sessionOpen = false; elapsedBase = 0; recordingSince = nil }
        Task {
            // 设备处理命令需要一点间隔，挨个发
            ble.send(Command.deviceInfo())
            try? await Task.sleep(for: .milliseconds(400))
            ble.send(Command.syncTime())
            try? await Task.sleep(for: .milliseconds(300))
            ble.send(Command.keyExchange(publicKey: crypto.publicKey))
            try? await Task.sleep(for: .milliseconds(400))
            refreshFiles()
        }
        poller = Task { [weak self] in
            // 平时一分钟问一次状态；录音的时候五秒问一次，这样在录音豆上按键停下，这边很快就知道
            var ticks = 0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                ticks += 1
                guard let self, !Task.isCancelled, self.link == .ready, self.job == nil else { continue }
                guard ticks % 12 == 0 || (self.info?.recording == true && self.macRec == .off) else { continue }
                self.ble.send(Command.deviceInfo())
            }
        }
    }

    // MARK: 设备操作

    var isRecording: Bool { macRec == .recording || (link == .ready && info?.recording == true) }

    /// 用这台 Mac 的麦克风录音时的状态。
    var macRec: MacRec = .off
    @ObservationIgnored var macRecorder: AVAudioRecorder?
    @ObservationIgnored var macMeter: Task<Void, Never>?
    @ObservationIgnored var macTap: SystemAudioTap?
    @ObservationIgnored var macMicStarted: Date?
    @ObservationIgnored var macStarting = false
    /// 录音豆连着，但这次想用 Mac 录。录音豆断开后自然就是用 Mac，不用管这个。
    var preferMac = false
    /// 点「开始录音」时声音从哪来。
    var sourceName: String { link == .ready && !preferMac ? displayDeviceName : macSource.name }
    var sourceIcon: String { link == .ready && !preferMac ? "dot.radiowaves.left.and.right" : macSource.icon }
    /// 用 Mac 录音时录哪一路：麦克风、电脑里的声音，还是两路一起。会记住上次的选择。
    var macSource: MacSource = MacSource(rawValue: UserDefaults.standard.string(forKey: "macSource") ?? "") ?? .mic {
        didSet { UserDefaults.standard.set(macSource.rawValue, forKey: "macSource") }
    }
    /// 现在这条是不是用 Mac 的麦克风在录。
    var recordingOnMac: Bool { macRec != .off }

    enum RecState { case idle, recording, paused }

    /// 录音豆现在的状态：没在录、正在录、录到一半暂停着。
    var recState: RecState {
        if macRec != .off { return macRec == .recording ? .recording : .paused }
        guard link == .ready else { return .idle }
        if info?.recording == true { return .recording }
        return sessionOpen ? .paused : .idle
    }

    /// 已经录了多久（暂停的时间不算）。
    func elapsed(at now: Date = .now) -> TimeInterval {
        elapsedBase + (recordingSince.map { max(0, now.timeIntervalSince($0)) } ?? 0)
    }

    func startRecording() {
        guard startupUpgradeError == nil else { return }
        if justRecorded != nil { keepJustRecorded() }   // 上一条还没说留不留就又开始录了：当作留着
        // 录音豆没连上：直接用这台 Mac 的麦克风录
        if link != .ready || preferMac, recState == .idle { startMacRecording(); return }
        guard link == .ready, recState == .idle else { return }
        ble.send(Command.startRecording())
        info?.recording = true          // 先把界面切过去，不等设备回话
        sessionOpen = true
        elapsedBase = 0
        recordingSince = .now
        liveMarks = []
        sessionStart = .now
        beginLiveTranscript(reset: true)
        confirmSoon()
    }

    func pauseRecording() {
        if macRec != .off { pauseMacRecording(); return }
        guard recState == .recording else { return }
        ble.send(Command.pauseRecording())
        elapsedBase = elapsed()
        recordingSince = nil
        info?.recording = false
        liveFlush = true
        confirmSoon()
    }

    func resumeRecording() {
        if macRec != .off { resumeMacRecording(); return }
        guard recState == .paused else { return }
        ble.send(Command.startRecording())
        info?.recording = true
        recordingSince = .now
        // 接着录：实时声音也接着要
        if live == nil { beginLiveTranscript(reset: false) }
        else if currentDeviceFile != 0 { ble.send(Command.pullFile(currentDeviceFile, offset: 0, realtime: true)) }
        confirmSoon()
    }

    /// 结束这条录音。结束后设备才把它当成一条完整的录音，才能下载；下次再录是新的一条。
    func finishRecording() {
        if macRec != .off { finishMacRecording(); return }
        guard link == .ready, recState != .idle else { return }
        let fid = currentDeviceFile, seconds = elapsed()
        ble.send(Command.stopRecording())
        if !liveMarks.isEmpty, let since = sessionStart {
            pendingMarks.append((since, currentDeviceFile, liveMarks))
        }
        // 先问一句留不留。问的这几秒里不下载、不整理；不知道是哪一条（录音豆没报编号）就不问，照旧直接下载
        let ask = settings.askKeep && fid != 0
        if ask { offerKeep(id: fid, seconds: seconds, from: displayDeviceName, onMac: false) }
        elapsedBase = 0
        recordingSince = nil
        info?.recording = false
        sessionOpen = false
        Task {
            await endLiveTranscript()
            try? await Task.sleep(for: .seconds(1))
            ble.send(Command.deviceInfo())
            try? await Task.sleep(for: .seconds(1))
            pullWhenListed = settings.autoDownload && !ask
            refreshFiles()
        }
    }

    /// 在录音豆上按键停下了录音（不是豆仓让它停的）。
    /// 以前只把状态改成「没在录」，列表里那条还挂着「正在录 · 还在录音豆里」，要手动刷新、手动下载。
    /// 现在：收掉实时出字，按设置问一句留不留，然后重新列一遍、把它下载下来转写整理。
    func deviceStopped(file: UInt32, finished: Bool, seconds: TimeInterval = 0) {
        addLog("录音豆自己停止了录音（\(finished ? "结束" : "停下")）：\(file)")
        liveFlush = true
        if !liveMarks.isEmpty, let since = sessionStart {
            pendingMarks.append((since, file, liveMarks))
            liveMarks = []
        }
        Task { await endLiveTranscript() }
        let ask = finished && settings.askKeep && file != 0 && !scratchFiles.contains(file)
        if ask { offerKeep(id: file, seconds: seconds, from: displayDeviceName, onMac: false) }
        else { syncOnConnect = syncOnConnect || settings.autoDownload; pullWhenListed = settings.autoDownload }
        // 稍等一下再列：设备刚停下时，列表里那条的结束时间还没写好
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            if !loadingList, job == nil { refreshFiles() }
        }
    }

    /// 在现在这个时刻打一个重点标记。
    func markNow() {
        guard recState == .recording else { return }
        addMark(elapsed())
        toast("flag.fill", String(localized: "标记了 \(clock(elapsed()))"))
    }

    /// 相隔不到两秒的标记算同一个：按一下标记键，设备会连着标好几个切片。
    private func addMark(_ t: TimeInterval) {
        guard !liveMarks.contains(where: { abs($0 - t) < 2 }) else { return }
        liveMarks.append(t)
    }

    /// 把一串标记时刻合并成干净的列表：排好序，挨得太近的只留一个。
    nonisolated static func mergeMarks(_ times: [TimeInterval]) -> [TimeInterval] {
        var out: [TimeInterval] = []
        for t in times.sorted() where out.last.map({ t - $0 >= 2 }) ?? true { out.append(t) }
        return out
    }

    /// 一个键的开关：没在录就开始，在录或暂停着就结束。
    func toggleRecording() {
        if recState == .idle { startRecording() } else { finishRecording() }
    }

    private func confirmSoon() {
        Task {
            try? await Task.sleep(for: .seconds(1))
            ble.send(Command.deviceInfo())
        }
    }

    func refreshFiles() {
        guard link == .ready, job == nil else { return }
        listToken += 1
        let token = listToken
        listPages = []; listPage = 0; activeFileID = 0; loadingList = true
        ble.send(Command.listFiles(page: 0))
        Task {
            try? await Task.sleep(for: .seconds(8))
            if token == listToken, loadingList { finishList(complete: false) }
        }
    }

    func send(_ frame: Data) { ble.send(frame) }

    /// 录音豆放回充电盒、或从盒里取出来。放回去的时候顺手把还没下载的录音同步下来。
    private func caseChanged(from old: Bool?, to new: Bool) {
        guard let old, old != new else { return }
        if new {
            let pending = recordings.filter { $0.onDevice && !$0.downloaded && !$0.inProgress }.count
            toast("battery.100percent.bolt", pending > 0 && settings.autoDownload ? String(localized: "已放回充电盒，开始同步 \(pending) 条录音") : String(localized: "已放回充电盒，正在充电"))
            if settings.autoDownload { pullWhenListed = true; refreshFiles() }
        } else {
            toast("mic.fill", String(localized: "录音豆已取出，可以开始录音"))
        }
    }

    func deleteFromDevice(_ id: UInt32) {
        guard link == .ready else { return }
        deletedOnDevice.insert(id)
        ble.send(Command.deleteFile(id))
    }

    // MARK: 收包

    /// 日志只记类型、编号、长度和必要的结果码；密钥协商、文件头、列表和切片载荷都不落日志。
    private func describe(_ p: Packet) -> String {
        switch (p.type, p.id) {
        case (0x2E, 0x01):
            return "密钥协商回包（载荷不记录，\(p.raw.count) 字节）"
        case (0x1A, 0x07):
            let id = p.raw.count >= 13 ? p.raw.u32le(9) : 0
            let units = p.raw.count >= 17 ? p.raw.u32le(13) : 0
            let code = p.raw.count > 95 ? p.raw[95] : 0xFF
            return "文件头 文件 \(id) 长度单元 \(units) 结果码 \(code)"
        case (0x1A, 0x0A):
            let id = p.raw.count >= 18 ? p.raw.u32le(14) : 0
            let ms = p.raw.count >= 14 ? p.raw.u32le(10) : 0
            return "结束通知 文件 \(id) 时长 \(ms) 毫秒"
        case (0x1A, 0x08), (0x1A, 0x12):
            return "切片包（载荷不记录，\(p.raw.count) 字节）"
        case (0x1A, 0x0E), (0x1B, 0x0E):
            return "文件列表（载荷不记录，\(p.raw.count) 字节）"
        case (0x1A, 0x06):
            let id = p.raw.count >= 13 ? p.raw.u32le(9) : 0
            return "录音状态 文件 \(id)"
        default:
            return "type \(String(format: "%02X", p.type)) id \(String(format: "%02X", p.id)) 长 \(p.raw.count)（载荷不记录）"
        }
    }

    private func handle(_ p: Packet) {
        let isSlice = p.matches(0x1A, 0x08) || p.matches(0x1A, 0x12)
        if !isSlice { addLog("← \(describe(p))") }

        switch (p.type, p.id) {
        case (0x01, 0x01):
            if let parsed = DeviceInfo(packet: p) {
                let wasInCase = info?.micCharging
                let wasRecording = info?.recording == true
                let hadSerialIdentity = rememberedDeviceSerial?.isEmpty == false
                let previousIdentity = deviceIdentity
                info = parsed
                deviceInfoAt = .now
                if !parsed.serial.isEmpty {
                    rememberedDeviceSerial = parsed.serial
                    UserDefaults.standard.set(parsed.serial, forKey: "lastDeviceSerial")
                    if !hadSerialIdentity, job == nil {
                        migrateTransferIdentity(from: previousIdentity)
                    }
                }
                caseChanged(from: wasInCase, to: parsed.micCharging)
                // 它刚才在录、现在停了，而且不是豆仓让它停的（豆仓点暂停或结束时会先把状态改掉，走不到这里）：
                // 是在录音豆上按的键。让实时出字把最后一句收掉，再重新列一遍，该同步的拉下来
                if wasRecording, !parsed.recording, macRec == .off {
                    deviceStopped(file: currentDeviceFile, finished: false)
                }
                // 正在用 Mac 录音时，计时归 Mac 那边管，录音豆报的状态不去动它
                if macRec == .off {
                    if parsed.recording, recordingSince == nil { recordingSince = .now; sessionOpen = true }
                    if !parsed.recording, let since = recordingSince { elapsedBase += Date.now.timeIntervalSince(since); recordingSince = nil }
                }
            }
        case (0x01, 0x03):
            let b = Array(p.payload)
            if b.count >= 2 {
                info?.micBattery = DeviceInfo.batteryPercent(b[0])
                info?.caseBattery = DeviceInfo.batteryPercent(b[1])
            }
        case (0x01, 0x04):
            let b = Array(p.payload)
            if b.count >= 2 {
                let wasInCase = info?.micCharging
                info?.micCharging = b[0] == 1; info?.caseCharging = b[1] == 1
                caseChanged(from: wasInCase, to: b[0] == 1)
            }
        case (0x18, 0x82):
            // 设备会把指令原样回显：01 是开始了，02 是暂停了。以它为准更新状态，
            // 否则语音输入松手后界面还以为在录，下一次按键会被当成「设备正忙」
            if p.isSuccess, let op = p.payload.first {
                // 豆仓自己点暂停、结束时会先把状态改掉；这里还当它在录，说明是在录音豆上按的键
                let fromDevice = macRec == .off && (info?.recording == true || sessionOpen)
                let file = currentDeviceFile
                switch op {
                case 1:
                    info?.recording = true; sessionOpen = true
                    if recordingSince == nil { recordingSince = .now }
                case 2:
                    if let since = recordingSince { elapsedBase += Date.now.timeIntervalSince(since) }
                    info?.recording = false; recordingSince = nil
                case 0:
                    let seconds = elapsed()
                    info?.recording = false; recordingSince = nil; elapsedBase = 0
                    sessionOpen = false; currentDeviceFile = 0
                    // 在录音豆上按键结束了这一条：和在豆仓里点「结束」一样，问留不留、然后下载转写
                    if fromDevice { deviceStopped(file: file, finished: true, seconds: seconds) }
                default: break
                }
            } else if live == nil {
                problem = Problem(title: String(localized: "录音豆没有开始录音"), detail: String(localized: "它可能正在传文件，或者电量太低。等几秒再点一次；还不行就把它放回充电盒再拿出来。"))
            }
        case (0x1A, 0x05):
            wifiReply = p
        case (0x2E, 0x01):
            encryptionReady = crypto.completeHandshake(p)
            addLog(encryptionReady ? "密钥协商成功" : "密钥协商失败")
            syncAfterConnect()
            // 清单可能比密钥协商先到：队列恢复要等会话密钥就绪，否则接收管线拿不到文件密钥。
            if encryptionReady { startNextPull() }
        case (0x1B, 0x0E), (0x1A, 0x0E):
            guard loadingList, let page = FileListPage(packet: p) else { return }
            listPages += page.files
            if page.activeFileID != 0 { activeFileID = page.activeFileID }
            if page.hasMore, listPage < 200 {
                listPage += 1
                listToken += 1
                let token = listToken
                ble.send(Command.listFiles(page: listPage))
                Task {
                    try? await Task.sleep(for: .seconds(8))
                    if token == listToken, loadingList { finishList(complete: false) }
                }
            } else {
                finishList()
            }
        case (0x1A, 0x10):
            addLog(p.isSuccess ? "设备已删除一条录音" : "设备拒绝删除")
            if p.isSuccess { refreshFiles() } else if scratchFiles.isEmpty { problem = Problem(title: String(localized: "录音豆没有删掉这条录音"), detail: String(localized: "它可能还在录这一条，或者正在传文件。结束录音、等传完再删。")) }
        case (0x1A, 0x06):
            if info?.recording == false { info?.recording = true }
            let b = Array(p.payload)
            // 记下正在录的是哪一条。以前只有开着实时出字才记，没开的时候结束录音就不知道该问哪一条、该删哪一条
            if b.count >= 4, macRec == .off, live == nil, recordingSince != nil {
                let fid = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
                if fid != 0 { currentDeviceFile = fid }
            }
            // 不是豆仓点的开始，是按了录音豆上的键：这边的计时、实时出字都要跟着启动。
            // 以前只把状态标成「录音中」，计时停在 0:00，要等一分钟一次的状态查询才突然开始走。
            if live == nil, recordingSince == nil, macRec == .off, b.count >= 4 {
                let fid = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
                if fid != 0 {
                    let resumed = sessionOpen && fid == currentDeviceFile   // 同一条录音暂停后接着录
                    addLog("录音豆自己开始录音了（\(resumed ? "接着录" : "新的一条")）：\(fid)")
                    currentDeviceFile = fid
                    sessionOpen = true
                    recordingSince = .now
                    if !resumed {
                        elapsedBase = 0
                        liveMarks = []
                        sessionStart = .now
                    }
                    beginLiveTranscript(reset: !resumed)
                    if !resumed { toast("record.circle", String(localized: "录音豆开始录音了")) }
                    return
                }
            }
            // 语音输入：设备报出新录音的 id，立刻要求它边录边传
            if live != nil, live?.fileID == nil, b.count >= 4 {
                let fid = UInt32(b[0]) | UInt32(b[1]) << 8 | UInt32(b[2]) << 16 | UInt32(b[3]) << 24
                if fid != 0 {
                    currentDeviceFile = fid
                    live?.fileID = fid
                    if live?.scratch == true { scratchFiles.insert(fid) }
                    ble.send(Command.pullFile(fid, offset: 0, realtime: true))
                }
            }
        case (0x1A, 0x07) where live != nil && job == nil:
            if let head = FileHead(packet: p) { live?.decryptor = crypto.fileDecryptor(head: head) }
            live?.lastActivity = .now
        case (0x1A, 0x08) where live != nil && job == nil, (0x1A, 0x12) where live != nil && job == nil:
            guard var l = live else { return }
            l.packets += 1
            if l.packets <= 2 { addLog("← 实时切片 #\(l.packets) 长 \(p.raw.count)（载荷不记录）") }
            for s in Slice.parse(p) where l.frames[s.sequence] == nil && s.sequence < 400_000 {
                l.frames[s.sequence] = l.decryptor?.decrypt(s.data, sequence: s.sequence) ?? s.data
                if s.marked, !l.scratch { addMark(Double(s.sequence) * 0.02) }
            }
            l.lastActivity = .now
            // 开头补齐了就叫停，不用把整段再传一遍
            if let until = l.fillUntil, (0..<until).allSatisfy({ l.frames[$0] != nil }) {
                l.fillUntil = nil
                ble.send(Command.stopTransfer())
            }
            live = l
        case (0x1A, 0x07), (0x1A, 0x08), (0x1A, 0x12), (0x1A, 0x0A):
            // 有下载任务时，文件头/切片/结束帧由接收管线在它自己的串行队列上接管；
            // 这里只可能是任务已结束后的残留帧，直接忽略，避免回主线程合并大 Data。
            break
        default:
            break
        }
    }

    /// complete 为 false：等清单超时了，只拿到一部分，不能拿来判断「哪些录音不见了」。
    private func finishList(complete: Bool = true) {
        loadingList = false
        listToken += 1
        let remote = Dictionary(listPages.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        currentDeviceFile = activeFileID
        // 一连上就发现设备上有条没结束的录音（比如在设备上按键录的）：界面上也要显示成暂停中
        if activeFileID != 0, !scratchFiles.contains(activeFileID) { sessionOpen = true }
        else if info?.recording != true {
            // 这条录音在录音豆那边已经结束了：这边的计时和实时出字也收尾
            if sessionOpen, macRec == .off {
                elapsedBase = 0; recordingSince = nil
                if live?.scratch == false { Task { await endLiveTranscript() } }
            }
            sessionOpen = false
        }
        let growing: UInt32? = info?.recording == true && activeFileID != 0 ? activeFileID : nil
        var merged: [Recording] = []
        for var r in recordings.filter(\.downloaded) {
            r.onDevice = remote[r.id] != nil
            r.inProgress = false
            // 本地这份比设备上的短（下载时还在录）：标成没下载，等录完重新下。
            // 旧文件先留着不删，新的下载成功后会自然覆盖它。
            if let f = remote[r.id], f.duration > r.duration + 1 {
                addLog("本地副本比设备上的短（\(Int(r.duration)) 秒 / \(Int(f.duration)) 秒），标记为待重新下载：\(r.id)")
                if playingID == r.id { stop() }
                var fresh = Recording(id: r.id, size: UInt32(f.audioBytes), date: f.startDate, duration: f.duration,
                                      onDevice: true, inProgress: f.id == growing)
                fresh.title = r.title; fresh.starred = r.starred
                merged.append(fresh)
                continue
            }
            merged.append(r)
        }
        let known = Set(merged.map(\.id))
        for f in remote.values where !known.contains(f.id) && !scratchFiles.contains(f.id) {
            merged.append(Recording(id: f.id, size: UInt32(f.audioBytes), date: f.startDate, duration: f.duration,
                                    onDevice: true, inProgress: f.id == growing))
        }
        saveLibrary()
        recordings = merged.sorted { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
        // 正在录的那条，开始时间就是它的 id
        if complete {
            let now = Set(remote.keys)
            let gone = lastDeviceFiles.subtracting(now).subtracting(deletedOnDevice)
            if reportOnConnect { reportOnConnect = false; reportConnected(gone: gone) }
            lastDeviceFiles = now
            deletedOnDevice.formIntersection(now)
        }
        restorePersistedTasks(remote: remote, complete: complete)
        if pullWhenListed { pullWhenListed = false; syncOnConnect = false; downloadAll() }
        syncAfterConnect()
        sweepScratch(remote: Set(remote.keys))
    }

    /// 重启/重连后：用设备清单核对原有任务，再按用户原来的顺序恢复。
    /// 不依赖自动下载开关；主动取消、用户暂停、连续失败的任务不会自动重启。
    private func restorePersistedTasks(remote: [UInt32: RemoteFile], complete: Bool) {
        // 清单超时时只有一部分，不能据此判定「源文件不存在」。
        guard complete, !Self.demo, link == .ready else { return }
        let identities = remote.mapValues {
            RemoteFileIdentity(fileID: $0.id, durationMs: $0.durationMs, audioBytes: $0.audioBytes)
        }
        let plan = TransferRestorePolicy.plan(records: persistedTasks, deviceID: deviceIdentity,
                                              remote: identities, activeFileID: activeFileID)
        persistedTasks = plan.records
        savePersistedTasks()
        guard !plan.resumeOrder.isEmpty else { return }
        let keep = queue.filter { !plan.resumeOrder.contains($0) && $0 != job?.id }
        queue = plan.resumeOrder.filter { $0 != job?.id } + keep
        addLog("恢复上次未完成的下载 \(plan.resumeOrder.count) 条：\(plan.resumeOrder.map(String.init).joined(separator: " "))")
        startNextPull()
    }

    /// 连上后第一份清单回来时一定说一句：有新录音（自动同步那边会说「开始同步」）、都同步过了、
    /// 或者上次在录音豆里的录音不见了又不是豆仓删的——录音豆同一时间只连一台设备，多半是手机那边连过、同步走了。
    private func reportConnected(gone: Set<UInt32>) {
        let open = sessionOpen ? currentDeviceFile : 0
        let pending = recordings.filter { $0.onDevice && !$0.downloaded && !$0.inProgress && $0.id != open }.count
        let missed = gone.filter { id in
            !recordings.contains { $0.id == id && $0.downloaded } && !trash.contains { $0.recording.id == id }
        }.count
        if !gone.isEmpty {
            addLog("上次在录音豆里的 \(gone.count) 条不在了，豆仓没删过（其中 \(missed) 条没下载过）：\(gone.sorted().map(String.init).joined(separator: " "))")
        }
        if pending > 0 {
            guard !settings.autoDownload else { return }
            announce("arrow.down.circle", String(localized: "录音豆里有 \(pending) 条新录音，自动下载关着，可以在录音列表里下载"))
        } else if !gone.isEmpty {
            announce("iphone", String(localized: "录音豆里没有新录音：上次在里面的 \(gone.count) 条不见了，可能被手机同步走了"),
                     body: (missed > 0 ? String(localized: "其中 \(missed) 条豆仓还没下载过。") : "")
                        + String(localized: "录音豆同一时间只连一台设备，手机上的录音豆 App 或飞书连过它的话，会把录音同步走，这期间新录的也在那边。"),
                     seconds: 10)
        } else if info?.recording != true, open == 0 {
            announce("checkmark.circle.fill", String(localized: "录音豆已连上，录音都同步过了"))
        }
    }

    /// 刚连上录音豆：把在外面录的、还没下载过的录音自动拉下来。
    /// 要等列表和密钥都到位；录音豆正在录的时候不抢它的蓝牙，等它停了再同步。
    private func syncAfterConnect() {
        guard syncOnConnect, link == .ready, encryptionReady, !loadingList, job == nil else { return }
        guard info?.recording != true else { return }
        syncOnConnect = false
        // 还没结束的那条（暂停中）设备不让下载，等用户点了「结束」再同步
        let open = sessionOpen ? currentDeviceFile : 0
        let pending = recordings.filter { $0.onDevice && !$0.downloaded && !$0.inProgress && $0.id != open }
        if !pending.isEmpty {
            addLog("刚连上，自动同步 \(pending.count) 条还没下载的录音")
            announce("arrow.down.circle.fill", String(localized: "录音豆里有 \(pending.count) 条新录音，开始同步"), body: String(localized: "下载完会自动转写整理。"))
            pending.filter { !isBlockedAutomatically($0.id) }.forEach { download($0.id) }
        } else if open != 0, recordings.contains(where: { $0.id == open && !$0.downloaded }) {
            toast("pause.circle.fill", String(localized: "录音豆里有一条还没结束的录音，点「结束」后会同步过来"))
        }
    }

    /// 清掉语音输入留在设备上的临时录音。每条每次连接只试一回，避免删不掉时反复重试。
    private func sweepScratch(remote: Set<UInt32>) {
        scratchFiles.formIntersection(remote)          // 设备上已经没有的，不用再记
        guard live == nil, job == nil else { return }
        guard let next = scratchFiles.first(where: { !scratchTried.contains($0) && $0 != activeFileID }) else { return }
        scratchTried.insert(next)
        addLog("清理语音输入的临时录音 \(next)")
        deletedOnDevice.insert(next)
        ble.send(Command.deleteFile(next))
    }

    // MARK: 下载

    func download(_ id: UInt32) {
        guard link == .ready, !queue.contains(id), job?.id != id,
              recordings.contains(where: { $0.id == id && $0.onDevice && !$0.downloaded && !$0.inProgress }) else { return }
        // 显式重试：清掉连续无进展计数，把任务重新排到队尾。
        let index = (persistedTasks.map(\.queueIndex).max() ?? 0) + 1
        upsertRecord(id, state: .queued, reason: nil, queueIndex: index, noProgress: 0)
        savePersistedTasks()
        queue.append(id)
        startNextPull()
    }

    func downloadAll() {
        recordings.filter { $0.onDevice && !$0.downloaded && !$0.inProgress && !isBlockedAutomatically($0.id) }
            .forEach { download($0.id) }
    }

    /// 自动下载/恢复不能把用户取消、暂停或连续失败的任务重新拉起来。
    private func isBlockedAutomatically(_ id: UInt32) -> Bool {
        guard let record = record(for: id) else { return false }
        return switch record.state {
        case .cancelled, .pausedByUser, .retryPaused, .sourceMissing, .sourceChanged: true
        case .queued, .receiving, .waitingForDevice: false
        }
    }

    /// 用户主动暂停下载：保留片段，不自动重启。
    func pauseDownload(_ id: UInt32) {
        guard savingTransferID != id else { return }
        if let running = job, running.id == id {
            let pipeline = running.pipeline
            Task { @MainActor [weak self] in
                guard let self, let current = self.job, current.id == id,
                      current.pipeline === pipeline, self.savingTransferID != id else { return }
                let snapshot = await pipeline.snapshot()
                let metrics = await pipeline.currentMetrics()
                guard let current = self.job, current.id == id,
                      current.pipeline === pipeline, self.savingTransferID != id else { return }
                self.pausePull(id, .userPaused, snapshot: snapshot,
                               recoveredBytes: snapshot.receivedBytes, metrics: metrics)
            }
            return
        }
        queue.removeAll { $0 == id }
        upsertRecord(id, state: .pausedByUser, reason: "userPaused")
        savePersistedTasks()
        // 正在异步启动/排队的这一条被暂停后，后面的任务不能一直等人来推。
        advanceQueueAfterStartAttempt()
    }

    func cancelDownloads() {
        let queued = queue
        queue.removeAll()
        if let job { cancelPull(job.id) }
        if let sid = startingPullID { upsertRecord(sid, state: .cancelled, reason: "cancelled") }
        for id in queued { upsertRecord(id, state: .cancelled, reason: "cancelled") }
        savePersistedTasks()
    }

    /// 明确操作：放弃这条任务的断点并清理它的临时片段。只动这个任务。
    func abandonTransfer(_ id: UInt32) {
        let device = deviceIdentity
        if let running = job, running.id == id {
            let pipeline = running.pipeline
            job = nil; pull = nil; savingTransferID = nil
            stopBeforeNextPull = false
            receiveSlot.deactivate(pipeline)
            lastPipeline = pipeline
            transferActivity.end()
            ble.send(Command.stopTransfer())
            prepareTransferSessionReset("abandon")
            pipeline.stop(flush: false) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.transferStore.discard(deviceID: device, fileID: id)
                    self.beginTransferSessionReconnect()
                }
            }
        } else {
            transferStore.discard(deviceID: device, fileID: id)
        }
        queue.removeAll { $0 == id }
        removeRecord(id)
        savePersistedTasks()
        addLog("已放弃下载并清理临时片段：\(id)")
        advanceQueueAfterStartAttempt()
    }

    private func startNextPull() {
        guard job == nil, !startingPull, link == .ready, encryptionReady, wifi == nil,
              !sessionResetPending, !queue.isEmpty else {
            pumpProcessingIfIdle()
            return
        }
        startingPull = true
        let id = queue.removeFirst()
        guard let rec = recordings.first(where: { $0.id == id }) else {
            startingPull = false
            return startNextPull()
        }
        startingPullID = id
        let stored = record(for: id)
        taskGeneration &+= 1
        let generation = TransferGeneration(connection: connectionGeneration, task: taskGeneration)
        upsertRecord(id, state: .receiving, reason: nil)
        savePersistedTasks()
        pull = PullProgress(id: id, received: 0, expected: Int(rec.size))
        Task { @MainActor [weak self] in
            guard let self else { return }
            // 排空/等屏障/读检查点这三处挂起期间，用户可能暂停或取消这条任务、断线、切 Wi‑Fi。
            // 每次恢复执行前都由统一的启动顺序重新校验门禁；被中止后清理启动标记并推进队列。
            let outcome = await TransferStartSequence.awaitStart(
                id: id,
                environment: { [weak self] in
                    self?.startEnvironment(recordStateFor: id)
                        ?? TransferStartEnvironment(hasActiveJob: true, linkReady: false,
                                                    encryptionReady: false, wifiActive: true,
                                                    recordState: nil)
                },
                drain: { [weak self] in await self?.lastPipeline?.drain() },
                stopBarrierPending: { [weak self] in self?.stopBeforeNextPull ?? false },
                consumeStopBarrier: { [weak self] in self?.stopBeforeNextPull = false },
                stopBarrierWait: { try? await Task.sleep(for: .milliseconds(400)) },
                loadCheckpoint: { [weak self] in
                    guard let self else { return nil }
                    let device = self.deviceIdentity
                    guard self.transferStore.partialByteCount(deviceID: device, fileID: id) > 0 else { return nil }
                    return await self.transferStore.load(deviceID: device, fileID: id)
                }
            )
            self.finishStartingPull(id: id)

            var checkpoint: StoredTransfer?
            switch outcome {
            case .aborted:
                self.advanceQueueAfterStartAttempt()
                return
            case .waitingForDevice:
                self.upsertRecord(id, state: .waitingForDevice, reason: "disconnected")
                self.savePersistedTasks()
                self.advanceQueueAfterStartAttempt()
                return
            case .ready(let readyCheckpoint):
                checkpoint = readyCheckpoint
            }
            let device = self.deviceIdentity
            if let checkpoint, !checkpoint.data.isEmpty {
                self.recoveryReason = self.recoveryReason ?? "checkpointResume"
                self.addLog("从断点续传 \(id)：连续 \(checkpoint.checkpoint.contiguousSlices) 片，请求偏移 \(ResumeOverlap.requestUnits(contiguousSlices: checkpoint.checkpoint.contiguousSlices))（166 字节单元）")
            } else {
                self.lastDisconnectError = nil
                self.recoveryReason = nil
                self.blePeakBytesPerSecond = 0
                self.bleRateWeightedSum = 0
                self.bleRateSeconds = 0
                self.bleLatencyWeightedSum = 0
                self.bleLatencyMaximum = 0
                if self.transferStore.partialByteCount(deviceID: device, fileID: id) > 0 {
                    self.addLog("断点不可用（sidecar 损坏或片段不完整），从 0 重新开始并覆盖旧片段：\(id)")
                }
            }

            let initialBytes = checkpoint?.data.count ?? 0
            let expected = checkpoint?.checkpoint.expectedBytes ?? (rec.size > 0 ? Int(rec.size) : nil)
            let durationMs = checkpoint?.checkpoint.durationMs ?? (rec.duration > 0 ? UInt32(rec.duration * 1000) : nil)
            self.pull = PullProgress(id: id, received: initialBytes, expected: expected ?? Int(rec.size))
            let store = self.transferStore
            let pipeline = TransferReceivePipeline(
                fileID: id,
                expectedBytes: expected,
                generation: generation,
                resumingFrom: checkpoint.map { [UInt8]($0.data) },
                decryptorFactory: self.crypto.fileKeyFactory(),
                context: TransferReceiveContext(deviceID: device, durationMs: durationMs,
                                               createdAt: stored?.createdAt ?? .now),
                checkpointWriter: { update in
                    try store.writeCheckpointSynchronously(update)
                },
                resumingMarks: checkpoint.map { $0.checkpoint.committedMarks } ?? []
            )
            self.attachPipelineCallbacks(pipeline, id: id)
            let job = PullJob(
                pipeline: pipeline,
                createdAt: stored?.createdAt ?? .now,
                queueIndex: stored?.queueIndex ?? 0,
                progressBudget: TransferProgressBudget(
                    baselineBytes: initialBytes,
                    retryBudget: RetryBudget(consecutiveNoProgress: stored?.noProgressAttempts ?? 0)
                )
            )
            self.job = job
            self.lastPipeline = pipeline
            self.receiveSlot.activate(pipeline)
            self.transferActivity.begin()
            pipeline.start()
            let offsetUnits = checkpoint.map { ResumeOverlap.requestUnits(contiguousSlices: $0.checkpoint.contiguousSlices) } ?? 0
            self.ble.send(Command.pullFile(id, offset: offsetUnits))
        }
    }

    /// 启动尝试结束后必须清掉门禁，否则下一条会被 `startingPull` 永久挡住。
    private func finishStartingPull(id: UInt32) {
        startingPull = false
        startingPullID = nil
        if pull?.id == id { pull = nil }
    }

    /// 启动被取消/暂停/断线中止后，若仍允许蓝牙下载且有后续任务，自动调度下一条。
    /// 取消全部（队列已清空）、断线（链路未就绪）和切 Wi‑Fi（wifiActive）都会被这个判断挡住。
    private func advanceQueueAfterStartAttempt() {
        guard TransferQueueAdvance.canAdvance(
            queueEmpty: queue.isEmpty,
            environment: startEnvironment(recordStateFor: nil)
        ) else {
            pumpProcessingIfIdle()
            return
        }
        startNextPull()
    }

    private func startEnvironment(recordStateFor id: UInt32?) -> TransferStartEnvironment {
        let recordState: TransferTaskState? = if let id { record(for: id)?.state } else { nil }
        return TransferStartEnvironment(hasActiveJob: job != nil, linkReady: link == .ready,
                                        encryptionReady: encryptionReady, wifiActive: wifi != nil,
                                        recordState: recordState,
                                        sessionResetPending: sessionResetPending)
    }

    /// 中止传输会留下设备端的离线会话。先由调用方发送 stopTransfer、落完检查点，
    /// 再由这里断链并回连，避免下一条文件的文件头被设备以“忙”拒绝。
    private func prepareTransferSessionReset(_ reason: String) {
        guard !Self.demo, link == .ready else { return }
        sessionResetPending = true
        addLog("传输中止（\(reason)）：等待检查点落盘后重置蓝牙会话")
    }

    private func beginTransferSessionReconnect() {
        guard !Self.demo, sessionResetPending, link == .ready else { return }
        sessionResetTask?.cancel()
        sessionResetTask = Task { @MainActor [weak self] in
            // 给 stopTransfer 命令留出写入时间，避免断链时把它从待写队列清掉。
            try? await Task.sleep(for: .milliseconds(500))
            guard let self, !Task.isCancelled, self.sessionResetPending,
                  self.link == .ready else { return }
            self.addLog("重置离线传输会话：断开蓝牙")
            self.ble.disconnect(forget: false)
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, self.sessionResetPending else { return }
            self.autoConnectAllowed = true
            self.addLog("回连录音豆，等待密钥重新协商")
            self.ble.reconnect()
        }
    }

    private func cancelTransferSessionReset() {
        sessionResetTask?.cancel()
        sessionResetTask = nil
        sessionResetPending = false
    }

    private func attachPipelineCallbacks(_ pipeline: TransferReceivePipeline, id: UInt32) {
        pipeline.onHead = { [weak self] expected in
            MainActor.assumeIsolated {
                guard let self, self.job?.pipeline === pipeline else { return }
                if let expected, expected > 0 {
                    self.pull = PullProgress(id: id, received: self.pull?.received ?? 0, expected: expected)
                }
            }
        }
        pipeline.onProgress = { [weak self, weak pipeline] progress in
            MainActor.assumeIsolated {
                guard let self, let pipeline, var job = self.job, job.pipeline === pipeline else { return }
                if job.progressBudget.observe(receivedBytes: progress.receivedBytes) {
                    self.job = job
                }
                self.pull = PullProgress(id: id, received: progress.receivedBytes,
                                         expected: progress.expectedBytes ?? 0)
            }
        }
        pipeline.onCheckpoint = { [weak self, weak pipeline] slices, writeMillis in
            MainActor.assumeIsolated {
                guard let self, let pipeline, self.job?.pipeline === pipeline else { return }
                self.addLog("检查点：连续 \(slices) 片，写盘 \(String(format: "%.1f", writeMillis)) ms")
            }
        }
        pipeline.onResume = { [weak self, weak pipeline] offset, contiguous in
            MainActor.assumeIsolated {
                guard let self, let pipeline, self.job?.pipeline === pipeline else { return }
                self.recoveryReason = "gapResume"
                self.addLog("停顿观察：按缺口续传（偏移 \(offset)，连续 \(contiguous) 片）")
                self.ble.send(Command.pullFile(id, offset: offset))
            }
        }
        pipeline.onLog = { [weak self] text in
            MainActor.assumeIsolated { self?.addLog(text) }
        }
        pipeline.onReady = { [weak self, weak pipeline] completion in
            MainActor.assumeIsolated {
                guard let self, let pipeline, self.job?.pipeline === pipeline else { return }
                self.finishPull(completion: completion, pipeline: pipeline)
            }
        }
        pipeline.onPause = { [weak self, weak pipeline] reason, snapshot, recovered, metrics in
            MainActor.assumeIsolated {
                guard let self, let pipeline, self.job?.pipeline === pipeline else { return }
                self.pausePull(id, reason, snapshot: snapshot, recoveredBytes: recovered, metrics: metrics)
            }
        }
        pipeline.onFailure = { [weak self, weak pipeline] failure, snapshot, metrics in
            MainActor.assumeIsolated {
                guard let self, let pipeline, self.job?.pipeline === pipeline else { return }
                self.failPull(id, Self.message(for: failure), failure: failure,
                              snapshot: snapshot, metrics: metrics)
            }
        }
    }

    private static func message(for failure: TransferFailure) -> String? {
        switch failure {
        case .fileHeadMismatch(let expected, let got):
            String(localized: "设备回的文件不是这一条（回的是 \(got)）。为避免把别的录音拼进来，这次先停下，请重试。")
        case .fileHeadRejected(let code):
            String(localized: "录音豆没打开这条录音（错误码 \(code)）。它可能还在录、已经被别的设备同步走或读不了，刷新列表后再试。")
        case .keyNotReady:
            String(localized: "这条录音的文件密钥没解开。请断开重连后再试。")
        case .unknownLength:
            String(localized: "设备说传完了，但这条录音的总长度不确定，暂时不能确认已经收全。录音还在录音豆里，请重试。")
        case .coverageIncomplete(let missing):
            String(localized: "设备说传完了，但从头开始还缺 \(missing) 片。断点已保留，可以重新下载。")
        case .decodeFailed(let message), .saveFailed(let message), .other(let message):
            message
        case .endMismatch, .endWithoutFileHead:
            nil
        }
    }

    // MARK: 断点与队列

    var deviceIdentity: String {
        DeviceIdentity.transferID(serial: info?.serial ?? rememberedDeviceSerial,
                                  legacyKey: ble.stableDeviceKey)
    }

    private func migrateTransferIdentity(from oldID: String) {
        let newID = deviceIdentity
        guard oldID != newID else { return }
        let fileIDs = persistedTasks.filter { $0.deviceID == oldID }.map(\.fileID)
        guard !fileIDs.isEmpty else { return }
        let migrated = transferStore.migrateDevice(from: oldID, to: newID, fileIDs: fileIDs)
        guard !migrated.isEmpty else { return }
        for index in persistedTasks.indices where persistedTasks[index].deviceID == oldID
            && migrated.contains(persistedTasks[index].fileID) {
            persistedTasks[index].deviceID = newID
        }
        savePersistedTasks()
        addLog("传输设备身份已统一：迁移 \(migrated.count) 条任务及断点")
    }

    private func record(for id: UInt32) -> TransferTaskRecord? {
        persistedTasks.first { $0.deviceID == deviceIdentity && $0.fileID == id }
    }

    private func upsertRecord(
        _ id: UInt32,
        state: TransferTaskState,
        reason: String? = nil,
        queueIndex: Int? = nil,
        noProgress: Int? = nil
    ) {
        guard !Self.demo else { return }
        let device = deviceIdentity
        let rec = recordings.first { $0.id == id }
        if let i = persistedTasks.firstIndex(where: { $0.deviceID == device && $0.fileID == id }) {
            persistedTasks[i].state = state
            persistedTasks[i].reason = reason
            persistedTasks[i].updatedAt = .now
            if let queueIndex { persistedTasks[i].queueIndex = queueIndex }
            if let noProgress { persistedTasks[i].noProgressAttempts = noProgress }
            if let rec {
                if rec.size > 0 { persistedTasks[i].expectedBytes = Int(rec.size) }
                if rec.duration > 0 { persistedTasks[i].durationMs = UInt32(rec.duration * 1000) }
            }
        } else {
            persistedTasks.append(TransferTaskRecord(
                deviceID: device,
                fileID: id,
                expectedBytes: rec.flatMap { $0.size > 0 ? Int($0.size) : nil },
                durationMs: rec.flatMap { $0.duration > 0 ? UInt32($0.duration * 1000) : nil },
                createdAt: .now,
                queueIndex: queueIndex ?? ((persistedTasks.map(\.queueIndex).max() ?? 0) + 1),
                state: state,
                noProgressAttempts: noProgress ?? 0,
                reason: reason
            ))
        }
    }

    private func removeRecord(_ id: UInt32) {
        let device = deviceIdentity
        persistedTasks.removeAll { $0.deviceID == device && $0.fileID == id }
    }

    private func savePersistedTasks() {
        guard !Self.demo else { return }
        transferStore.saveQueue(persistedTasks)
    }

    /// 正常退出：接收管线在自己的队列上同步写完最后一个检查点，再同步写队列。
    private func flushTransfersSync() {
        guard !Self.demo else { return }
        job?.pipeline.flushSynchronously()
        transferActivity.end()
        transferStore.saveQueueSynchronously(persistedTasks)
    }

    /// 意外断线：保留片段和连续范围，状态改为「等待设备」，不当作失败。
    private func suspendPull(_ id: UInt32) {
        guard let j = job, j.id == id else { return }
        let pipeline = j.pipeline
        let received = j.lastReceivedBytes
        job = nil; pull = nil; savingTransferID = nil
        stopBeforeNextPull = true
        receiveSlot.deactivate(pipeline)
        lastPipeline = pipeline
        transferActivity.end()
        pipeline.stop(flush: true) { [weak self, weak pipeline] in
            MainActor.assumeIsolated {
                guard let self else { return }
                // 断线后极快回连可能已经为同一 id 建了新管线；旧回调只能改自己的记录。
                // 只拦“同一 id 已换管线”，job 已换成另一条文件时仍要更新这条旧记录。
                if let pipeline, let current = self.job,
                   current.id == id, current.pipeline !== pipeline { return }
                self.upsertRecord(id, state: .waitingForDevice, reason: "disconnected")
                self.savePersistedTasks()
                self.addLog("连接断开：保留断点（本次已收 \(received) 字节），等待设备回来")
            }
        }
    }

    /// 完成屏障：管线已经处理完所有已排队的包并写完最后一个检查点，这里才做封装/解码/原子提交。
    private func finishPull(completion: TransferReceiveCompletion, pipeline: TransferReceivePipeline) {
        guard let j = job, j.id == pipeline.fileID, j.pipeline === pipeline else { return }
        let id = j.id
        let data = completion.data
        guard !data.isEmpty else {
            failPull(id, String(localized: "这条录音是空的。录音豆里这一条没有声音数据，可能刚开始就结束了。"),
                     failure: .other("empty"), snapshot: nil, metrics: completion.metrics)
            return
        }
        savingTransferID = id
        pull = nil
        stopBeforeNextPull = false
        receiveSlot.deactivate(pipeline)
        lastPipeline = pipeline
        pipeline.stop(flush: false)
        let marks = completion.marks
        let started = j.started
        let expectedDuration = recordings.first { $0.id == id }?.duration
        Task { @MainActor [weak self] in
            guard let self else { return }
            let (ok, decodeMillis) = await self.storeAudioAsync(id: id, data: data, sliceMarks: marks,
                                                                 expectedDuration: expectedDuration)
            // 保存期间用户取消又重下同一 fileID：旧回调不能清掉新任务的 job/活动断言。
            guard let current = self.job, current.id == id, current.pipeline === pipeline else { return }
            let diagnostics = self.makeDiagnostics(
                id: id,
                metrics: completion.metrics,
                decodeMillis: decodeMillis,
                totalMillis: Date.now.timeIntervalSince(started) * 1000,
                outcome: ok ? "completed" : "saveFailed"
            )
            self.addLog(diagnostics.logLine())
            self.job = nil
            self.savingTransferID = nil
            self.transferActivity.end()
            // 这条管线已经收齐并写完检查点，不再需要屏障；留着它会常驻一整条录音的连续缓冲。
            if self.lastPipeline === pipeline { self.lastPipeline = nil }
            if ok {
                self.recordSuccessfulTiming("transfer.ble", started: started)
                self.lastDisconnectError = nil
                self.recoveryReason = nil
            } else {
                self.upsertRecord(id, state: .retryPaused, reason: "saveFailed")
            }
            self.savePersistedTasks()
            self.pumpProcessingIfIdle()
            guard !self.queue.isEmpty else { return }
            // 还有下一条要下：让设备歇一秒半再要，不然它容易只回文件头
            try? await Task.sleep(for: .seconds(1.5))
            self.startNextPull()
        }
    }

    /// 有界重排：把同一条任务放回队尾再试。不新建任务，也不越过用户的暂停/取消。
    private func requeueForRetry(_ id: UInt32) {
        if !queue.contains(id) { queue.append(id) }
        let index = (persistedTasks.map(\.queueIndex).max() ?? 0) + 1
        upsertRecord(id, state: .queued, reason: "retry", queueIndex: index)
        savePersistedTasks()
    }

    /// 可恢复暂停：保留片段，不保存、不标完成，也不自动回连重启。
    private func pausePull(
        _ id: UInt32,
        _ reason: TransferPauseReason,
        snapshot: TransferProgress? = nil,
        recoveredBytes: Int = 0,
        metrics: TransferReceiveMetrics? = nil
    ) {
        guard let j = job, j.id == id else { return }
        var budget = j.retryBudget
        // 停顿/缺片：预算内真的放回队尾再试；预算用尽或别的原因才停下。
        var retry: TransferRetryAction?
        switch reason {
        case .contentMismatch, .checkpointUnreadable:
            _ = budget.record(progressed: false)
        case .awaitingReconnect, .userPaused:
            break
        case .stalled:
            retry = TransferRetryPolicy.afterStall(budget: &budget, reason: "stalled")
        case .missingSlices:
            retry = TransferRetryPolicy.afterStall(budget: &budget, reason: "missingSlices")
        }
        var requeue = false
        if case .some(.requeue) = retry { requeue = true }
        let progress = snapshot ?? TransferProgress(fileID: id, receivedBytes: j.lastReceivedBytes,
                                                   expectedBytes: nil, contiguousSlices: 0,
                                                   packetCount: 0, duplicateSlices: 0,
                                                   conflictSlices: 0, rejectedSlices: 0)
        let pipeline = j.pipeline
        job = nil; pull = nil; savingTransferID = nil
        stopBeforeNextPull = true
        receiveSlot.deactivate(pipeline)
        lastPipeline = pipeline
        transferActivity.end()
        ble.send(Command.stopTransfer())
        prepareTransferSessionReset("suspend")
        pipeline.stop(flush: true) { [weak self] in
            MainActor.assumeIsolated { self?.beginTransferSessionReconnect() }
        }

        let detail: String
        let state: TransferTaskState
        let reasonCode: String
        switch reason {
        case .awaitingReconnect:
            detail = String(localized: "连接断开了。断点已保留，重新连上后会接着传。")
            state = .waitingForDevice; reasonCode = "disconnected"
        case .stalled(let attempts):
            detail = String(localized: "连续 \(attempts) 次没有收到新的音频。断点已保留，把录音豆靠近电脑后再点下载。")
            state = requeue ? .queued : .retryPaused; reasonCode = "stalled"
        case .missingSlices(let count):
            detail = String(localized: "设备说传完了，但从头开始还缺 \(count) 片。断点已保留，可以重新下载。")
            state = requeue ? .queued : .retryPaused; reasonCode = "missingSlices"
        case .checkpointUnreadable:
            detail = String(localized: "磁盘上的断点损坏了。片段还在，可以重试；如果仍失败，请放弃后重新下载。")
            state = .retryPaused; reasonCode = "checkpointCorrupt"
        case .contentMismatch:
            detail = String(localized: "续传校验发现内容和已存片段不一致，已保留原片段、没有混拼。请重试；若仍失败，请放弃后重新下载。")
            state = .sourceChanged; reasonCode = "overlapMismatch"
        case .userPaused:
            detail = String(localized: "已暂停下载。断点已保留，再点下载会从断点继续。")
            state = .pausedByUser; reasonCode = "userPaused"
        }

        upsertRecord(id, state: state, reason: reasonCode, noProgress: budget.consecutiveNoProgress)
        savePersistedTasks()
        addLog(makeDiagnostics(id: id, metrics: metrics ?? TransferReceiveMetrics(),
                               decodeMillis: 0, totalMillis: Date.now.timeIntervalSince(j.started) * 1000,
                               outcome: "paused/\(reasonCode)").logLine())
        addLog("暂停时已保留 \(progress.receivedBytes) 字节断点，连续 \(progress.contiguousSlices) 片")
        if case .userPaused = reason {
            addLog("用户暂停下载 \(id)：保留 \(progress.receivedBytes) 字节、\(progress.contiguousSlices) 片断点")
            advanceQueueAfterStartAttempt()
            return
        }
        if requeue {
            // 预算内：同一条任务放回队尾，真的会再试，不再只把状态写成 .queued。
            addLog("按重试预算重排 \(id)（连续无进展 \(budget.consecutiveNoProgress) 次，断点 \(progress.contiguousSlices) 片）")
            requeueForRetry(id)
            pumpProcessingIfIdle()
            startNextPull()
            return
        }
        let rec = recordings.first { $0.id == id }
        recordTaskFailure(TaskFailure(kind: .download,
                                      title: rec?.displayTitle ?? String(localized: "录音 \(id)"),
                                      message: detail, recordingID: id,
                                      isMaterial: rec?.isMaterial ?? false))
        problem = Problem(title: String(localized: "这条录音没下载下来"), detail: detail, action: .download(id))
        addLog("下载暂停（可恢复）：\(detail)")
        advanceQueueAfterStartAttempt()
    }

    /// 主动取消：保留设备上的录音和片段，不自动回连重启。
    private func cancelPull(_ id: UInt32) {
        guard let j = job, j.id == id else { return }
        let pipeline = j.pipeline
        job = nil; pull = nil; savingTransferID = nil
        stopBeforeNextPull = false
        receiveSlot.deactivate(pipeline)
        lastPipeline = pipeline
        transferActivity.end()
        ble.send(Command.stopTransfer())
        prepareTransferSessionReset("cancel")
        pipeline.stop(flush: true) { [weak self] in
            MainActor.assumeIsolated { self?.beginTransferSessionReconnect() }
        }
        upsertRecord(id, state: .cancelled, reason: "cancelled")
        savePersistedTasks()
        addLog("已取消下载 \(id)")
        pumpProcessingIfIdle()
        advanceQueueAfterStartAttempt()
    }

    /// 异步落盘版：OggOpus 封装与 Opus 解码在后台串行执行，先写候选文件，
    /// 全部成功后再原子替换正式文件；失败不碰已有的有效录音，也不触发转写。
    /// 返回是否成功，以及封装+解码+提交的实际耗时（毫秒）。
    func storeAudioAsync(
        id: UInt32,
        data: Data,
        sliceMarks: Set<UInt32>,
        processNow: Bool = true,
        expectedDuration: TimeInterval? = nil
    ) async -> (ok: Bool, decodeMillis: Double) {
        var marks = sliceMarks.map { Double($0) * 0.02 }
        if let k = pendingMarks.firstIndex(where: { m in
            m.file == id || (recordings.first(where: { $0.id == id })?.date.map { abs($0.timeIntervalSince(m.start)) < 15 } ?? false)
        }) { marks += pendingMarks.remove(at: k).marks }
        let ogg = oggURL(id), wav = wavURL(id)
        let clock = ContinuousClock()
        let started = clock.now
        let result = await Task.detached(priority: .userInitiated) { () -> Result<Double, NSError> in
            do {
                return .success(try Self.prepareAndCommitAudio(id: id, data: data, ogg: ogg, wav: wav,
                                                               expectedDuration: expectedDuration))
            } catch {
                return .failure(error as NSError)
            }
        }.value
        let decodeMillis = Self.millis(since: started, to: clock.now)
        switch result {
        case .success(let seconds):
            if let i = recordings.firstIndex(where: { $0.id == id }) {
                recordings[i].downloaded = true
                recordings[i].duration = seconds
                recordings[i].marks = Self.mergeMarks(marks.filter { $0 <= seconds + 1 })
                if !recordings[i].marks.isEmpty { addLog("这条录音有 \(recordings[i].marks.count) 个重点标记") }
            }
            saveLibrary()
            if !Self.demo {
                // 成功提交后只清理这个任务的片段和队列记录（Wi‑Fi 路径也复用这里）。
                transferStore.discard(deviceID: deviceIdentity, fileID: id)
                removeRecord(id)
                savePersistedTasks()
            }
            if processNow, settings.autoProcess { process(id) }
            return (true, decodeMillis)
        case .failure(let error):
            addLog("保存失败，保留原有录音 \(id)：\(error.localizedDescription)")
            problem = Problem(title: String(localized: "录音没能存到这台 Mac"), detail: String(localized: "\(error.localizedDescription)\n原有的录音没有被删掉。录音还在录音豆里，腾出空间后可以重新下载。"), action: .download(id))
            return (false, decodeMillis)
        }
    }

    /// 把收齐的音频存成文件、记进录音库（同步版，Wi‑Fi 快传收尾用）。
    /// `processNow` 为 false 时先不转写整理（快传期间电脑不在原来的网络上，云端模型连不到）。
    @discardableResult
    func storeAudio(id: UInt32, data: Data, sliceMarks: Set<UInt32>, processNow: Bool = true) -> Bool {
        do {
            let seconds = try Self.prepareAndCommitAudio(id: id, data: data, ogg: oggURL(id), wav: wavURL(id),
                                                         expectedDuration: nil)
            if let i = recordings.firstIndex(where: { $0.id == id }) {
                recordings[i].downloaded = true
                recordings[i].duration = seconds
                // 重点标记：设备上按的（切片里带着）加上在豆仓里点的
                var marks = sliceMarks.map { Double($0) * 0.02 }
                if let k = pendingMarks.firstIndex(where: { m in
                    m.file == id || recordings[i].date.map { abs($0.timeIntervalSince(m.start)) < 15 } ?? false
                }) {
                    marks += pendingMarks.remove(at: k).marks
                }
                recordings[i].marks = Self.mergeMarks(marks.filter { $0 <= seconds + 1 })
                if !recordings[i].marks.isEmpty { addLog("这条录音有 \(recordings[i].marks.count) 个重点标记") }
            }
            saveLibrary()
            if processNow, settings.autoProcess { process(id) }
            return true
        } catch {
            addLog("保存失败，保留原有录音 \(id)：\(error.localizedDescription)")
            problem = Problem(title: String(localized: "录音没能存到这台 Mac"), detail: String(localized: "\(error.localizedDescription)\n原有的录音没有被删掉。录音还在录音豆里，腾出空间后可以重新下载。"), action: .download(id))
            return false
        }
    }

    /// 封装 → 完整解码 → 核对时长 → 写候选文件 → 全部成功后原子替换。
    /// 任何一步失败都只清候选文件，不删除已有的有效录音。
    nonisolated static func prepareAndCommitAudio(
        id: UInt32,
        data: Data,
        ogg: URL,
        wav: URL,
        expectedDuration: TimeInterval?
    ) throws -> TimeInterval {
        let usable = data.count / OggOpus.frameSize * OggOpus.frameSize
        guard usable > 0 else { throw AudioCommitError("没有可用的音频数据") }
        let packets = OggOpus.frames(fromRaw: data.prefix(usable))
        let token = UUID().uuidString
        let folder = ogg.deletingLastPathComponent()
        let candidateOgg = folder.appendingPathComponent(".\(id).\(token).candidate.ogg")
        let candidateWav = folder.appendingPathComponent(".\(id).\(token).candidate.wav")
        defer {
            try? FileManager.default.removeItem(at: candidateOgg)
            try? FileManager.default.removeItem(at: candidateWav)
        }
        try OggOpus.mux(packets: packets).write(to: candidateOgg)
        let seconds = try OpusDecoder.writeWAV(packets: packets, to: candidateWav)
        guard seconds > 0 else { throw AudioCommitError("解码后时长是 0") }
        if let expectedDuration, expectedDuration > 0 {
            let tolerance = max(2, expectedDuration * 0.02)
            guard abs(seconds - expectedDuration) <= tolerance else {
                throw AudioCommitError("解码时长 \(String(format: "%.2f", seconds)) 秒，和设备报的 \(String(format: "%.2f", expectedDuration)) 秒对不上")
            }
        }
        try AudioFileCommit.replace([
            .init(candidate: candidateWav, destination: wav),
            .init(candidate: candidateOgg, destination: ogg),
        ])
        return seconds
    }

    nonisolated struct AudioCommitError: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private func failPull(
        _ id: UInt32,
        _ message: String?,
        failure: TransferFailure? = nil,
        snapshot: TransferProgress? = nil,
        metrics: TransferReceiveMetrics? = nil
    ) {
        guard let j = job, j.id == id else { return }
        let value = failure ?? .other(message ?? "")
        var budget = j.retryBudget
        // 只有重新握手/补片可能好转的原因才自动重排；解码、保存、内容不一致停下等用户。
        let retry = TransferRetryPolicy.afterFailure(value, budget: &budget)
        var requeue = false
        if case .requeue = retry { requeue = true }
        let progress = snapshot ?? TransferProgress(fileID: id, receivedBytes: j.lastReceivedBytes,
                                                   expectedBytes: nil, contiguousSlices: 0,
                                                   packetCount: 0, duplicateSlices: 0,
                                                   conflictSlices: 0, rejectedSlices: 0)
        let pipeline = j.pipeline
        job = nil; pull = nil; savingTransferID = nil
        stopBeforeNextPull = true
        receiveSlot.deactivate(pipeline)
        lastPipeline = pipeline
        transferActivity.end()
        ble.send(Command.stopTransfer())
        prepareTransferSessionReset("failed/\(String(describing: retry))")
        pipeline.stop(flush: true) { [weak self] in
            MainActor.assumeIsolated { self?.beginTransferSessionReconnect() }
        }

        let state: TransferTaskState
        let reasonCode: String
        switch retry {
        case .requeue(let s, let r):
            state = s; reasonCode = r
        case .pause(let s, let r):
            state = s; reasonCode = r
        }
        upsertRecord(id, state: state, reason: reasonCode, noProgress: budget.consecutiveNoProgress)
        savePersistedTasks()
        addLog(makeDiagnostics(id: id, metrics: metrics ?? TransferReceiveMetrics(),
                               decodeMillis: 0, totalMillis: Date.now.timeIntervalSince(j.started) * 1000,
                               outcome: "failed/\(reasonCode)").logLine())
        addLog("下载失败：连续 \(progress.contiguousSlices) 片，已保留断点")

        if let message, !requeue {
            let rec = recordings.first { $0.id == id }
            recordTaskFailure(TaskFailure(kind: .download,
                                          title: rec?.displayTitle ?? String(localized: "录音 \(id)"),
                                          message: message, recordingID: id,
                                          isMaterial: rec?.isMaterial ?? false))
            problem = Problem(title: String(localized: "这条录音没下载下来"), detail: message, action: .device)
        }
        if requeue {
            addLog("按重试预算重排 \(id)（连续无进展 \(budget.consecutiveNoProgress) 次）")
            requeueForRetry(id)
        }
        pumpProcessingIfIdle()
        advanceQueueAfterStartAttempt()
    }

    /// 设备是否在录音或还有未结束的录音（快传入口检查用）。
    var deviceAppearsRecording: Bool {
        info?.recording == true || recState != .idle || sessionOpen || activeFileID != 0
    }

    /// 正在接收/保存的这条 BLE 任务；快传入口要把它也算进待传列表。
    var activeTransferID: UInt32? { job?.id }
    var isSavingTransfer: Bool { savingTransferID != nil }

    /// 主动问一次设备信息；结果通过 info/deviceInfoAt 回填。
    func queryDeviceInfo() { ble.send(Command.deviceInfo()) }

    /// 下载/保存是否占着传输通道。转写排队等它结束，避免和接收抢 CPU/磁盘。
    var hasActiveTransfer: Bool { job != nil || wifi != nil || (link == .ready && !queue.isEmpty) }

    nonisolated static func millis(since start: ContinuousClock.Instant, to end: ContinuousClock.Instant) -> Double {
        let duration = start.duration(to: end)
        return Double(duration.components.seconds) * 1000
            + Double(duration.components.attoseconds) / 1_000_000_000_000_000
    }

    private func makeDiagnostics(
        id: UInt32,
        metrics: TransferReceiveMetrics,
        decodeMillis: Double,
        totalMillis: Double,
        outcome: String
    ) -> TransferDiagnostics {
        let uniqueRate = metrics.receiveMillis > 0
            ? Double(metrics.uniqueAudioBytes) / (metrics.receiveMillis / 1000)
            : 0
        return TransferDiagnostics(
            build: Self.buildLabel,
            sessionID: Self.sessionID,
            deviceIDHash: deviceIdentity,
            fileID: id,
            expectedBytes: metrics.expectedBytes,
            uniqueAudioBytes: metrics.uniqueAudioBytes,
            duplicateSlices: metrics.duplicateSlices,
            missingSlices: metrics.missingSlices,
            conflictSlices: metrics.conflictSlices,
            rejectedSlices: metrics.rejectedSlices,
            firstPacketWaitMillis: metrics.firstPacketWaitMillis,
            notificationBytesPerSecondPeak: blePeakBytesPerSecond,
            notificationBytesPerSecondAverage: bleRateSeconds > 0 ? bleRateWeightedSum / bleRateSeconds : 0,
            uniqueAudioBytesPerSecond: uniqueRate,
            queueLatencyAverageMillis: bleRateSeconds > 0 ? bleLatencyWeightedSum / bleRateSeconds : 0,
            queueLatencyMaximumMillis: bleLatencyMaximum,
            decryptMillis: metrics.decryptMillis,
            checkpointWriteMillis: metrics.checkpointWriteMillis,
            containerDecodeMillis: decodeMillis,
            totalDownloadMillis: totalMillis,
            disconnectErrorDomain: lastDisconnectError?.domain,
            disconnectErrorCode: lastDisconnectError?.code,
            recoveryReason: recoveryReason,
            outcome: outcome
        )
    }

    // MARK: 本地库

    func oggURL(_ id: UInt32) -> URL { folder.appendingPathComponent("\(id).ogg") }
    func wavURL(_ id: UInt32) -> URL { folder.appendingPathComponent("\(id).wav") }
    private var libraryURL: URL { folder.appendingPathComponent("library.json") }
    var usageLedgerURL: URL { folder.appendingPathComponent("llm_usage.json") }

    var usageSummary: LLMUsageSummary { LLMUsageLedger.summarize(usageEntries) }

    private func loadUsageLedger() {
        usageEntries = LLMUsageLedger.load(from: usageLedgerURL)
    }

    func clearUsageLedger() {
        usageEntries = []
        try? FileManager.default.removeItem(at: usageLedgerURL)
    }

    func recordLLMUsage(
        task: LLMTaskKind,
        tier: LLMTier,
        config: LLMConfig,
        recordingID: UInt32? = nil,
        usage: LLMTokenUsage
    ) {
        let entry = LLMUsageEntry(
            task: task,
            tier: tier,
            model: config.model,
            providerHost: config.providerHost,
            builtInLocal: config.builtIn,
            recordingID: recordingID,
            usage: usage
        )
        usageEntries = LLMUsageLedger.append(entry, to: usageEntries)
        let entries = usageEntries, ledgerURL = usageLedgerURL
        Self.writeUsageLedgerAsync(entries, to: ledgerURL, on: saveQueue)
        if let recordingID, usage.totalTokens > 0,
           let i = recordings.firstIndex(where: { $0.id == recordingID }) {
            recordings[i].llmTokens += usage.totalTokens
            saveLibrary()   // 和库文件合并防抖写盘，不再每次分块/润色都同步重编码 4.5 MB JSON
        }
    }

    private func loadLibrary() {
        guard let data = try? Data(contentsOf: libraryURL),
              var list = try? JSONDecoder().decode([Recording].self, from: data) else { return }
        let missing = list.filter { !$0.textOnly && !FileManager.default.fileExists(atPath: wavURL($0.id).path) }
        if !missing.isEmpty { addLog("记录里有 \(missing.count) 条录音的音频文件不在了：\(missing.map(\.id))") }
        list.removeAll { !$0.textOnly && !FileManager.default.fileExists(atPath: wavURL($0.id).path) }
        for i in list.indices { list[i].onDevice = false; list[i].downloaded = true; list[i].inProgress = false }
        recordings = list.sorted { ($0.date ?? .distantPast, $0.id) > ($1.date ?? .distantPast, $1.id) }
    }

    /// 交给后台队列的值快照。Recording 是纯值类型、这里只读取，不跨线程共享可变状态。
    private struct LibraryWriteSpec: @unchecked Sendable {
        let recordings: [Recording]
        let url: URL
        let generation: Int
        let failFlag: URL?
    }

    nonisolated private static var qaSaveFailureFlag: URL? {
        guard BeanPodPaths.isQA else { return nil }
        return dataDir?.appendingPathComponent("FAIL_SAVE")
    }

    private struct LibraryWriteError: Error, Sendable {
        let message: String
    }

    /// 明确非隔离的写盘代码：DispatchWorkItem 的闭包若继承 MainActor 隔离，会在后台队列上
    /// 触发 swift_task_checkIsolatedSwift 断言并崩溃。编码与原子写全部留在这条函数里。
    nonisolated private static func writeLibrarySnapshot(_ spec: LibraryWriteSpec) -> LibraryWriteError? {
        // QA 故障注入只在带 -data-dir 的测试进程生效：在数据根放 FAIL_SAVE 即拦截写盘。
        if let failFlag = spec.failFlag, FileManager.default.fileExists(atPath: failFlag.path) {
            return LibraryWriteError(message: "测试注入：磁盘写入被拦截")
        }
        let data: Data
        do {
            data = try JSONEncoder().encode(spec.recordings)
        } catch {
            return LibraryWriteError(message: "无法编码录音库（错误代码 \((error as NSError).code)）")
        }
        do {
            try data.write(to: spec.url, options: .atomic)
            return nil
        } catch {
            return LibraryWriteError(message: "无法写入录音库（错误代码 \((error as NSError).code)）")
        }
    }

    /// 关键点：闭包必须在非隔离函数内部创建，才不会被推断成 MainActor 隔离。
    nonisolated private static func makeLibraryWriteWork(
        _ spec: LibraryWriteSpec,
        completion: @escaping @Sendable (Int, String?) -> Void
    ) -> DispatchWorkItem {
        DispatchWorkItem {
            let message = writeLibrarySnapshot(spec)?.message
            DispatchQueue.main.async { completion(spec.generation, message) }
        }
    }

    nonisolated private static func writeLibrarySync(_ spec: LibraryWriteSpec, on queue: DispatchQueue) -> LibraryWriteError? {
        queue.sync { writeLibrarySnapshot(spec) }
    }

    nonisolated private static func writeUsageLedgerAsync(_ entries: [LLMUsageEntry], to url: URL, on queue: DispatchQueue) {
        queue.async { try? LLMUsageLedger.save(entries, to: url) }
    }

    /// 300 ms 防抖、后台编码写盘。过渡上限：library.json 超过 20 MB 或单条字幕突破百条时，
    /// 把 `Recording.segments` 拆到 `<dataRoot>/Transcripts/<id>.json` 按需加载；本次配合字幕句级合并
    /// 已先把单条体量压缩 80%+，保持单文件零风险。
    func saveLibrary() {
        guard startupUpgradeError == nil else { return }
        scheduleLibraryWrite(after: 0.3)
    }

    private func scheduleLibraryWrite(after delay: TimeInterval) {
        let generation = librarySave.schedule()
        let spec = LibraryWriteSpec(
            recordings: recordings.filter(\.downloaded),
            url: libraryURL,
            generation: generation,
            failFlag: Self.qaSaveFailureFlag
        )
        saveWork?.cancel()
        let work = Self.makeLibraryWriteWork(spec) { [weak self] generation, message in
            Task { @MainActor in
                self?.finishLibraryWrite(generation: generation, message: message)
            }
        }
        saveWork = work
        saveQueue.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func finishLibraryWrite(generation: Int, message: String?) {
        let wasFailed = saveFailureMessage != nil
        librarySave.record(generation: generation, error: message)
        if let message = saveFailureMessage {
            if !wasFailed { addLog("录音库保存失败：\(message)") }
        } else if wasFailed, saveFailureMessage == nil {
            addLog("录音库保存已恢复")
        }
    }

    /// 顶部横幅的重试入口：不等防抖，立即把当前最新状态写一次。
    func retrySaveLibrary() {
        guard startupUpgradeError == nil else { return }
        scheduleLibraryWrite(after: 0)
    }

    /// App 退出前强制同步落盘，保证最后 300 ms 内的修改不丢。
    @discardableResult
    func flushLibrarySync() -> Bool {
        guard startupUpgradeError == nil, hasUnsavedLibraryChanges else { return true }
        saveWork?.cancel()
        saveWork = nil
        let generation = librarySave.schedule()
        let spec = LibraryWriteSpec(
            recordings: recordings.filter(\.downloaded),
            url: libraryURL,
            generation: generation,
            failFlag: Self.qaSaveFailureFlag
        )
        let failure = Self.writeLibrarySync(spec, on: saveQueue)
        librarySave.record(generation: generation, error: failure?.message)
        if let failure { addLog("退出前保存失败：\(failure.message)") }
        return failure == nil
    }

    func rename(_ id: UInt32, to title: String) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].title = title.trimmingCharacters(in: .whitespaces)
        recordings[i].titleEdited = !(recordings[i].title ?? "").isEmpty
        saveLibrary()
    }

    /// 从这台设备删除：先移到「最近删除」，7 天内能恢复（Trash.swift）。
    func removeLocal(_ id: UInt32) {
        addLog("用户从本机删除录音 \(id)")
        moveToTrash(id)
    }

    func audioFileURL(for id: UInt32) -> URL? {
        AudioStream.preferredAudioURL(ogg: oggURL(id), wav: wavURL(id))
    }

    #if os(macOS)
    func reveal(_ id: UInt32) {
        if let url = audioFileURL(for: id) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            toast("exclamationmark.triangle", String(localized: "找不到这条录音的音频文件"))
        }
    }
    #endif

    /// 连上录音豆时「叮」一声。手机上用一下轻震代替。
    static func chime() {
        #if os(macOS)
        NSSound(named: "Glass")?.play()
        #else
        UINotificationFeedbackGenerator().notificationOccurred(.success)
        #endif
    }

    // MARK: 播放

    func togglePlay(_ id: UInt32) {
        if playingID == id, let player {
            if player.isPlaying {
                player.pause(); isPlaying = false; spanPlayback.clear()   // 暂停后界面别再显示「停」
            } else { player.play(); isPlaying = true; tick() }
            return
        }
        stop()
        guard let p = try? AVAudioPlayer(contentsOf: wavURL(id)) else { problem = Problem(title: String(localized: "这条录音打不开"), detail: String(localized: "这台 Mac 上的音频文件可能坏了。如果录音豆里还有这一条，删掉本地副本再重新下载就好。")); return }
        p.enableRate = true; p.rate = playRate
        player = p; playingID = id; playhead = 0
        p.play(); isPlaying = true
        tick()
    }

    func seek(_ time: TimeInterval) { player?.currentTime = time; playhead = time }

    // MARK: 逐句回听（文字稿里点句子、单句循环、这句再听）

    /// 单句循环的那一句：播到句尾跳回句首。loopCount 是第几遍（从 1 起）。
    var loopSpan: ClosedRange<TimeInterval>?
    var loopCount = 0
    /// 就地听一段的记账：正在听哪一段（`activeSpan`，人物页据此切换「听 / 停」）、听到哪里停。
    var spanPlayback = SpanPlayback()
    var activeSpan: ClosedRange<TimeInterval>? { spanPlayback.activeSpan }

    /// 播一句：loop 为真就一直循环这句，否则播完这句自己停（「这句再听」）。两种都记进 `activeSpan`。
    func playSpan(_ id: UInt32, _ span: ClosedRange<TimeInterval>, loop: Bool) {
        // 先切到这条、跳到句首（切换录音会 stop()，把循环和停点清掉），再设循环 / 停点
        play(id, at: span.lowerBound)
        let duration = recordings.first { $0.id == id }?.duration ?? span.upperBound
        spanPlayback.begin(span, loop: loop, duration: duration)
        let end = spanPlayback.activeSpan?.upperBound ?? span.lowerBound
        loopSpan = loop ? span.lowerBound...end : nil
        loopCount = loop ? 1 : 0
    }

    func endLoop() { loopSpan = nil; loopCount = 0 }

    /// 往前或往后跳几秒。
    func skip(_ id: UInt32, by delta: TimeInterval) {
        guard let r = recordings.first(where: { $0.id == id }) else { return }
        let from = playingID == id ? playhead : 0
        play(id, at: max(0, min(r.duration - 0.2, from + delta)))
    }

    /// 0.5、0.75 给听外语跟读用
    static let rates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    func setRate(_ rate: Float) {
        playRate = rate
        player?.rate = rate
        UserDefaults.standard.set(rate, forKey: "playRate")
    }

    /// 跳到上一个或下一个重点标记。
    func jumpToMark(_ id: UInt32, forward: Bool) {
        guard let r = recordings.first(where: { $0.id == id }), !r.marks.isEmpty else { return }
        let now = playingID == id ? playhead : 0
        // 往回跳时留三秒余量：刚跳到一个标记，再按一次应该去更前面那个
        let target = forward ? r.marks.first { $0 - 2 > now + 0.5 } : r.marks.last { $0 - 2 < now - 3 }
        if let target { play(id, at: max(0, target - 2)) }
    }

    /// 回听时补一个重点标记，或者把已有的去掉。
    func addMark(_ id: UInt32, at time: TimeInterval) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].marks = Self.mergeMarks(recordings[i].marks + [time])
        saveLibrary()
    }

    func removeMark(_ id: UInt32, _ time: TimeInterval) {
        guard let i = recordings.firstIndex(where: { $0.id == id }) else { return }
        recordings[i].marks.removeAll { $0 == time }
        saveLibrary()
    }

    #if os(macOS)
    /// 把录音另存成别的软件能打开的音频文件。
    func exportAudio(_ id: UInt32, m4a: Bool) {
        guard let r = recordings.first(where: { $0.id == id }) else { return }
        let panel = NSSavePanel()
        let day = r.date.map { $0.formatted(.iso8601.year().month().day()) + " " } ?? ""
        let safe = String((day + r.displayTitle).map { "/:\\?%*|\"<>".contains($0) ? "-" : $0 })
        panel.nameFieldStringValue = safe + (m4a ? ".m4a" : ".wav")
        panel.allowedContentTypes = [m4a ? .mpeg4Audio : .wav]
        guard panel.runModal() == .OK, let target = panel.url else { return }
        let source = wavURL(id)
        Task {
            do {
                try? FileManager.default.removeItem(at: target)
                if m4a {
                    guard let session = AVAssetExportSession(asset: AVURLAsset(url: source), presetName: AVAssetExportPresetAppleM4A) else {
                        throw CocoaError(.fileWriteUnknown)
                    }
                    try await session.export(to: target, as: .m4a)
                } else {
                    try FileManager.default.copyItem(at: source, to: target)
                }
                toast("checkmark.circle.fill", String(localized: "已导出到「\(target.lastPathComponent)」"))
                addLog("导出音频：\(target.path)")
            } catch {
                problem = Problem(title: String(localized: "音频没导出成功"), detail: error.localizedDescription + String(localized: "\n换一个文件夹再试试。"))
            }
        }
    }
    #endif

    /// 从文字稿的某一句开始播。
    func play(_ id: UInt32, at time: TimeInterval) {
        // 跳到循环那句外面去了：不再循环 / 不再到句尾停
        if let s = loopSpan, !s.contains(time) { endLoop() }
        // 跳出了正在听的那一段：这段算听完，停点作废；还在这段里面就照旧到句尾停
        spanPlayback.leaveIfOutside(at: time)
        if playingID != id { togglePlay(id) }
        seek(time)
        if !isPlaying { player?.play(); isPlaying = true; tick() }
    }

    func stop() {
        loopSpan = nil; loopCount = 0; spanPlayback.clear()
        ticker?.cancel(); player?.stop(); player = nil
        playingID = nil; playingSampleFile = nil; isPlaying = false; playhead = 0
    }

    #if os(macOS)
    /// 播放受管声音样本（与主录音播放器互斥）。样本是 `People/Samples/` 下独立的 wav 文件。
    func playSampleFile(_ name: String) {
        // 同一段再点一次：暂停 / 接着放
        if playingSampleFile == name, let player {
            if player.isPlaying { player.pause(); isPlaying = false } else { player.play(); isPlaying = true; tick() }
            return
        }
        let url = dataRoot.appendingPathComponent("People/Samples").appendingPathComponent(name)
        stop()
        guard let p = try? AVAudioPlayer(contentsOf: url) else { return }
        p.enableRate = true; p.rate = playRate
        player = p; playingID = nil; playingSampleFile = name; playhead = 0
        p.play(); isPlaying = true
        tick()
    }
    #endif

    private func tick() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            while !Task.isCancelled, let self, let player = self.player {
                self.playhead = player.currentTime
                // 单句循环：到句尾回句首，记一遍
                if let span = self.loopSpan, self.playhead >= span.upperBound - 0.05 {
                    player.currentTime = span.lowerBound; self.playhead = span.lowerBound; self.loopCount += 1
                }
                // 这句再听 / 听一段：播到这段句尾自己停，「听 / 停」按钮切回「听」
                if let end = self.spanPlayback.stopAt, self.playhead >= end {
                    player.pause(); self.isPlaying = false; self.spanPlayback.clear()
                    return
                }
                // 拖进度条拖出了正在听的那一段
                self.spanPlayback.leaveIfOutside(at: self.playhead)
                if !player.isPlaying {
                    // 循环的是最后一句、播放器已经播到结尾自己停了：回句首接着循环
                    if self.isPlaying, let span = self.loopSpan {
                        player.currentTime = span.lowerBound; self.playhead = span.lowerBound; self.loopCount += 1
                        player.play()
                        try? await Task.sleep(for: .milliseconds(100))
                        continue
                    }
                    if self.isPlaying { self.isPlaying = false; self.playhead = 0; self.spanPlayback.clear() }  // 自然播完
                    return
                }
                try? await Task.sleep(for: .milliseconds(100))
            }
        }
    }

    private static let logByteLimit = 5 * 1024 * 1024
    @ObservationIgnored private let logFile: FileHandle? = {
        let fm = FileManager.default
        let directory = BeanPodPaths.logRoot
        let url = directory.appendingPathComponent(BeanStore.demo ? "BeanPod-Demo.log" : "BeanPod.log")
        do {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            if !fm.fileExists(atPath: url.path) { try Data().write(to: url, options: .withoutOverwriting) }
            return try FileHandle(forWritingTo: url)
        } catch {
            NSLog("豆仓无法打开日志文件：%@", error.localizedDescription)
            return nil
        }
    }()

    func addLog(_ line: String) {
        let stamped = "\(Date.now.formatted(date: .numeric, time: .standard))  \(line)"
        if let logFile {
            var entry = Data((stamped + "\n").utf8)
            if entry.count > Self.logByteLimit { entry = Data("豆仓日志单行超过大小上限\n".utf8) }
            do {
                let size = try logFile.seekToEnd()
                if size > UInt64(Self.logByteLimit - entry.count) {
                    try logFile.truncate(atOffset: 0)
                    try logFile.seek(toOffset: 0)
                }
                try logFile.write(contentsOf: entry)
            } catch {
                NSLog("豆仓无法写入日志文件：%@", error.localizedDescription)
            }
        }
        log.append(stamped)
        if log.count > 400 { log.removeFirst(log.count - 400) }
    }
}
