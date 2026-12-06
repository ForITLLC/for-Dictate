import AVFoundation
import XCTest
@testable import VoiceInk

final class RecordedInputSignalTests: XCTestCase {
    func testZeroSignalInAShortCaptureIsRecordedAsSilence() async throws {
        let url = try writeWAV(Array(repeating: 0, count: 1_360))
        let duration = await RecordedInputSignal.silentDuration(for: url)
        XCTAssertEqual(duration, 0.085)
        XCTAssertFalse(HistorySuccessPolicy.isSuccessful(
            status: TranscriptionStatus.silentInput.rawValue, rawText: "Microphone sent silence."
        ))
    }

    func testNearZeroRequiresEnoughSamplesPastWarmup() async throws {
        let short = try writeWAV(Array(repeating: -3, count: 3_200))
        let long = try writeWAV(Array(repeating: -3, count: 8_000))
        let shortDuration = await RecordedInputSignal.silentDuration(for: short)
        let longDuration = await RecordedInputSignal.silentDuration(for: long)
        XCTAssertNil(shortDuration)
        XCTAssertEqual(longDuration, 0.5)
    }

    func testSignalAtEitherEndOfTheCaptureIsPreserved() async throws {
        let gap = Array(repeating: Int16.zero, count: 8_000)
        let early = try writeWAV([4] + gap)
        let late = try writeWAV(gap + [Int16.min])
        let earlyDuration = await RecordedInputSignal.silentDuration(for: early)
        let lateDuration = await RecordedInputSignal.silentDuration(for: late)
        XCTAssertNil(earlyDuration)
        XCTAssertNil(lateDuration)
    }

    private func writeWAV(_ samples: [Int16]) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false
        ))
        let frames = AVAudioFrameCount(samples.count)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
        buffer.frameLength = frames
        let channel = try XCTUnwrap(buffer.int16ChannelData?[0])
        try samples.withUnsafeBufferPointer { source in
            channel.update(from: try XCTUnwrap(source.baseAddress), count: source.count)
        }
        let file = try AVAudioFile(
            forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: false
        )
        try file.write(from: buffer)
        return url
    }
}
