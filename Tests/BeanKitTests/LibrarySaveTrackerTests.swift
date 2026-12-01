import Testing
@testable import BeanKit

struct LibrarySaveTrackerTests {
    @Test func completesOnlyAfterLatestGeneration() {
        var tracker = LibrarySaveTracker()
        let first = tracker.schedule()
        let second = tracker.schedule()
        tracker.record(generation: first, error: nil)
        #expect(tracker.state == .pending)
        #expect(tracker.hasUnsavedChanges)
        tracker.record(generation: second, error: nil)
        #expect(tracker.state == .saved)
        #expect(!tracker.hasUnsavedChanges)
    }

    @Test func lateOldSuccessDoesNotClearNewerFailure() {
        var tracker = LibrarySaveTracker()
        let first = tracker.schedule()
        let second = tracker.schedule()
        tracker.record(generation: second, error: "磁盘已满")
        tracker.record(generation: first, error: nil)
        #expect(tracker.state == .failed(message: "磁盘已满"))
        #expect(tracker.hasUnsavedChanges)
    }

    @Test func lateOldFailureDoesNotMakeSavedLibraryDirty() {
        var tracker = LibrarySaveTracker()
        let first = tracker.schedule()
        let second = tracker.schedule()
        tracker.record(generation: second, error: nil)
        tracker.record(generation: first, error: "磁盘已满")
        #expect(tracker.state == .saved)
        #expect(!tracker.hasUnsavedChanges)
    }

    @Test func newerSuccessClearsFailure() {
        var tracker = LibrarySaveTracker()
        let first = tracker.schedule()
        tracker.record(generation: first, error: "磁盘已满")
        let retry = tracker.schedule()
        tracker.record(generation: retry, error: nil)
        #expect(tracker.state == .saved)
        #expect(!tracker.hasUnsavedChanges)
    }

    @Test func newerEditKeepsFailureVisibleUntilItIsWritten() {
        var tracker = LibrarySaveTracker()
        let first = tracker.schedule()
        tracker.record(generation: first, error: "没有权限")
        tracker.schedule()
        #expect(tracker.state == .failed(message: "没有权限"))
        #expect(tracker.hasUnsavedChanges)
    }

    @Test func cancelledGenerationStillLeavesPendingMarker() {
        var tracker = LibrarySaveTracker()
        let first = tracker.schedule()
        let second = tracker.schedule()
        tracker.record(generation: first, error: nil)
        #expect(tracker.state == .pending)
        tracker.record(generation: second, error: nil)
        #expect(tracker.state == .saved)
    }
}
