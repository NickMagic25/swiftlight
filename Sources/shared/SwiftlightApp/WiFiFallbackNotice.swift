import Combine
import SwiftUI

/// One connection-stage decision. No route addresses or media owners are kept here.
@MainActor final class WiFiFallbackNotice: ObservableObject {
    struct Prompt: Identifiable, Equatable, Sendable {
        let id: UInt64
        let title = "Use Wi-Fi Instead?"
        let message = "Ethernet couldn’t reach this computer. Continue over Wi-Fi, or cancel to check the wired connection."
    }

    @Published private(set) var pending: Prompt?
    private var nextID: UInt64 = 0
    private var continuation: CheckedContinuation<Void, Error>?

    func present() async throws {
        try Task.checkCancellation()
        cancel()
        nextID &+= 1
        let id = nextID
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                pending = Prompt(id: id)
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.cancel(id: id) }
        }
        try Task.checkCancellation()
    }

    func continueOnWiFi(id: UInt64) { resolve(id: id, result: .success(())) }
    func cancel(id: UInt64) { resolve(id: id, result: .failure(CancellationError())) }
    func cancel() { if let pending { cancel(id: pending.id) } }

    private func resolve(id: UInt64, result: Result<Void, Error>) {
        guard pending?.id == id else { return }
        let waiting = continuation
        continuation = nil; pending = nil
        waiting?.resume(with: result)
    }
}

@MainActor private struct WiFiFallbackNoticeModifier: ViewModifier {
    @ObservedObject var notice: WiFiFallbackNotice

    func body(content: Content) -> some View {
        // Capture this presentation's ID so a delayed dismissal cannot cancel
        // a replacement connection's prompt.
        let prompt = notice.pending
        content.alert(prompt?.title ?? "Use Wi-Fi Instead?", isPresented: Binding(
            get: { prompt != nil },
            set: { if !$0, let prompt { notice.cancel(id: prompt.id) } }
        ), presenting: prompt) { prompt in
            Button("Continue on Wi-Fi") { notice.continueOnWiFi(id: prompt.id) }
                .keyboardShortcut(.defaultAction)
                .accessibilityIdentifier("continueOnWiFi")
            Button("Cancel", role: .cancel) { notice.cancel(id: prompt.id) }
                .accessibilityIdentifier("cancelWiFiFallback")
        } message: { prompt in
            Text(prompt.message)
        }
    }
}

extension View {
    @MainActor func wiFiFallbackNotice(_ notice: WiFiFallbackNotice) -> some View {
        modifier(WiFiFallbackNoticeModifier(notice: notice))
    }
}
