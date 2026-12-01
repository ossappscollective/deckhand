import Foundation
import Testing
@testable import DeckhandCore

@Test func deadlineGivesTheResultOfAnOperationThatIsInTime() async throws {
    let value = try await withDeadline(.seconds(5), "quick") { 42 }
    #expect(value == 42)
}

@Test func deadlineGivesUpOnAnOperationThatHangs() async {
    let started = ContinuousClock.now
    await #expect(throws: ShellError.self) {
        try await withDeadline(.milliseconds(100), "adb devices") {
            try await Task.sleep(for: .seconds(60))
        }
    }
    #expect(ContinuousClock.now - started < .seconds(5))
}

@Test func deadlineNamesWhatDidNotAnswer() async {
    do {
        try await withDeadline(.milliseconds(50), "adb devices") { try await Task.sleep(for: .seconds(60)) }
        Issue.record("should have timed out")
    } catch let error as ShellError {
        #expect(error.stderr.contains("adb devices"))
    } catch {
        Issue.record("unexpected \(error)")
    }
}
