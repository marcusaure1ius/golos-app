import AVFoundation

/// Общая конвертация PCM в целевой формат записи (16kHz mono Int16 LE) для обеих дорожек.
/// Централизует хитрый паттерн `AVAudioConverter`, чтобы он не разъезжался между Mic и System.
public nonisolated enum CapturePCM16 {
    /// Целевой формат файлов дорожек: 16kHz mono Int16 LE.
    public static var targetFormat: AVAudioFormat { AVAudioFormat(
        commonFormat: .pcmFormatInt16,
        sampleRate: 16_000,
        channels: 1,
        interleaved: true
    )! }

    /// Конвертирует один входной буфер в Int16 LE PCM `Data` через переданный конвертер.
    ///
    /// Паттерн «один буфер → noDataNow»: конвертер живёт между вызовами (`.endOfStream` после
    /// первого input заблокировал бы все следующие). При downsample малых буферов (system audio
    /// ~960 кадров) конвертер часто отдаёт уже готовый выход со статусом `.inputRanDry`, а не
    /// `.haveData` — поэтому пишем по факту `frameLength > 0`; провал только при `.error`.
    public static func int16Data(from inBuf: AVAudioPCMBuffer, using converter: AVAudioConverter) -> Data? {
        let target = converter.outputFormat
        guard inBuf.format.sampleRate.isFinite, inBuf.format.sampleRate > 0,
              inBuf.format.channelCount > 0, inBuf.format == converter.inputFormat,
              target.commonFormat == .pcmFormatInt16, target.channelCount == 1 else { return nil }
        if inBuf.frameLength == 0 { return Data() }
        let ratio = target.sampleRate / inBuf.format.sampleRate
        let capacity = (Double(inBuf.frameLength) * ratio).rounded(.up) + 32
        guard capacity.isFinite && capacity > 0 && capacity <= Double(UInt32.max) else { return nil }
        guard let outBuf = AVAudioPCMBuffer(
            pcmFormat: target,
            frameCapacity: AVAudioFrameCount(capacity)
        ) else { return nil }

        var error: NSError?
        var consumed = false
        let status = converter.convert(to: outBuf, error: &error, withInputFrom: { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            consumed = true
            return inBuf
        })
        if status == .error || error != nil { return nil }
        let frameCount = Int(outBuf.frameLength)
        if frameCount == 0 { return Data() } // Resampler buffering is not a capture failure.
        guard let int16Ptr = outBuf.int16ChannelData?[0] else { return nil }
        return Data(bytes: int16Ptr, count: frameCount * 2)
    }
}
