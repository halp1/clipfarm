import CoreMedia
import XCTest
@testable import ClipFarm

final class ClipBufferTests: XCTestCase {
    func testEvictionKeepsTheKeyframeJustBeforeTheRequestedWindow() throws {
        let buffer = ClipBuffer()
        buffer.window = 2.5
        for frame in 0...20 {
            buffer.append(try videoSample(at: CMTime(value: Int64(frame), timescale: 4),
                                          keyframe: frame.isMultiple(of: 4)))
        }

        let clip = try XCTUnwrap(buffer.trailing(2.5))
        XCTAssertEqual(clip.start.seconds, 2)
        XCTAssertTrue(ClipBuffer.isKeyframe(try XCTUnwrap(clip.samples.first)))
    }

    func testTrailingDurationCountsTheLastFramesPlaybackTime() throws {
        let buffer = ClipBuffer()
        let frameDuration = CMTime(value: 1, timescale: 30)
        for frame in 0..<60 {
            buffer.append(try videoSample(
                at: CMTime(value: Int64(frame), timescale: 30),
                duration: frameDuration,
                keyframe: frame.isMultiple(of: 30)
            ))
        }

        let clip = try XCTUnwrap(buffer.trailing(1))
        XCTAssertEqual(clip.start, CMTime(value: 1, timescale: 1))
        XCTAssertEqual(clip.samples.count, 30)
    }

    func testUntimedMarkerDoesNotReplaceTheLastFrame() throws {
        let buffer = ClipBuffer()
        buffer.append(try videoSample(at: .zero, keyframe: true))
        buffer.append(try videoSample(at: CMTime(value: 1, timescale: 30), keyframe: false))

        var marker: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: nil,
            formatDescription: nil,
            sampleCount: 0,
            sampleTimingEntryCount: 0,
            sampleTimingArray: nil,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &marker
        ), noErr)
        buffer.append(try XCTUnwrap(marker))

        let clip = try XCTUnwrap(buffer.trailing(1))
        XCTAssertEqual(clip.start, .zero)
        XCTAssertEqual(clip.samples.map(\.presentationTimeStamp), [.zero, CMTime(value: 1, timescale: 30)])
    }

    func testWindowChangesWhileSamplesAreAppended() throws {
        let buffer = ClipBuffer(kind: .audio)
        let samples = try (0..<1000).map {
            try videoSample(at: CMTime(value: Int64($0), timescale: 4), keyframe: true)
        }
        DispatchQueue.concurrentPerform(iterations: 2) { worker in
            if worker == 0 {
                for sample in samples { buffer.append(sample) }
            } else {
                for index in samples.indices { buffer.window = Double(index % 30 + 1) }
            }
        }

        buffer.window = 1
        let retained = buffer.snapshot()
        XCTAssertEqual(retained.count, 37)
        XCTAssertEqual(retained.first?.presentationTimeStamp, CMTime(value: 963, timescale: 4))
    }

    func testEvictionDropsExpiredGroupWhenNoNewKeyframeArrives() throws {
        let buffer = ClipBuffer()
        buffer.window = 1
        for second in 0...8 {
            buffer.append(try videoSample(at: CMTime(value: Int64(second), timescale: 1),
                                          keyframe: second == 0))
        }

        XCTAssertTrue(buffer.snapshot().isEmpty)
        XCTAssertNil(buffer.trailing(1)?.start)

        buffer.append(try videoSample(at: CMTime(value: 9, timescale: 1), keyframe: true))
        let clip = try XCTUnwrap(buffer.trailing(1))
        XCTAssertEqual(clip.start.seconds, 9)
    }

    func testEvictionStartsAtNextKeyframeAfterAnExpiredGroup() throws {
        let buffer = ClipBuffer()
        buffer.window = 10
        for second in 0...5 {
            buffer.append(try videoSample(at: CMTime(value: Int64(second), timescale: 1),
                                          keyframe: second == 0 || second == 4))
        }

        buffer.window = 1
        XCTAssertEqual(buffer.snapshot().map { $0.presentationTimeStamp.seconds }, [4, 5])
    }
}

func videoSample(at time: CMTime, duration: CMTime = .invalid, keyframe: Bool) throws -> CMSampleBuffer {
    var timing = CMSampleTimingInfo(duration: duration, presentationTimeStamp: time, decodeTimeStamp: .invalid)
    var result: CMSampleBuffer?
    let status = CMSampleBufferCreateReady(
        allocator: kCFAllocatorDefault,
        dataBuffer: nil,
        formatDescription: nil,
        sampleCount: 1,
        sampleTimingEntryCount: 1,
        sampleTimingArray: &timing,
        sampleSizeEntryCount: 0,
        sampleSizeArray: nil,
        sampleBufferOut: &result
    )
    XCTAssertEqual(status, noErr)
    let sample = try XCTUnwrap(result)
    if !keyframe {
        let attachments = try XCTUnwrap(CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true))
        let first = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
        CFDictionarySetValue(
            first,
            Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
            Unmanaged.passUnretained(kCFBooleanTrue).toOpaque()
        )
    }
    return sample
}
