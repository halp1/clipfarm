import AVFoundation
import CoreMedia
import XCTest
@testable import ClipFarm

final class AudioMixdownTests: XCTestCase {
    func testSingleVideoFrameCapsAudioAtEndOfPicture() throws {
        let start = CMTime(value: 100, timescale: 1)
        let video = try videoSample(at: start, duration: CMTime(value: 1, timescale: 30), keyframe: true)
        let audio = ClipBuffer(kind: .audio)
        audio.append(try pcmSample(at: start, frames: 2048))

        let mixed = ClipExporter.mixAudio(from: [audio], start: start, end: ClipBuffer.endTime(of: video))

        XCTAssertEqual(try XCTUnwrap(mixed.first).presentationTimeStamp, start)
        XCTAssertEqual(mixed.reduce(0) { $0 + $1.numSamples }, 1600)
        XCTAssertEqual(ClipBuffer.endTime(of: try XCTUnwrap(mixed.last)), CMTime(value: 3001, timescale: 30))
    }

    func testShortGapDoesNotShiftTheNextAudioPacketEarlier() throws {
        let start = CMTime(value: 100, timescale: 1)
        let first = try pcmSample(at: start, frames: 480, value: 0.25)
        let second = try pcmSample(at: start + CMTime(value: 1, timescale: 50), frames: 480, value: 0.5)

        let mixed = AudioMixdown.mix(sources: [[first, second]], start: start, duration: CMTime(value: 1, timescale: 25))
        XCTAssertEqual(try leftSample(in: mixed, at: 240), 0.25, accuracy: 0.001)
        XCTAssertEqual(try leftSample(in: mixed, at: 720), 0, accuracy: 0.001)
        XCTAssertEqual(try leftSample(in: mixed, at: 1000), 0.5, accuracy: 0.001)
    }

    func testSmallTimestampDifferencesCannotAccumulateIntoAVDrift() throws {
        let start = CMTime(value: 100, timescale: 1)
        let source = try (0...20).map { index in
            try pcmSample(at: start + CMTime(value: Int64(21 * index), timescale: 2000),
                          frames: 480, value: index == 20 ? 0.5 : 0)
        }

        let mixed = AudioMixdown.mix(sources: [source], start: start, duration: CMTime(value: 1, timescale: 4))

        XCTAssertEqual(try leftSample(in: mixed, at: 9700), 0, accuracy: 0.001)
        XCTAssertEqual(try leftSample(in: mixed, at: 10300), 0.5, accuracy: 0.001)
    }

    func testTimestampRecoveryDoesNotMixASourceWithItself() throws {
        let source = try [0, 13, 20].map {
            try pcmSample(at: CMTime(value: Int64($0), timescale: 1000), frames: 480)
        }
        let mixed = AudioMixdown.mix(sources: [source], start: .zero, duration: CMTime(value: 1, timescale: 25))

        XCTAssertEqual(try leftSample(in: mixed, at: 1000), 0.25, accuracy: 0.001)
    }

    func testAudioAfterLastChangedFrameIsIncludedThroughSave() throws {
        let video = ClipBuffer()
        video.append(try videoSample(at: .zero, duration: CMTime(value: 1, timescale: 30), keyframe: true))
        let audio = ClipBuffer(kind: .audio)
        audio.append(try pcmSample(at: CMTime(value: 1, timescale: 1), frames: 480, value: 0.25))
        audio.append(try pcmSample(at: CMTime(value: 2, timescale: 1), frames: 480, value: 0.75))
        let clip = try XCTUnwrap(video.trailing(2, endingAt: CMTime(value: 2, timescale: 1)))

        let mixed = ClipExporter.mixAudio(from: [audio], start: clip.start, end: clip.end)

        XCTAssertEqual(mixed.reduce(0) { $0 + $1.numSamples }, 96000)
        XCTAssertEqual(try leftSample(in: mixed, at: 48240), 0.25, accuracy: 0.001)
    }

    func testAudioOutsideVideoDoesNotCreateAnAudioTrack() throws {
        let start = CMTime(value: 100, timescale: 1)
        let video = try videoSample(at: start, duration: CMTime(value: 1, timescale: 30), keyframe: true)
        let audio = ClipBuffer(kind: .audio)
        audio.append(try pcmSample(at: start - CMTime(value: 1, timescale: 100), frames: 480))
        audio.append(try pcmSample(at: start + CMTime(value: 1, timescale: 30), frames: 480))

        XCTAssertTrue(ClipExporter.mixAudio(from: [audio], start: start, end: ClipBuffer.endTime(of: video)).isEmpty)
    }
}

private func pcmSample(at time: CMTime, frames: Int, value: Float = 0.25) throws -> CMSampleBuffer {
    let format = try XCTUnwrap(AVAudioFormat(
        commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: true
    ))
    let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
    pcm.frameLength = AVAudioFrameCount(frames)
    let data = try XCTUnwrap(pcm.floatChannelData?[0])
    data.update(repeating: value, count: frames * 2)

    var timing = CMSampleTimingInfo(
        duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: time, decodeTimeStamp: .invalid
    )
    var output: CMSampleBuffer?
    XCTAssertEqual(CMSampleBufferCreate(
        allocator: kCFAllocatorDefault,
        dataBuffer: nil,
        dataReady: false,
        makeDataReadyCallback: nil,
        refcon: nil,
        formatDescription: format.formatDescription,
        sampleCount: frames,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 0,
        sampleSizeArray: nil,
        sampleBufferOut: &output
    ), noErr)
    let sample = try XCTUnwrap(output)
    XCTAssertEqual(CMSampleBufferSetDataBufferFromAudioBufferList(
        sample,
        blockBufferAllocator: kCFAllocatorDefault,
        blockBufferMemoryAllocator: kCFAllocatorDefault,
        flags: 0,
        bufferList: pcm.audioBufferList
    ), noErr)
    return sample
}

private func leftSample(in packets: [CMSampleBuffer], at frame: Int) throws -> Float {
    var start = 0
    for packet in packets {
        let end = start + packet.numSamples
        defer { start = end }
        guard frame < end else { continue }
        let pcm = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: AudioMixdown.outputFormat,
                                                  frameCapacity: AVAudioFrameCount(packet.numSamples)))
        pcm.frameLength = AVAudioFrameCount(packet.numSamples)
        XCTAssertEqual(CMSampleBufferCopyPCMDataIntoAudioBufferList(
            packet, at: 0, frameCount: Int32(packet.numSamples), into: pcm.mutableAudioBufferList
        ), noErr)
        return try XCTUnwrap(pcm.floatChannelData?[0])[frame - start]
    }
    XCTFail("Missing audio frame \(frame)")
    return .nan
}
