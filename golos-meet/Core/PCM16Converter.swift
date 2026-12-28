import AVFoundation
import DictationKit

/// Both recording tracks and live dictation must agree on resampler semantics.
nonisolated enum PCM16Converter {
    static var targetFormat: AVAudioFormat { CapturePCM16.targetFormat }
    static func int16Data(from input: AVAudioPCMBuffer, using converter: AVAudioConverter) -> Data? {
        CapturePCM16.int16Data(from: input, using: converter)
    }
}
