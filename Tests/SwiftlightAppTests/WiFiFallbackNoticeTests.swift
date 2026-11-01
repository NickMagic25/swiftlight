import Testing
@testable import SwiftlightApp

@Suite(.serialized) @MainActor struct WiFiFallbackNoticeTests {
    @Test func continueResumesOnlyTheCurrentPromptOnce() async throws {
        let notice = WiFiFallbackNotice()
        let waiting = Task { try await notice.present() }
        let prompt = try await waitForPrompt(notice)
        #expect(prompt.message.contains("couldn’t reach"))
        notice.continueOnWiFi(id: prompt.id)
        notice.continueOnWiFi(id: prompt.id)
        notice.cancel(id: prompt.id)
        try await waiting.value
        #expect(notice.pending == nil)
    }

    @Test func cancelAndTaskCancellationBothRetireThePrompt() async throws {
        let notice = WiFiFallbackNotice()
        let canceledByUser = Task { try await notice.present() }
        let prompt = try await waitForPrompt(notice)
        #expect(prompt.message.contains("couldn’t reach"))
        notice.cancel(id: prompt.id)
        notice.cancel()
        await #expect(throws: CancellationError.self) { try await canceledByUser.value }
        #expect(notice.pending == nil)

        let canceledByTask = Task { try await notice.present() }
        _ = try await waitForPrompt(notice)
        canceledByTask.cancel()
        await #expect(throws: CancellationError.self) { try await canceledByTask.value }
        #expect(notice.pending == nil)
    }

    @Test func canceledAttemptDoesNotCreateOrReplaceAPrompt() async throws {
        let notice = WiFiFallbackNotice()
        let current = Task { try await notice.present() }
        let prompt = try await waitForPrompt(notice)
        let alreadyCanceled = Task { try await notice.present() }
        alreadyCanceled.cancel()
        await #expect(throws: CancellationError.self) { try await alreadyCanceled.value }
        #expect(notice.pending == prompt)
        notice.continueOnWiFi(id: prompt.id)
        try await current.value
    }

    @Test func replacementCancelsOldWaitAndIgnoresStaleActions() async throws {
        let notice = WiFiFallbackNotice()
        let first = Task { try await notice.present() }
        let old = try await waitForPrompt(notice)
        let second = Task { try await notice.present() }
        let replacement = try await waitForPrompt(notice, excluding: old.id)
        await #expect(throws: CancellationError.self) { try await first.value }
        notice.continueOnWiFi(id: old.id)
        notice.cancel(id: old.id)
        #expect(notice.pending == replacement)
        notice.continueOnWiFi(id: replacement.id)
        try await second.value
        #expect(notice.pending == nil)
    }

    private func waitForPrompt(_ notice: WiFiFallbackNotice, excluding id: UInt64? = nil) async throws -> WiFiFallbackNotice.Prompt {
        for _ in 0..<100 {
            if let pending = notice.pending, pending.id != id { return pending }
            await Task.yield()
        }
        return try #require(notice.pending.flatMap { $0.id != id ? $0 : nil })
    }
}
