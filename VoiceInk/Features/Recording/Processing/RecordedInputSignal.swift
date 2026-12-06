import AVFoundation

enum RecordedInputSignal {
    private static let nearZeroPeak = 3
    private static let minimumNearZeroDuration: TimeInterval = 0.4

    /// Only the recorder's own WAV is examined. A normal recording can exit as
    /// soon as one sample exceeds the threshold.
    static func silentDuration(for url: URL) async -> TimeInterval? {
        await Task.detached(priority: .userInitiated) { inspect(url) }.value
    }

    private static func inspect(_ url: URL) -> TimeInterval? {
        guard let file = try? AVAudioFile(forReading: url, commonFormat: .pcmFormatInt16, interleaved: false),
            file.processingFormat.sampleRate > 0,
            let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)
        else { return nil }

        let frameCount = file.length
        var peak = 0
        while file.framePosition < frameCount {
            let frames = AVAudioFrameCount(min(Int64(buffer.frameCapacity), frameCount - file.framePosition))
            guard (try? file.read(into: buffer, frameCount: frames)) != nil,
                buffer.frameLength == frames,
                let channelData = buffer.int16ChannelData
            else { return nil }

            for channel in 0..<Int(buffer.format.channelCount) {
                for sample in UnsafeBufferPointer(start: channelData[channel], count: Int(frames)) {
                    let magnitude = abs(Int(sample))
                    guard magnitude <= nearZeroPeak else { return nil }
                    peak = max(peak, magnitude)
                }
            }
        }

        let duration = Double(file.framePosition) / file.processingFormat.sampleRate
        guard duration > 0, peak == 0 || duration >= minimumNearZeroDuration else { return nil }
        return duration
    }
}
