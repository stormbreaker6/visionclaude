import Foundation
import Combine
import AVFoundation
import Accelerate

/// STORMBREAKER: a short, plain log of every question, shown in Settings > Voice log.
/// One screenshot of it says exactly where a question stopped: which mic, whether any
/// sound reached the app, what was heard, whether it was sent, and whether the answer played.
@MainActor
final class VoiceLog: ObservableObject {
    static let shared = VoiceLog()

    struct Entry: Identifiable {
        let id = UUID()
        let time: Date
        let text: String
    }

    @Published private(set) var entries: [Entry] = []
    private let maxEntries = 200

    private static let timeFormat: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func add(_ text: String) {
        print("[Voice] \(text)")
        entries.append(Entry(time: Date(), text: text))
        if entries.count > maxEntries {
            entries.removeFirst(entries.count - maxEntries)
        }
    }

    func clear() {
        entries.removeAll()
    }

    /// Newest first, as plain text for copying.
    var asText: String {
        entries.reversed()
            .map { "\(Self.timeFormat.string(from: $0.time))  \($0.text)" }
            .joined(separator: "\n")
    }

    static func time(_ date: Date) -> String { timeFormat.string(from: date) }
}

/// Collects sound levels from the recorder's audio thread for the main thread to read.
final class LevelMeter: @unchecked Sendable {
    private let lock = NSLock()
    private var buffers = 0
    private var maxPeak: Float = 0
    private var lastPeak: Float = 0

    struct Reading: Equatable {
        var buffers: Int
        var maxPeak: Float
        var lastPeak: Float
    }

    func reset() {
        lock.lock(); defer { lock.unlock() }
        buffers = 0
        maxPeak = 0
        lastPeak = 0
    }

    func record(peak: Float) {
        lock.lock(); defer { lock.unlock() }
        buffers += 1
        lastPeak = peak
        if peak > maxPeak { maxPeak = peak }
    }

    func read() -> Reading {
        lock.lock(); defer { lock.unlock() }
        return Reading(buffers: buffers, maxPeak: maxPeak, lastPeak: lastPeak)
    }

    /// True when the recorder got nothing usable: no buffers at all, or only exact zeros
    /// (digital silence). A real mic, even a very quiet one, never reads exactly zero.
    static func isDeadInput(_ reading: Reading) -> Bool {
        reading.buffers == 0 || reading.maxPeak == 0
    }

    /// Loudest sample in a recorder buffer (called on the audio thread).
    static func peak(of buffer: AVAudioPCMBuffer) -> Float {
        guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        var peak: Float = 0
        vDSP_maxmgv(channel, 1, &peak, vDSP_Length(buffer.frameLength))
        return peak
    }

    /// 0...1 for the on-screen bar (speech peaks are around 0.05–0.5).
    static func barLevel(peak: Float) -> Double {
        guard peak > 0 else { return 0 }
        let db = 20 * log10(Double(peak))          // -inf...0
        return min(1, max(0, (db + 50) / 50))       // -50 dB → 0, 0 dB → 1
    }
}
