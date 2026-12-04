import Foundation
import Testing
@testable import BeanKit

@Suite("传输节流与命令背压")
struct TransferPacingTests {
    @Test("进度节流每秒最多 4 次")
    func progressThrottleLimitsToFourPerSecond() {
        var throttle = ProgressThrottle(maxPerSecond: 4, now: Date(timeIntervalSince1970: 0))
        var timestamps: [TimeInterval] = []
        for i in 0..<200 {
            let now = Date(timeIntervalSince1970: Double(i) * 0.01)
            if throttle.shouldPublish(now: now) { timestamps.append(now.timeIntervalSince1970) }
        }
        // 2 秒跨两个 1 秒窗口，共 8 次，每个窗口各 4 次。
        #expect(timestamps.count == 8)
        let buckets = Dictionary(grouping: timestamps) { Int(floor($0)) }
        #expect(buckets.count == 2)
        for (_, values) in buckets {
            #expect(values.count == 4)
        }
    }

    @Test("无响应写入在缓冲区满时等待 ready，再继续")
    func withoutResponseWaitsForReady() {
        var flow = CommandWriteFlow(total: 100, mtu: 20, mode: .withoutResponse)
        #expect(flow.next(canSend: true) == .write(offset: 0, length: 20))
        var step = flow.didWrite(length: 20)
        #expect(step == .write(offset: 20, length: 20))
        // 系统说现在不能继续发：必须停在 waitForReady，不产生新写入。
        step = flow.next(canSend: false)
        #expect(step == .waitForReady)
        #expect(flow.next(canSend: false) == .waitForReady)
        // ready 回调后从原偏移继续。
        step = flow.ready()
        #expect(step == .write(offset: 20, length: 20))
        _ = flow.didWrite(length: 20)
        while case .write(_, let length) = flow.next(canSend: true) {
            _ = flow.didWrite(length: length)
        }
        #expect(flow.offset == 100)
        #expect(flow.isComplete)
    }

    @Test("有响应写入逐片等确认，不重复下一片")
    func withResponseWaitsForAcknowledgement() {
        var flow = CommandWriteFlow(total: 40, mtu: 20, mode: .withResponse)
        #expect(flow.next(canSend: true) == .write(offset: 0, length: 20))
        #expect(flow.didWrite(length: 20) == .waitForAck)
        // 未确认前不能发下一片。
        #expect(flow.next(canSend: true) == .waitForAck)
        #expect(flow.acknowledge(error: nil) == .write(offset: 20, length: 20))
        #expect(flow.didWrite(length: 20) == .waitForAck)
        #expect(flow.acknowledge(error: nil) == .finished)
        #expect(flow.isComplete)
    }

    @Test("有响应写入的错误会回传")
    func withResponsePropagatesError() {
        var flow = CommandWriteFlow(total: 40, mtu: 20, mode: .withResponse)
        _ = flow.next(canSend: true)
        _ = flow.didWrite(length: 20)
        #expect(flow.acknowledge(error: .peripheral("写入失败")) == .failed(.peripheral("写入失败")))
    }

    @Test("等待 ready/确认超时后报错")
    func timeoutIsReported() {
        let start = Date(timeIntervalSince1970: 0)
        var flow = CommandWriteFlow(total: 100, mtu: 20, mode: .withoutResponse,
                                    timeout: 5, now: start)
        #expect(flow.next(canSend: false, now: start) == .waitForReady)
        #expect(flow.tick(now: start.addingTimeInterval(6)) == .failed(.timedOut))
        #expect(flow.next(canSend: true, now: start.addingTimeInterval(6)) == .failed(.timedOut))
    }

    @Test("遵守 maximumWriteValueLength，不产生超长分片")
    func respectsMTU() {
        var flow = CommandWriteFlow(total: 45, mtu: 16, mode: .withoutResponse)
        var writes: [Int] = []
        while case .write(_, let length) = flow.next(canSend: true) {
            writes.append(length)
            _ = flow.didWrite(length: length)
        }
        #expect(writes == [16, 16, 13])
        #expect(writes.allSatisfy { $0 <= 16 })
    }
}
