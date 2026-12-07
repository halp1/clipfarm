import AVFoundation
import CoreMedia
import Foundation

/// Writes the buffered samples out as an MP4.
///
/// Video samples are already H.264, so they are appended as they are. Audio is PCM in
/// the buffer and gets compressed to AAC on the way out. Timestamps are shifted so the
/// clip starts at zero.
enum ClipExporter {
    enum ExportError: LocalizedError {
        case nothingRecorded
        case noVideoFormat
        case writerFailed(String)

        var errorDescription: String? {
            switch self {
            case .nothingRecorded:
                return "There is nothing recorded yet. Give it a few seconds and try again."
            case .noVideoFormat:
                return "The recording has not produced a usable frame yet."
            case .writerFailed(let reason):
                return reason
            }
        }
    }

    /// Builds a clip of the last `duration` seconds and returns where it was written.
    ///
    /// `outputAudio` holds what the chosen output device played and `inputAudio` holds
    /// the microphone. Whichever are present get summed into one track.
    static func export(
        duration: Double,
        videoBuffer: ClipBuffer,
        outputAudio: ClipBuffer?,
        inputAudio: ClipBuffer?,
        endingAt saveTime: CMTime? = nil,
        to url: URL
    ) async throws -> URL {
        guard let (videoSamples, startTime, endTime) = videoBuffer.trailing(duration, endingAt: saveTime),
              let firstVideo = videoSamples.first,
              let lastVideo = videoSamples.last
        else { throw ExportError.nothingRecorded }

        guard let videoFormat = firstVideo.formatDescription else {
            throw ExportError.noVideoFormat
        }

        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)

        let videoInput = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: nil,
            sourceFormatHint: videoFormat
        )
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else {
            throw ExportError.writerFailed("The clip could not be set up for writing.")
        }
        writer.add(videoInput)

        let audioSamples = mixAudio(
            from: [outputAudio, inputAudio].compactMap { $0 },
            start: startTime,
            end: endTime
        )

        var audioInput: AVAssetWriterInput?
        if !audioSamples.isEmpty {
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVNumberOfChannelsKey: Int(AudioMixdown.channelCount),
                AVSampleRateKey: AudioMixdown.sampleRate,
                AVEncoderBitRateKey: 192_000
            ]
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: settings)
            input.expectsMediaDataInRealTime = false
            if writer.canAdd(input) {
                writer.add(input)
                audioInput = input
            }
        }

        guard writer.startWriting() else {
            throw ExportError.writerFailed(
                writer.error?.localizedDescription ?? "The clip could not be written."
            )
        }
        writer.startSession(atSourceTime: .zero)

        // Both tracks have to be fed at the same time. Finishing the video track before
        // starting the audio one leaves the writer waiting on audio that never comes.
        let finalVideoDuration = endTime > ClipBuffer.endTime(of: lastVideo)
            ? endTime - CMSampleBufferGetPresentationTimeStamp(lastVideo)
            : nil
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await append(samples: videoSamples, offset: startTime, finalDuration: finalVideoDuration, to: videoInput)
            }
            if let audioInput {
                group.addTask {
                    try await append(samples: audioSamples, offset: startTime, to: audioInput)
                }
            }
            try await group.waitForAll()
        }

        await writer.finishWriting()
        if writer.status == .failed {
            throw ExportError.writerFailed(
                writer.error?.localizedDescription ?? "The clip could not be written."
            )
        }
        return url
    }

    static func mixAudio(
        from buffers: [ClipBuffer],
        start: CMTime,
        end: CMTime
    ) -> [CMSampleBuffer] {
        let sources = buffers.map { $0.samples(from: start, until: end) }.filter { !$0.isEmpty }
        return sources.isEmpty
            ? []
            : AudioMixdown.mix(sources: sources, start: start, duration: CMTimeSubtract(end, start))
    }

    /// Feeds samples to an input, rebasing each one so the clip begins at zero.
    private static func append(
        samples: [CMSampleBuffer],
        offset: CMTime,
        finalDuration: CMTime? = nil,
        to input: AVAssetWriterInput
    ) async throws {
        let queue = DispatchQueue(label: "dev.haelp.clipfarm.export")
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var index = 0
            // The writer calls this block again whenever it drains, including after the
            // last sample has gone in, so finishing has to be recorded. Resuming a
            // continuation twice traps.
            var finished = false
            input.requestMediaDataWhenReady(on: queue) {
                guard !finished else { return }
                while input.isReadyForMoreMediaData {
                    guard index < samples.count else {
                        finished = true
                        input.markAsFinished()
                        continuation.resume()
                        return
                    }
                    let sample = samples[index]
                    index += 1
                    let duration = index == samples.count ? finalDuration : nil
                    guard let shifted = retime(sample, by: offset, duration: duration) else { continue }
                    if !input.append(shifted) {
                        finished = true
                        input.markAsFinished()
                        continuation.resume(
                            throwing: ExportError.writerFailed("A frame could not be written.")
                        )
                        return
                    }
                }
            }
        }
    }

    /// Moves a sample back by `offset` so the first one lands at zero.
    private static func retime(
        _ sample: CMSampleBuffer,
        by offset: CMTime,
        duration: CMTime?
    ) -> CMSampleBuffer? {
        var count: CMItemCount = 0
        guard CMSampleBufferGetSampleTimingInfoArray(
            sample,
            entryCount: 0,
            arrayToFill: nil,
            entriesNeededOut: &count
        ) == noErr else { return nil }

        var timings = [CMSampleTimingInfo](
            repeating: CMSampleTimingInfo(),
            count: max(Int(count), 1)
        )
        guard CMSampleBufferGetSampleTimingInfoArray(
            sample,
            entryCount: count,
            arrayToFill: &timings,
            entriesNeededOut: &count
        ) == noErr else { return nil }

        if let duration, timings.count == 1, CMSampleBufferGetNumSamples(sample) == 1 {
            timings[0].duration = duration
        }
        for i in 0..<timings.count {
            if timings[i].presentationTimeStamp.isValid {
                timings[i].presentationTimeStamp = CMTimeSubtract(
                    timings[i].presentationTimeStamp,
                    offset
                )
            }
            if timings[i].decodeTimeStamp.isValid {
                timings[i].decodeTimeStamp = CMTimeSubtract(timings[i].decodeTimeStamp, offset)
            }
        }

        var output: CMSampleBuffer?
        guard CMSampleBufferCreateCopyWithNewTiming(
            allocator: kCFAllocatorDefault,
            sampleBuffer: sample,
            sampleTimingEntryCount: CMItemCount(timings.count),
            sampleTimingArray: &timings,
            sampleBufferOut: &output
        ) == noErr else { return nil }
        return output
    }

    /// A filename that sorts by date and uses the full UUID to avoid collisions.
    static func makeFilename(at date: Date = Date(), id: UUID = UUID()) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd-HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let stamp = formatter.string(from: date)
        let suffix = id.uuidString.lowercased().replacingOccurrences(of: "-", with: "")
        return "clipfarm-\(stamp)-\(suffix).mp4"
    }
}
