import Foundation

/// 统一的落盘位置。正式运行时和现有版本完全一致；带 `-data-dir` 的 QA 启动把
/// 录音、人物、模型、登录状态和日志全部收进独立目录，避免碰到正式库。
nonisolated enum BeanPodPaths {
    static let isQA = Bundle.main.bundleIdentifier == "com.andyhu.beanpod.qa"

    private static var appSupport: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
    }

    /// 录音库、人物库、项目、最近删除等数据的根目录。
    static var dataRoot: URL {
        if let dataDir = BeanStore.dataDir { return dataDir }
        return appSupport.appendingPathComponent("BeanPod", isDirectory: true)
    }

    /// 模型只读/下载目录。QA 数据目录下单独一份，下载不会写进正式模型目录。
    static var modelRoot: URL {
        if let dataDir = BeanStore.dataDir {
            return dataDir.appendingPathComponent("Models", isDirectory: true)
        }
        return appSupport.appendingPathComponent("BeanPod/Models", isDirectory: true)
    }

    /// 平台登录状态（cookies）目录。
    static var loginRoot: URL {
        dataRoot.appendingPathComponent("Logins", isDirectory: true)
    }

    /// 第三方下载器的 Python 环境与脚本目录。
    static var toolRoot: URL {
        dataRoot.appendingPathComponent("social-dl", isDirectory: true)
    }

    /// 诊断日志目录。
    static var logRoot: URL {
        if let dataDir = BeanStore.dataDir {
            return dataDir.appendingPathComponent("Logs", isDirectory: true)
        }
        return FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs", isDirectory: true)
    }

    /// QA 构建可单独指定钥匙串服务名；正式版保持原值。
    static var keychainService: String {
        if isQA { return "com.andyhu.beanpod.qa" }
        let env = ProcessInfo.processInfo.environment["BEANPOD_KEYCHAIN_SERVICE"] ?? ""
        return env.isEmpty ? "com.andyhu.beanpod" : env
    }
}
