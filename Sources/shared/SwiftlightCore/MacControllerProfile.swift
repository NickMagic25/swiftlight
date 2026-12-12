/// Family carried in a GameStream controller arrival packet.
public enum ControllerFamily: UInt8, Sendable {
    case unknown = 0, xbox, playStation, nintendo, steam
}

/// The host chooses the actual emulated device according to its drivers and configuration.
public enum MacControllerProfile: String, CaseIterable, Codable, Sendable {
    case automatic, steam, xbox, playStation, nintendo

    public var label: String {
        switch self {
        case .automatic: "Auto Detect"
        case .steam: "Steam Controller"
        case .xbox: "Xbox"
        case .playStation: "PlayStation"
        case .nintendo: "Nintendo Switch"
        }
    }

    public func family(for detected: ControllerFamily) -> ControllerFamily {
        switch self {
        case .automatic: detected
        case .steam: .steam
        case .xbox: .xbox
        case .playStation: .playStation
        case .nintendo: .nintendo
        }
    }
}
