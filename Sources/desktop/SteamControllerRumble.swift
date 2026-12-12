// SPDX-License-Identifier: GPL-3.0-or-later
// Valve 0x80 report and refresh timing follow Nonary/moonlight-qt's SteamControllerLink.
#if os(macOS)
import Foundation
import OSLog

/// One connected HID link owns one instance. Its HID queue serializes all methods and timer callbacks.
final class SteamControllerRumble {
    private static let log = Logger(subsystem: "net.edrisil.swiftlight", category: "SteamController")
    private static let silence: [UInt8] = [0x80, 0, 0, 0, 0, 0, 0, 0, 0, 0]
    private let queue: DispatchQueue
    private let now: () -> DispatchTime
    private let write: ([UInt8]) -> Bool
    private var timer: DispatchSourceTimer?
    private var report = silence
    private var deadline = DispatchTime.now()
    private var reportedWriteFailure = false

    init(queue: DispatchQueue, now: @escaping () -> DispatchTime = { .now() }, write: @escaping ([UInt8]) -> Bool) {
        self.queue = queue
        self.now = now
        self.write = write
    }

    func set(low: UInt16, high: UInt16) {
        guard low != 0 || high != 0 else { stop(); return }
        report = [0x80, 0, 0, 0, UInt8(truncatingIfNeeded: low), UInt8(low >> 8),
                  0, UInt8(truncatingIfNeeded: high), UInt8(high >> 8), 0]
        deadline = now() + .milliseconds(500)
        send(report)
        if timer == nil {
            let refreshTimer = DispatchSource.makeTimerSource(queue: queue)
            refreshTimer.schedule(deadline: .now() + .milliseconds(40), repeating: .milliseconds(40))
            refreshTimer.setEventHandler { [weak self] in self?.refresh() }
            timer = refreshTimer
            refreshTimer.resume()
        }
    }

    // The motors need refreshes for sustained effects. Stop on the first tick after
    // the hold expires if a host sends a start and never sends its matching stop.
    func refresh() {
        guard timer != nil else { return }
        if now() < deadline { send(report) }
        else { stop() }
    }

    func stop() {
        guard let timer else { return }
        timer.cancel()
        self.timer = nil
        send(Self.silence)
    }

    private func send(_ bytes: [UInt8]) {
        let success = write(bytes)
        if !success && !reportedWriteFailure {
            Self.log.error("Could not write a Steam Controller rumble report.")
        }
        reportedWriteFailure = !success
    }
}
#endif
