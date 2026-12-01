import AppKit

@MainActor
final class AppQuitGuard: NSObject, NSApplicationDelegate {
    weak var store: BeanStore?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let store, !store.flushLibrarySync() else { return .terminateNow }

        let alert = NSAlert()
        alert.messageText = "录音库没有保存成功"
        alert.informativeText = store.saveFailureMessage ?? ""
        alert.addButton(withTitle: "重试保存")
        alert.addButton(withTitle: "留在豆仓")
        alert.alertStyle = .warning

        if alert.runModal() == .alertFirstButtonReturn, store.flushLibrarySync() {
            return .terminateNow
        }
        return .terminateCancel
    }
}
