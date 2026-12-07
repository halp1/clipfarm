import AVFoundation
import CoreMedia
import Foundation

/// Holds the last stretch of encoded samples and drops whatever falls off the back.
///
/// Video samples are already compressed when they arrive here, so a few minutes costs
/// a few hundred megabytes rather than the hundreds of gigabytes raw frames would.
/// Audio arrives as PCM and gets compressed when a clip is written.
final class ClipBuffer {
    private var samples: [CMSampleBuffer] = []
    private let lock = NSLock()
    private var retainedDuration: Double = 30

    /// Kept beyond the clip length so the trim always has a keyframe to start from and
    /// a little room for samples that arrive out of order.
    private var slack: Double { kind == .audio ? 8 : 3 }

    /// How many seconds to keep. Set from the clip duration preference.
    ///
    /// Video keeps a little extra so a trim can reach back to a keyframe. Audio keeps
    /// more still, since the clip starts at whatever keyframe precedes the requested
    /// time and the audio has to cover from there.
    var window: Double {
        get { lock.withLock { retainedDuration } }
        set {
            lock.withLock {
                retainedDuration = newValue
                trimLocked()
            }
        }
    }

    /// Audio samples are all independently decodable, so a trim can cut anywhere. Video
    /// has to keep the keyframe that the following frames depend on.
    enum Kind {
        case video
        case audio
    }

    let kind: Kind

    init(kind: Kind = .video) {
        self.kind = kind
    }

    func append(_ sample: CMSampleBuffer) {
        // Marker buffers contain no media and cannot be used as timeline anchors.
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
        guard CMSampleBufferGetNumSamples(sample) > 0, timestamp.isNumeric else { return }

        lock.withLock {
            if let previous = samples.last {
                // Each capture source arrives in presentation order. A stalled clock
                // must not keep accepting samples while the eviction cutoff stands still.
                guard timestamp > CMSampleBufferGetPresentationTimeStamp(previous) else { return }
                if kind == .video,
                   !CMFormatDescriptionEqual(previous.formatDescription, otherFormatDescription: sample.formatDescription) {
                    // A passthrough clip can only use one encoder format.
                    samples.removeAll()
                }
            }
            samples.append(sample)
            trimLocked()
        }
    }

    /// Drops everything older than the window, stopping at a keyframe so the remaining
    /// samples can still be decoded.
    private func trimLocked() {
        guard let newest = samples.last else { return }
        let newestTime = CMSampleBufferGetPresentationTimeStamp(newest)
        let cutoff = CMTimeSubtract(newestTime, CMTime(seconds: retainedDuration + slack, preferredTimescale: 600))

        // The slack covers a normal GOP. If its keyframe has aged out, dependent
        // frames must go with it, even if we have to wait for the next keyframe.
        let firstKeepable = samples.firstIndex { sample in
            CMSampleBufferGetPresentationTimeStamp(sample) >= cutoff
                && (kind == .audio || ClipBuffer.isKeyframe(sample))
        } ?? samples.count
        if firstKeepable > 0 { samples.removeFirst(firstKeepable) }
    }

    /// Everything currently held, oldest first.
    func snapshot() -> [CMSampleBuffer] {
        lock.withLock { samples }
    }

    /// The samples covering the last `duration` seconds, starting at a keyframe.
    ///
    /// Falls back to the oldest keyframe when the requested start predates the buffer.
    func trailing(_ duration: Double, endingAt saveTime: CMTime? = nil)
        -> (samples: [CMSampleBuffer], start: CMTime, end: CMTime)? {
        lock.withLock {
            guard let newestIndex = samples.lastIndex(where: { sample in
                guard let saveTime else { return true }
                return CMSampleBufferGetPresentationTimeStamp(sample) <= saveTime
            }) else { return nil }
            let recorded = samples[...newestIndex]
            let lastFrameEnd = Self.endTime(of: samples[newestIndex])
            let requested = CMTime(seconds: duration, preferredTimescale: 600)
            // A static display can stop producing frames. Hold the final frame
            // through the save time, bounded so a long idle cannot balloon the clip.
            let end = saveTime.map { max(lastFrameEnd, min($0, lastFrameEnd + requested)) } ?? lastFrameEnd
            let target = end - requested

            var startIndex = 0
            var found = false
            for (index, sample) in recorded.enumerated() {
                let time = CMSampleBufferGetPresentationTimeStamp(sample)
                guard ClipBuffer.isKeyframe(sample) else { continue }
                if time <= target {
                    startIndex = index
                    found = true
                } else if !found {
                    // The clip is longer than what has been recorded, so start at the
                    // first keyframe available.
                    startIndex = index
                    found = true
                    break
                } else {
                    break
                }
            }
            guard found else { return nil }
            let slice = Array(recorded[startIndex...])
            guard let first = slice.first else { return nil }
            return (slice, CMSampleBufferGetPresentationTimeStamp(first), end)
        }
    }

    /// Samples that overlap the video interval, including packets that straddle an edge.
    func samples(from start: CMTime, until end: CMTime) -> [CMSampleBuffer] {
        lock.withLock {
            samples.filter { sample in
                CMSampleBufferGetPresentationTimeStamp(sample) < end && Self.endTime(of: sample) > start
            }
        }
    }

    func removeAll() {
        lock.withLock {
            samples.removeAll()
        }
    }

    var isEmpty: Bool { lock.withLock { samples.isEmpty } }

    /// Seconds between the oldest and newest sample held.
    var span: Double {
        lock.withLock {
            guard let first = samples.first, let last = samples.last else { return 0 }
            let start = CMSampleBufferGetPresentationTimeStamp(first)
            let end = CMSampleBufferGetPresentationTimeStamp(last)
            return CMTimeSubtract(end, start).seconds
        }
    }

    static func endTime(of sample: CMSampleBuffer) -> CMTime {
        let start = CMSampleBufferGetPresentationTimeStamp(sample)
        let duration = CMSampleBufferGetDuration(sample)
        return duration.isNumeric && duration > .zero ? CMTimeAdd(start, duration) : start
    }

    static func isKeyframe(_ sample: CMSampleBuffer) -> Bool {
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false)
                as? [[CFString: Any]],
              let first = attachments.first
        else { return true }
        // A sample is a keyframe unless it is explicitly marked as depending on others.
        if let notSync = first[kCMSampleAttachmentKey_NotSync] as? Bool {
            return !notSync
        }
        return true
    }
}
