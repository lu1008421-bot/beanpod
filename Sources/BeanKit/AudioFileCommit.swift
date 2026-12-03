import Foundation

/// 一次提交多个候选文件：先备份已有的正式文件，再换上新文件；
/// 任何一步失败都把备份放回去，已有的有效文件不会被删掉。
public enum AudioFileCommit {
    public struct Replacement: Sendable, Equatable {
        public let candidate: URL
        public let destination: URL

        public init(candidate: URL, destination: URL) {
            self.candidate = candidate
            self.destination = destination
        }
    }

    public static func replace(_ replacements: [Replacement]) throws {
        let fm = FileManager.default
        var backups: [(backup: URL, destination: URL)] = []
        var installed: [URL] = []
        do {
            for item in replacements {
                if fm.fileExists(atPath: item.destination.path) {
                    let backup = item.destination.deletingLastPathComponent()
                        .appendingPathComponent(".\(item.destination.lastPathComponent).\(UUID().uuidString).bak")
                    try fm.moveItem(at: item.destination, to: backup)
                    backups.append((backup, item.destination))
                }
                try fm.moveItem(at: item.candidate, to: item.destination)
                installed.append(item.destination)
            }
        } catch {
            for url in installed { try? fm.removeItem(at: url) }
            for item in backups { try? fm.moveItem(at: item.backup, to: item.destination) }
            throw error
        }
        for item in backups { try? fm.removeItem(at: item.backup) }
    }
}
