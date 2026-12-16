#if canImport(GameController)
import Foundation
import GameController
import CMoonlightControllers
import MoonlightAppleControllers
import MoonlightControllerCore

// Stage C1 entry points. Each checks the physical main thread before touching state, then
// forwards to the one Swift engine. Outputs are written only on MCL_OK.

@c public func mcl_abi_version() -> UInt32 { abiVersion }

@c public func mcl_manager_create(_ options: UnsafePointer<mcl_manager_options>?, _ out: UnsafeMutablePointer<mcl_manager_ref>?) -> mcl_status {
    onMain((options, out)) { args in
        let (options, out) = args
        guard let options, let out else { return MCL_INVALID_ARGUMENT }
        let o = options.pointee
        guard versionOK(o.struct_size, o.version, MemoryLayout<mcl_manager_options>.size) else { return MCL_VERSION_MISMATCH }
        if o.retry_delay_count > 0 && o.retry_delays == nil { return MCL_INVALID_ARGUMENT }
        var delays: [Double]? = nil
        if o.retry_delay_count > 0, let p = o.retry_delays { delays = Array(UnsafeBufferPointer(start: p, count: Int(o.retry_delay_count))) }
        let noGameController = o.flags & UInt32(MCL_MANAGER_NO_GAME_CONTROLLER) != 0
        let provider: @MainActor @Sendable () -> [GCController] = noGameController ? { @MainActor @Sendable in [] } : { @MainActor @Sendable in GCController.controllers() }
        let manager = delays.map { ControllerManager(controllerProvider: provider, neutralizationRetryDelays: $0) }
            ?? ControllerManager(controllerProvider: provider)
        let registry = Registry.shared
        let record = ManagerRecord(id: registry.makeID(), manager: manager, options: o)
        // Retain the copied delays only for the call; the engine copied them.
        if o.on_event != nil {
            manager.onEvent = { [weak record] event in
                guard let record else { return }
                var e = mcl_event()
                switch event {
                case .attached(let slot, let device, let attachment):
                    e.kind = UInt32(MCL_EVENT_ATTACHED); e.slot = slot; e.device = mcl_device(device)
                    e.attachment = mcl_attachment(id: record.attachmentID(attachment))
                case .removed(let slot, let attachment):
                    e.kind = UInt32(MCL_EVENT_REMOVED); e.slot = slot
                    e.attachment = mcl_attachment(id: record.attachmentID(attachment))
                case .nativeAccessDenied(let granted):
                    e.kind = UInt32(MCL_EVENT_NATIVE_ACCESS_DENIED); e.input_monitoring_granted = granted ? 1 : 0
                case .nativeAccessRestored: e.kind = UInt32(MCL_EVENT_NATIVE_ACCESS_RESTORED)
                case .hapticsFailed(let slot, let route, let code):
                    e.kind = UInt32(MCL_EVENT_HAPTICS_FAILED); e.slot = slot; e.haptic_route = Int32(route.rawValue); e.code = Int64(code)
                case .hapticsRoute(let slot, let route):
                    e.kind = UInt32(MCL_EVENT_HAPTICS_ROUTE); e.slot = slot; e.haptic_route = Int32(route.rawValue)
                case .dualSenseNative:
                    // A C manager never opens a DualSense's HID interface (ABI 1 has no
                    // counterpart of `platformDualSenseHID`), so this is never emitted here.
                    return
                }
                record.frame { record.options.on_event?(record.options.context, &e) }
            }
        }
        registry.managers[record.id] = record
        out.pointee = mcl_manager_ref(id: record.id)
        return MCL_OK
    }
}

@c public func mcl_manager_destroy(_ ref: mcl_manager_ref) -> mcl_status {
    onMain {
        let registry = Registry.shared
        guard let record = registry.managers[ref.id] else { return MCL_INVALID_HANDLE }
        // Its own administrative entry is excluded; any client frame of this manager is not.
        guard record.frameDepth == 0 else { return MCL_BUSY }
        let owned = record.sessionIDs.compactMap { registry.sessions[$0] }
        // Conditions 1–5 for every record (an unreleased ended handle is not required to be released).
        guard owned.allSatisfy(registry.eligibleForManagerDestroy) else { return MCL_BUSY }
        // Commit atomically: revoke remaining ended-session tokens, then the manager token.
        for s in owned { s.handleReleased = true; registry.sessions[s.id] = nil }
        registry.managers[ref.id] = nil
        record.manager.onEvent = nil
        record.manager.setLocalInputHandler(nil)
        let options = record.options
        registry.dispose(when: { true }) { _ = record; options.dispose?(options.context) }
        return MCL_OK
    }
}

@c public func mcl_manager_generation(_ ref: mcl_manager_ref, _ out: UnsafeMutablePointer<UInt64>?) -> mcl_status {
    onMain(out) { out in
        guard let record = Registry.shared.managers[ref.id] else { return MCL_INVALID_HANDLE }
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = record.manager.generation
        return MCL_OK
    }
}

@c public func mcl_manager_paused(_ ref: mcl_manager_ref, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        guard let record = Registry.shared.managers[ref.id] else { return MCL_INVALID_HANDLE }
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = record.manager.paused ? 1 : 0
        return MCL_OK
    }
}

@c public func mcl_manager_set_local_input(_ ref: mcl_manager_ref, _ enabled: Int32, _ reset: Int32) -> mcl_status {
    onMain {
        guard let record = Registry.shared.managers[ref.id] else { return MCL_INVALID_HANDLE }
        guard enabled == 0 || record.options.local_input != nil else { return MCL_INVALID_ARGUMENT }
        if enabled == 0 { record.manager.setLocalInputHandler(nil, reset: reset != 0); return MCL_OK }
        record.manager.setLocalInputHandler({ [weak record] slot, input in
            guard let record else { return }
            var state = mcl_input_state(.neutral)
            let kind: Int32
            switch input {
            case .attached(let s): kind = MCL_LOCAL_ATTACHED; state = mcl_input_state(s)
            case .changed(let s): kind = MCL_LOCAL_CHANGED; state = mcl_input_state(s)
            case .removed: kind = MCL_LOCAL_REMOVED
            }
            record.frame { record.options.local_input?(record.options.context, Int32(slot), UInt32(kind), &state) }
        }, reset: reset != 0)
        return MCL_OK
    }
}

@c public func mcl_manager_delivers_local_input(_ ref: mcl_manager_ref, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        guard let record = Registry.shared.managers[ref.id] else { return MCL_INVALID_HANDLE }
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = record.manager.deliversLocalInput ? 1 : 0
        return MCL_OK
    }
}

// MARK: Sessions

@c public func mcl_session_begin(_ ref: mcl_manager_ref, _ sink: UnsafePointer<mcl_sink>?, _ options: UnsafePointer<mcl_session_options>?,
                                 _ out: UnsafeMutablePointer<mcl_session_ref>?) -> mcl_status {
    onMain((sink, options, out)) { args in
        let (sink, options, out) = args
        let registry = Registry.shared
        guard let manager = registry.managers[ref.id] else { return MCL_INVALID_HANDLE }
        guard let sink, let out else { return MCL_INVALID_ARGUMENT }
        guard versionOK(sink.pointee.struct_size, sink.pointee.version, MemoryLayout<mcl_sink>.size) else { return MCL_VERSION_MISMATCH }
        guard sink.pointee.arrival != nil, sink.pointee.state != nil else { return MCL_INVALID_ARGUMENT }
        var opts = mcl_session_options()
        if let options {
            guard versionOK(options.pointee.struct_size, options.pointee.version, MemoryLayout<mcl_session_options>.size) else { return MCL_VERSION_MISMATCH }
            opts = options.pointee
        }
        let factory: ControllerManager.NativeSourceFactory
        switch Int32(opts.native_kind) {
        case MCL_NATIVE_NONE: factory = { _ in nil }
        case MCL_NATIVE_CUSTOM:
            guard opts.native_source != nil else { return MCL_INVALID_ARGUMENT }
            let o = opts
            factory = { [weak manager] publish in
                guard let manager else { return nil }
                var ref = mcl_source_ref(id: 0)
                let supplied = manager.frame(nil) { o.native_source?(o.context, &ref) ?? 0 }
                guard supplied != 0, let endpoint = SourceEndpoint.lookup(ref.id), endpoint.bind(publish) else { return nil }
                return CustomSourceAdapter(endpoint)
            }
        case MCL_NATIVE_MAC_STEAM_HID:
            #if os(macOS)
            factory = { publish in MacSteamControllerReader(publish: publish) }
            #else
            return MCL_UNSUPPORTED_PLATFORM
            #endif
        case MCL_NATIVE_IOS_STEAM_BLE:
            #if os(iOS)
            guard let central = registry.centrals[opts.ble_central.id] as? CentralRecord else { return MCL_INVALID_HANDLE }
            factory = { publish in central.makeSource(publish: publish) }
            #else
            return MCL_UNSUPPORTED_PLATFORM
            #endif
        default: return MCL_INVALID_ARGUMENT
        }
        let o = opts
        let presentation: ControllerManager.PresentationPolicy
        if o.presentation != nil {
            presentation = { device in
                var d = mcl_device(device)
                var p = mcl_presentation(ControllerPresentation.complete(device))
                Registry.shared.presentationDepth += 1
                o.presentation?(o.context, &d, &p)
                Registry.shared.presentationDepth -= 1
                return p.value
            }
        } else {
            presentation = { .complete($0) }
        }
        let adapter = SinkAdapter(vtable: sink.pointee, manager: manager)
        let session = manager.manager.begin(sink: adapter, presentation: presentation, nativeSource: factory)
        let record = SessionRecord(id: registry.makeID(), managerID: manager.id, session: session, sink: adapter, options: o)
        adapter.record = record
        registry.sessions[record.id] = record
        manager.sessionIDs.insert(record.id)
        let id = record.id
        Task { @MainActor in
            await session.waitUntilQuiescent()
            Registry.shared.observedQuiescent(id)
        }
        out.pointee = mcl_session_ref(id: record.id)
        return MCL_OK
    }
}

/// An operational session call: valid handle, then ENDED once the session is no longer active.
@MainActor private func operational(_ ref: mcl_session_ref, _ body: (SessionRecord) -> mcl_status) -> mcl_status {
    guard let record = Registry.shared.session(ref) else { return MCL_INVALID_HANDLE }
    guard record.session.isActive else { return MCL_ENDED }
    record.inFlight += 1
    defer { record.inFlight -= 1; Registry.shared.scheduleSweep() }
    return body(record)
}

@c public func mcl_session_transport_ready(_ ref: mcl_session_ref) -> mcl_status {
    onMain { operational(ref) { $0.session.transportReady(); return MCL_OK } }
}
@c public func mcl_session_pause(_ ref: mcl_session_ref) -> mcl_status {
    onMain { operational(ref) { $0.session.pause(); return MCL_OK } }
}
@c public func mcl_session_resume(_ ref: mcl_session_ref) -> mcl_status {
    onMain { operational(ref) { $0.session.resume(); return MCL_OK } }
}
@c public func mcl_session_end(_ ref: mcl_session_ref) -> mcl_status {
    onMain { operational(ref) { $0.session.end(); return MCL_OK } }
}

@c public func mcl_session_release(_ ref: mcl_session_ref) -> mcl_status {
    onMain {
        guard let record = Registry.shared.session(ref) else { return MCL_INVALID_HANDLE }
        // Only the handle dies: an active or cleaning owner stays in the registry until retired.
        record.handleReleased = true
        Registry.shared.removeIfDone(record)
        return MCL_OK
    }
}

@c public func mcl_session_is_active(_ ref: mcl_session_ref, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        guard let record = Registry.shared.session(ref) else { return MCL_INVALID_HANDLE }
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = record.session.isActive ? 1 : 0
        return MCL_OK
    }
}

@c public func mcl_session_is_quiescent(_ ref: mcl_session_ref, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        guard let record = Registry.shared.session(ref) else { return MCL_INVALID_HANDLE }
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = record.session.isQuiescent ? 1 : 0
        return MCL_OK
    }
}

@c public func mcl_session_owes_neutralization(_ ref: mcl_session_ref, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        guard let out else { return MCL_INVALID_ARGUMENT }
        return operational(ref) { out.pointee = $0.session.owesNeutralization ? 1 : 0; return MCL_OK }
    }
}

@c public func mcl_session_retry_owed_neutralization(_ ref: mcl_session_ref, _ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        operational(ref) { record in
            let owed = record.session.retryOwedNeutralization()
            out?.pointee = owed ? 1 : 0
            return MCL_OK
        }
    }
}

@c public func mcl_session_attachment(_ ref: mcl_session_ref, _ slot: UInt8, _ out: UnsafeMutablePointer<mcl_attachment>?,
                                      _ present: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain((out, present)) { args in
        let (out, present) = args
        guard let out, let present else { return MCL_INVALID_ARGUMENT }
        return operational(ref) { record in
            guard let manager = Registry.shared.managers[record.managerID] else { return MCL_INVALID_HANDLE }
            if let a = record.session.attachment(slot: Int(slot)) {
                out.pointee = mcl_attachment(id: manager.attachmentID(a)); present.pointee = 1
            } else {
                out.pointee = mcl_attachment(id: 0); present.pointee = 0
            }
            return MCL_OK
        }
    }
}

@MainActor private func feedback(_ ref: mcl_session_ref, _ feedback: UnsafePointer<mcl_feedback>?, _ out: UnsafeMutablePointer<mcl_feedback_outcome>?,
                                 _ route: (SessionRecord, ControllerFeedback) -> ControllerFeedbackResult?) -> mcl_status {
    guard let record = Registry.shared.session(ref) else { return MCL_INVALID_HANDLE }
    guard let feedback, let out else { return MCL_INVALID_ARGUMENT }
    guard versionOK(feedback.pointee.struct_size, feedback.pointee.version, MemoryLayout<mcl_feedback>.size) else { return MCL_VERSION_MISMATCH }
    guard let command = feedback.pointee.value else { return MCL_INVALID_ARGUMENT }
    // A valid ended handle: the call succeeded and the request's outcome is ENDED.
    guard record.session.isActive else { out.pointee = mcl_feedback_outcome(.ended); return MCL_OK }
    record.inFlight += 1
    defer { record.inFlight -= 1; Registry.shared.scheduleSweep() }
    guard let result = route(record, command) else { return MCL_INVALID_ARGUMENT }
    out.pointee = mcl_feedback_outcome(result)
    return MCL_OK
}

@c public func mcl_session_feedback_slot(_ ref: mcl_session_ref, _ slot: UInt8, _ f: UnsafePointer<mcl_feedback>?,
                                         _ out: UnsafeMutablePointer<mcl_feedback_outcome>?) -> mcl_status {
    onMain((f, out)) { args in let (f, out) = args; return feedback(ref, f, out) { record, command in record.session.feedback(slot: Int(slot), command) } }
}

@c public func mcl_session_feedback_attachment(_ ref: mcl_session_ref, _ attachment: mcl_attachment, _ f: UnsafePointer<mcl_feedback>?,
                                               _ out: UnsafeMutablePointer<mcl_feedback_outcome>?) -> mcl_status {
    onMain((f, out)) { args in
        let (f, out) = args
        return feedback(ref, f, out) { record, command in
            guard let a = Registry.shared.managers[record.managerID]?.attachments[attachment.id] else { return nil }
            return record.session.feedback(to: a, command)
        }
    }
}

// MARK: Notifications

@c public func mcl_session_notify_quiescent(_ ref: mcl_session_ref, _ n: UnsafePointer<mcl_notification>?,
                                            _ out: UnsafeMutablePointer<mcl_notification_ref>?) -> mcl_status {
    onMain((n, out)) { args in
        let (n, out) = args
        let registry = Registry.shared
        guard let record = registry.session(ref) else { return MCL_INVALID_HANDLE }
        guard let n, let out else { return MCL_INVALID_ARGUMENT }
        guard versionOK(n.pointee.struct_size, n.pointee.version, MemoryLayout<mcl_notification>.size) else { return MCL_VERSION_MISMATCH }
        let note = NotificationRecord(id: registry.makeID(), sessionID: record.id, vtable: n.pointee)
        registry.notifications[note.id] = note
        record.notifications.insert(note.id)
        // Never inline: an already-quiescent session fires on a fresh turn.
        if record.observedQuiescent { note.state = .due; registry.scheduleSweep() }
        out.pointee = mcl_notification_ref(id: note.id)
        return MCL_OK
    }
}

@c public func mcl_notification_cancel(_ ref: mcl_notification_ref) -> mcl_status {
    onMain {
        let registry = Registry.shared
        guard let note = registry.notifications[ref.id] else { return MCL_INVALID_HANDLE }
        switch note.state {
        case .pending, .due:
            // Cancelling neither ends the session nor its cleanup; dispose follows on a fresh turn.
            note.state = .cancelled
            registry.scheduleSweep()
            return MCL_OK
        case .cancelled: return MCL_OK
        case .firing, .fired, .disposed: return MCL_ALREADY_FIRED
        }
    }
}

// MARK: macOS input access

@c public func mcl_mac_input_access(_ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        #if os(macOS)
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = MacSteamControllerAccess.authorized ? 1 : 0
        return MCL_OK
        #else
        return MCL_UNSUPPORTED_PLATFORM
        #endif
    }
}

/// Shows the system Input Monitoring request: only for the client's own explicit action.
@c public func mcl_mac_request_input_access(_ out: UnsafeMutablePointer<Int32>?) -> mcl_status {
    onMain(out) { out in
        #if os(macOS)
        guard let out else { return MCL_INVALID_ARGUMENT }
        out.pointee = MacSteamControllerAccess.requestAccess() ? 1 : 0
        return MCL_OK
        #else
        return MCL_UNSUPPORTED_PLATFORM
        #endif
    }
}
#endif
