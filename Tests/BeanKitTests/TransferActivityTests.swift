import Foundation
import Testing
@testable import BeanKit

private final class ActivityCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var begins = 0
    private var ends = 0

    func begin() -> Int {
        lock.lock(); defer { lock.unlock() }
        begins += 1
        return begins
    }

    func end(_: Int) {
        lock.lock(); defer { lock.unlock() }
        ends += 1
    }

    var values: (begins: Int, ends: Int) {
        lock.lock(); defer { lock.unlock() }
        return (begins, ends)
    }
}

@Suite("活动断言")
struct TransferActivityTests {
    @Test("begin 幂等，end 立即释放")
    @MainActor
    func beginIsIdempotentAndEndReleases() {
        let counter = ActivityCounter()
        let keeper = TransferActivityKeeper(hooks: .init(begin: { counter.begin() }, end: { counter.end($0) }))
        keeper.begin()
        keeper.begin()
        #expect(keeper.isActive)
        #expect(counter.values.begins == 1)
        keeper.end()
        keeper.end()
        #expect(!keeper.isActive)
        #expect(counter.values.ends == 1)
    }

    @Test("完成/暂停/失败/取消/等待设备都释放断言")
    func terminalPhasesRelease() {
        #expect(TransferActivityPolicy.shouldHold(.receiving))
        #expect(TransferActivityPolicy.shouldHold(.saving))
        for phase in [TransferActivityPhase.paused, .failed, .cancelled, .waitingForDevice, .idle] {
            #expect(!TransferActivityPolicy.shouldHold(phase))
        }
    }
}
