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

        let mixed = ClipExporter.mixAudio(from: [audio], videoSamples: [video], start: start)

        XCTAssertEqual(try XCTUnwrap(mixed.first).presentationTimeStamp, start)
        XCTAssertEqual(mixed.reduce(0) { $0 + $1.numSamples }, 1600)
        XCTAssertEqual(ClipBuffer.endTime(of: try XCTUnwrap(mixed.last)), CMTime(value: 3001, timescale: 30))
    }

    func testAudioOutsideVideoDoesNotCreateAnAudioTrack() throws {
        let start = CMTime(value: 100, timescale: 1)
        let video = try videoSample(at: start, duration: CMTime(value: 1, timescale: 30), keyframe: true)
        let audio = ClipBuffer(kind: .audio)
        audio.append(try pcmSample(at: start - CMTime(value: 1, timescale: 100), frames: 480))
        audio.append(try pcmSample(at: start + CMTime(value: 1, timescale: 30), frames: 480))

        XCTAssertTrue(ClipExporter.mixAudio(from: [audio], videoSamples: [video], start: start).isEmpty)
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
