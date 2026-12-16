import CStreamBridge
import Foundation

/// Opt-in, Debug-only record of how one start attempt's name-resolution stage chose
/// the host endpoint: the input's address class, each resolver pass's candidate
/// classes in resolver order with the outcome of the TCP test common-c already ran,
/// and the class of the address it kept. Values are classes and counts only: no host
/// names, addresses, interface names or indexes, ports, URLs or error codes.
public struct RouteSelectionDiagnostics: Encodable, Equatable, Sendable {
    public enum Status: String, Encodable, Sendable {
        /// common-c recorded this start's resolution stage (which may not have been reached).
        case collected
        /// Opted in and a start was running when this report took its snapshot, with no
        /// record captured yet: it may have been resolving and testing candidates, or
        /// already in a later stage. A start that finishes afterwards does not change
        /// a report already taken.
        case inProgress
        /// Opted in, but no start of this stream entered common-c's collection (never
        /// started, or cancelled or rejected before it).
        case unavailable
    }
    public enum InputKind: String, Encodable, Sendable {
        case unavailable, numericIPv4, numericIPv6, multicastDNSName, dnsName
    }
    public enum Stage: String, Encodable, Sendable {
        case notReached, selected, resolutionFailed, localAddressFailed, unknown
    }
    public enum Family: String, Encodable, Sendable { case unspecified, ipv4, ipv6, other }
    public enum Kind: String, Encodable, Sendable {
        case unavailable, ipv4Private, ipv4LinkLocal, ipv4Loopback, ipv4Global, ipv4Other
        case ipv6LinkLocal, ipv6UniqueLocal, ipv6Loopback, ipv6IPv4Mapped, ipv6Global, ipv6Other, other
    }
    public enum Outcome: String, Encodable, Sendable {
        case notReached, accepted, rejected, timedOut, notTested, unknown
    }
    /// Functional type of a scoped IPv6 candidate's interface. IPv4 and unscoped IPv6
    /// candidates are `unscoped`: no route lookup is made to guess their interface.
    public enum InterfaceClass: String, Encodable, Sendable {
        case unscoped, wired, wifi, cellular, loopback, other, unknown
    }
    public enum PortCategory: String, Encodable, Sendable {
        case unavailable, standardHTTPS, standardHTTP, standardRTSP, alternate
    }
    public enum PassResult: String, Encodable, Sendable {
        case incomplete, resolverFailed, noWorkingAddress, selected
    }
    /// Where a candidate's route would leave, evaluated only while a route policy is active
    /// (absent otherwise): `other` is a classified interface that is not wired, `unknown`
    /// means no system route or no classification.
    public enum Egress: String, Encodable, Sendable { case wired, other, unknown }
    /// The same attempt's video RTP socket receive buffer, recorded once when it was bound.
    /// Byte counts are as the socket APIs report them; an absent value was not available.
    public struct ReceiveBuffer: Encodable, Equatable, Sendable {
        public enum State: String, Encodable, Sendable {
            /// This collected attempt ended before video-socket binding was reached.
            case notReached
            case measured
            case bindFailed
            /// Bound, but the granted size could not be read.
            case queryFailed
            /// A native value this build does not define.
            case unknown
        }
        public let state: State
        /// The size common-c first asked for; absent when no socket was attempted.
        public let requestedBytes: Int?
        /// The size setsockopt accepted after common-c's existing step-down; absent if none.
        public let acceptedBytes: Int?
        /// getsockopt(SO_RCVBUF) right after binding; present only when `measured`.
        public let grantedBytes: Int?
    }
    /// Whether an up, running interface with an address classified as wired existed at the start.
    public enum WiredInterface: String, Encodable, Sendable { case present, absent }
    /// What the `wiredFirst` policy amounted to for this attempt, from the record alone.
    public enum WiredFirstOutcome: String, Encodable, Sendable {
        /// A wired candidate was tested, accepted and kept.
        case wiredSelected
        /// The only candidate was wired and was kept without a test (as without the policy).
        case wiredKeptUntested
        /// A wired candidate was tested and rejected or timed out; another was kept.
        case wiredUnreachableFellBack
        /// A wired interface was up, but no recorded candidate's route left through it.
        case noWiredCandidate
        /// No wired interface was up and no candidate's route left through one.
        case noWiredInterface
        /// No address was kept.
        case noSelection
        /// The record cannot say: truncated, unclassified or otherwise incomplete.
        case undetermined
    }

    public struct Candidate: Encodable, Equatable, Sendable {
        public let family: Family
        public let kind: Kind
        public let interface: InterfaceClass
        public var egress: Egress? = nil
    }
    public struct TestedCandidate: Encodable, Equatable, Sendable {
        public let family: Family
        public let kind: Kind
        public let interface: InterfaceClass
        public let outcome: Outcome
        public var egress: Egress? = nil
        /// 1-based order in which it was tested or kept untested; absent if neither.
        public var testedOrder: Int? = nil
    }
    public struct Pass: Encodable, Equatable, Sendable {
        public let portCategory: PortCategory
        public let requestedFamily: Family
        public let result: PassResult
        /// Every candidate the resolver returned for this pass, in its order.
        public let candidateTotal: Int
        /// The first candidates, at most `SF_ROUTE_MAX_CANDIDATES`.
        public let candidates: [TestedCandidate]
        public let candidatesTruncated: Bool
        /// 1-based resolver position of the kept candidate, even beyond the recorded ones.
        public let selectedPosition: Int?
        public var policy: RouteSelectionPolicy = .systemOrder
    }

    public let status: Status
    public let inputKind: InputKind?
    public let stage: Stage?
    /// Every resolver pass the stage ran (each port test, and any IPv4 fallback).
    public let passTotal: Int
    public let passes: [Pass]
    public let passesTruncated: Bool
    /// Present only when the stage kept an address; never inferred from the local socket.
    public let selected: Candidate?
    public var wiredInterface: WiredInterface? = nil
    /// Present for a collected record.
    public var videoReceiveBuffer: ReceiveBuffer? = nil
    /// Present only when a pass used the `wiredFirst` policy.
    public var wiredFirstOutcome: WiredFirstOutcome? = nil
    /// The stream's interface binding (Prefer Ethernet); `notRequested` otherwise.
    public var boundInterface: BoundInterfaceStatus? = nil
    /// How the start's endpoint was chosen, set by the app from its route preparation.
    public var preparation: RoutePreparation? = nil
    public let caveat = "Classes only. Recorded at common-c's own resolution and TCP-test points for this attempt. Interface classes come only from the scope the resolver reported for IPv6 candidates. Candidates are listed in the system resolver's order; testedOrder gives the order they were tested in. Egress is evaluated only under a route policy, from the scope or the source address the system route picks (a UDP connect that sends nothing). No host traffic is added."

    static let unavailable = RouteSelectionDiagnostics(status: .unavailable, inputKind: nil, stage: nil,
        passTotal: 0, passes: [], passesTruncated: false, selected: nil)
    static let inProgress = RouteSelectionDiagnostics(status: .inProgress, inputKind: nil, stage: nil,
        passTotal: 0, passes: [], passesTruncated: false, selected: nil)

    /// One read of the bridge's state. The record is used only when captured; the bridge
    /// defines no other state, so any other value reads as unavailable.
    static func snapshot(state: Int32, record: SFRouteDiagnostics) -> RouteSelectionDiagnostics {
        switch state {
        case Int32(SF_ROUTE_STATE_CAPTURED): return RouteSelectionDiagnostics(record)
        case Int32(SF_ROUTE_STATE_IN_PROGRESS): return .inProgress
        default: return .unavailable
        }
    }

    private init(status: Status, inputKind: InputKind?, stage: Stage?, passTotal: Int, passes: [Pass],
                 passesTruncated: Bool, selected: Candidate?) {
        self.status = status; self.inputKind = inputKind; self.stage = stage; self.passTotal = passTotal
        self.passes = passes; self.passesTruncated = passesTruncated; self.selected = selected
    }

    init(_ raw: SFRouteDiagnostics) {
        var raw = raw
        let passCount = min(Int(raw.passes_recorded), Int(SF_ROUTE_MAX_PASSES))
        let passes: [Pass] = withUnsafeBytes(of: &raw.passes) { buffer in
            let all = buffer.bindMemory(to: SFRoutePass.self)
            return (0..<passCount).map { index in
                var pass = all[index]
                let count = min(Int(pass.candidates_recorded), Int(SF_ROUTE_MAX_CANDIDATES))
                let candidates: [TestedCandidate] = withUnsafeBytes(of: &pass.candidates) { candidates in
                    let list = candidates.bindMemory(to: SFRouteCandidate.self)
                    return (0..<count).map { position in
                        let c = list[position]
                        return TestedCandidate(family: Self.family(c.family), kind: Self.kind(c.kind),
                            interface: Self.interface(c.interface_class), outcome: Self.outcome(c.outcome),
                            egress: Self.egress(c.egress), testedOrder: c.test_order == 0 ? nil : Int(c.test_order))
                    }
                }
                return Pass(portCategory: Self.port(pass.port_category), requestedFamily: Self.family(pass.requested_family),
                    result: Self.passResult(pass.result), candidateTotal: Int(pass.candidate_total), candidates: candidates,
                    candidatesTruncated: Int(pass.candidate_total) > candidates.count,
                    selectedPosition: pass.selected_position == 0 ? nil : Int(pass.selected_position),
                    policy: RouteSelectionPolicy(native: pass.policy))
            }
        }
        self.init(status: .collected, inputKind: Self.input(raw.input_kind), stage: Self.stage(raw.stage),
            passTotal: Int(raw.pass_total), passes: passes, passesTruncated: Int(raw.pass_total) > passes.count,
            selected: raw.selected_available ? Candidate(family: Self.family(raw.selected.family),
                kind: Self.kind(raw.selected.kind), interface: Self.interface(raw.selected.interface_class),
                egress: Self.egress(raw.selected.egress)) : nil)
        wiredInterface = raw.wired_interface == UInt8(SF_ROUTE_WIRED_PRESENT) ? .present
            : raw.wired_interface == UInt8(SF_ROUTE_WIRED_ABSENT) ? .absent : nil
        videoReceiveBuffer = Self.receiveBuffer(raw.video_receive_buffer)
        wiredFirstOutcome = Self.wiredFirstOutcome(passes: passes, passesTruncated: passesTruncated,
            selected: selected, wiredInterface: wiredInterface)
    }

    /// Derived only from recorded classes; anything the record cannot show is `undetermined`.
    static func wiredFirstOutcome(passes: [Pass], passesTruncated: Bool, selected: Candidate?,
                                  wiredInterface: WiredInterface?) -> WiredFirstOutcome? {
        guard passes.contains(where: { $0.policy == .wiredFirst }) else { return nil }
        let candidates = passes.flatMap(\.candidates)
        guard let selected else { return .noSelection }
        if selected.egress == .wired {
            guard let pass = passes.last(where: { $0.result == .selected }), let position = pass.selectedPosition,
                  position <= pass.candidates.count else { return .undetermined }
            switch pass.candidates[position - 1].outcome {
            case .accepted: return .wiredSelected
            case .notTested: return .wiredKeptUntested
            default: return .undetermined
            }
        }
        if candidates.contains(where: { $0.egress == .wired && ($0.outcome == .rejected || $0.outcome == .timedOut) }) {
            return .wiredUnreachableFellBack
        }
        let complete = !passesTruncated && passes.allSatisfy { !$0.candidatesTruncated }
            && candidates.allSatisfy { $0.egress == .wired || $0.egress == .other }
        guard complete, !candidates.contains(where: { $0.egress == .wired }) else { return .undetermined }
        switch wiredInterface {
        case .present: return .noWiredCandidate
        case .absent: return .noWiredInterface
        case nil: return .undetermined
        }
    }

    /// Debug builds collect only when the launch environment sets
    /// `SWIFTLIGHT_ROUTE_DIAGNOSTICS=1`. Release builds never collect.
    public static func isRequested(environment: [String: String] = ProcessInfo.processInfo.environment) -> Bool {
        #if DEBUG
        environment["SWIFTLIGHT_ROUTE_DIAGNOSTICS"] == "1"
        #else
        false
        #endif
    }

    // Unknown native values stay explicit rather than defaulting to a success class.
    private static func input(_ v: UInt8) -> InputKind {
        [.unavailable, .numericIPv4, .numericIPv6, .multicastDNSName, .dnsName][safe: v] ?? .unavailable
    }
    private static func stage(_ v: UInt8) -> Stage {
        [.notReached, .selected, .resolutionFailed, .localAddressFailed][safe: v] ?? .unknown
    }
    private static func family(_ v: UInt8) -> Family { [.unspecified, .ipv4, .ipv6, .other][safe: v] ?? .other }
    private static func kind(_ v: UInt8) -> Kind {
        [.unavailable, .ipv4Private, .ipv4LinkLocal, .ipv4Loopback, .ipv4Global, .ipv4Other, .ipv6LinkLocal,
         .ipv6UniqueLocal, .ipv6Loopback, .ipv6IPv4Mapped, .ipv6Global, .ipv6Other, .other][safe: v] ?? .unavailable
    }
    private static func outcome(_ v: UInt8) -> Outcome {
        [.notReached, .accepted, .rejected, .timedOut, .notTested][safe: v] ?? .unknown
    }
    private static func interface(_ v: UInt8) -> InterfaceClass {
        [.unscoped, .wired, .wifi, .cellular, .loopback, .other, .unknown][safe: v] ?? .unknown
    }
    private static func port(_ v: UInt8) -> PortCategory {
        [.unavailable, .standardHTTPS, .standardHTTP, .standardRTSP, .alternate][safe: v] ?? .unavailable
    }
    static func receiveBuffer(_ raw: SFReceiveBuffer) -> ReceiveBuffer {
        let state: ReceiveBuffer.State = switch raw.state {
        case UInt8(SF_RECEIVE_BUFFER_NOT_REACHED): .notReached
        case UInt8(SF_RECEIVE_BUFFER_MEASURED): .measured
        case UInt8(SF_RECEIVE_BUFFER_BIND_FAILED): .bindFailed
        case UInt8(SF_RECEIVE_BUFFER_QUERY_FAILED): .queryFailed
        default: .unknown
        }
        let attempted = state != .notReached && state != .unknown && raw.requested > 0
        return ReceiveBuffer(state: state, requestedBytes: attempted ? Int(raw.requested) : nil,
            acceptedBytes: attempted && raw.accepted ? Int(raw.accepted_size) : nil,
            grantedBytes: state == .measured ? Int(raw.granted) : nil)
    }
    private static func egress(_ v: UInt8) -> Egress? {
        switch v {
        case UInt8(SF_ROUTE_EGRESS_NOT_EVALUATED): nil
        case UInt8(SF_ROUTE_EGRESS_WIRED): .wired
        case UInt8(SF_ROUTE_EGRESS_OTHER): .other
        default: .unknown
        }
    }
    private static func passResult(_ v: UInt8) -> PassResult {
        [.incomplete, .resolverFailed, .noWorkingAddress, .selected][safe: v] ?? .incomplete
    }
}

private extension Array {
    subscript(safe index: UInt8) -> Element? { Int(index) < count ? self[Int(index)] : nil }
}

/// The interface binding of one stream's connection (`sf_stream_bound_interface_status`).
/// Counts are sockets actually bound; no interface name, index or address is carried.
public struct BoundInterfaceStatus: Encodable, Equatable, Sendable {
    public enum State: String, Encodable, Sendable {
        case notRequested
        /// Set for the start; sockets that could not be bound failed instead of using another route.
        case active
        /// The interface no longer had the probed name and index, so the stream did not start.
        case refused
        case unknown
    }
    public enum Failure: String, Encodable, Sendable { case interfaceGone, interfaceChanged, option, unsupported, unknown }
    public let state: State
    public let tcpSockets: Int
    public let udpSockets: Int
    public let enetSockets: Int
    public let failures: Int
    public let firstFailure: Failure?

    init(_ raw: SFBoundInterfaceStatus) {
        state = switch raw.state {
        case UInt8(SF_BOUND_NOT_REQUESTED): .notRequested
        case UInt8(SF_BOUND_ACTIVE): .active
        case UInt8(SF_BOUND_REFUSED): .refused
        default: .unknown
        }
        tcpSockets = Int(raw.tcp_sockets); udpSockets = Int(raw.udp_sockets)
        enetSockets = Int(raw.enet_sockets); failures = Int(raw.failures)
        firstFailure = switch raw.first_failure {
        case UInt8(SF_BOUND_FAILURE_NONE): nil
        case UInt8(SF_BOUND_FAILURE_INTERFACE_GONE): .interfaceGone
        case UInt8(SF_BOUND_FAILURE_INTERFACE_CHANGED): .interfaceChanged
        case UInt8(SF_BOUND_FAILURE_OPTION): .option
        case UInt8(SF_BOUND_FAILURE_UNSUPPORTED): .unsupported
        default: .unknown
        }
    }
}

/// How the app chose this start's endpoint before the transport resolved it. Classes only.
public struct RoutePreparation: Encodable, Equatable, Sendable {
    public enum Preference: String, Encodable, Sendable { case automatic, preferEthernet, preferIPv4 }
    public enum Endpoint: String, Encodable, Sendable {
        /// The saved address, resolved by the transport in `resolverOrder`.
        case saved
        /// A wired route authenticated with the saved host's pin and ID; sockets bound to it.
        case boundWired
        /// Debug `SWIFTLIGHT_TEST_STREAM_HOST`.
        case testOverride
    }
    public enum WiredOutcome: String, Encodable, Sendable {
        /// A reachable wired route authenticated as the saved host.
        case bound
        /// No up, running wired interface: the ordinary route was used.
        case noWiredInterface
        /// Wired present, but no bound connect reached the host: the ordinary route was used.
        case unreachable
        /// Wired routes connected, but none authenticated as the saved host: the ordinary route was used.
        case notAuthenticated
    }
    public let preference: Preference
    public let endpoint: Endpoint
    public let resolverOrder: RouteSelectionPolicy
    /// Present only for Prefer Ethernet.
    public let wiredOutcome: WiredOutcome?
    /// Wired routes that connected, and how many were tried for authentication.
    public let wiredRoutesReachable: Int?
    public let wiredRoutesTried: Int?
    public init(preference: Preference, endpoint: Endpoint, resolverOrder: RouteSelectionPolicy,
                wiredOutcome: WiredOutcome? = nil, wiredRoutesReachable: Int? = nil, wiredRoutesTried: Int? = nil) {
        self.preference = preference; self.endpoint = endpoint; self.resolverOrder = resolverOrder
        self.wiredOutcome = wiredOutcome; self.wiredRoutesReachable = wiredRoutesReachable; self.wiredRoutesTried = wiredRoutesTried
    }
}
