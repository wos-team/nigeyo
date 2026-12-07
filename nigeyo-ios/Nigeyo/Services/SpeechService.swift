import AVFoundation
import Observation
import SwiftUI

/// On-device read-aloud (AVSpeechSynthesizer). Nothing leaves the device.
@MainActor
@Observable
final class SpeechService: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = SpeechService()

    private(set) var speakingId: String?
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()

    override private init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Speaks `text`; `id` identifies the button that started it so only that one shows "stop".
    func toggle(_ text: String, language: String, id: String) {
        if speakingId == id { stop(); return }
        synthesizer.stopSpeaking(at: .immediate)
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: Self.voiceLanguage(language))
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.95
        speakingId = id
        synthesizer.speak(utterance)
    }

    func stop() {
        synthesizer.stopSpeaking(at: .immediate)
        speakingId = nil
    }

    static func voiceLanguage(_ id: String) -> String {
        ["ja": "ja-JP", "en": "en-US", "ko": "ko-KR"][id] ?? id
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in self.speakingId = nil }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in if !self.synthesizer.isSpeaking { self.speakingId = nil } }
    }
}

/// "Read aloud" / "Stop" button in the shared button style.
struct SpeakButton: View {
    var title: String
    var stopTitle: String
    var text: String
    var language: String
    var id: String
    var kind: NButtonStyleKind = .secondary
    private var speech: SpeechService { .shared }

    var body: some View {
        let speaking = speech.speakingId == id
        Button {
            speech.toggle(text, language: language, id: id)
        } label: {
            Label(speaking ? stopTitle : title, systemImage: speaking ? "stop.fill" : "speaker.wave.2.fill")
        }
        .buttonStyle(NButtonStyle(kind: kind))
    }
}
