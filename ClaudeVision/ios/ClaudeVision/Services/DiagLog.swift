import Foundation
import UIKit

/// STORMBREAKER: a short, on-device log of what the hands-free flow did, shown in Settings,
/// so a failed test says exactly which step failed instead of leaving us to guess.
/// Holds no tokens or message text beyond what you said to Claude.
@MainActor
final class DiagLog: ObservableObject {
    static let shared = DiagLog()

    @Published private(set) var lines: [String] = []
    private let maxLines = 80
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ message: String) {
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "screen"
        case .inactive: state = "inactive"
        case .background: state = "background"
        @unknown default: state = "?"
        }
        let line = "\(formatter.string(from: Date())) [\(state)] \(message)"
        print("[Diag] \(line)")
        lines.append(line)
        if lines.count > maxLines { lines.removeFirst(lines.count - maxLines) }
    }

    func clear() { lines.removeAll() }

    var text: String { lines.joined(separator: "\n") }
}
