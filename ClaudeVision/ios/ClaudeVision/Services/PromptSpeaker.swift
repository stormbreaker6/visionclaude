import Foundation
import AVFoundation

/// STORMBREAKER: short spoken prompts for hands-free use ("Go ahead.", spoken errors),
/// played through whatever audio route is active (the glasses in Ray-Ban mode).
/// `say` waits until the prompt has finished, so the mic never hears it.
@MainActor
final class PromptSpeaker: NSObject, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var continuation: CheckedContinuation<Void, Never>?
    private var promptID = 0

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    func say(_ text: String) async {
        finish()  // never leave an earlier prompt waiting
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        promptID += 1
        let id = promptID
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            continuation = c
            synthesizer.speak(utterance)
            // Safety net: never wait more than 8 seconds for a prompt.
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self, self.promptID == id else { return }
                self.finish()
            }
        }
    }

    private func finish() {
        continuation?.resume()
        continuation = nil
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.finish() }
    }
}
