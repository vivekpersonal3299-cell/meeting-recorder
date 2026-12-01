import AVFoundation
import ScreenCaptureKit

/// Records one window plus its app's audio and (optionally) the mic into a crash-tolerant .mov.
/// Track order: video, meeting audio, mic.
final class Recorder: NSObject, SCStreamOutput, SCStreamDelegate {
    private let q = DispatchQueue(label: "recorder")
    private var stream: SCStream?
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let sys: AVAssetWriterInput
    private let mic: AVAssetWriterInput
    private let useMic: Bool, audioOnly: Bool
    private let levelLock = NSLock()
    private var peaks: [Float] = [0, 0]
    private var started = false, stopping = false
    private var conv: AVAudioConverter?
    private let micFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48000, channels: 1, interleaved: true)!
    private var muted = false
    private var micEnd = CMTime.invalid   // end of mic audio written so far
    var onStop: ((Error?) -> Void)?
    private(set) var counts = [0, 0, 0]

    init(url: URL, useMic: Bool, audioOnly: Bool = false) throws {
        self.audioOnly = audioOnly
        self.useMic = useMic
        writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 1920, AVVideoHeightKey: 1080,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 2_500_000, AVVideoMaxKeyFrameIntervalDurationKey: 4]])
        func aac(_ ch: Int) -> AVAssetWriterInput {
            AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48000, AVNumberOfChannelsKey: ch, AVEncoderBitRateKey: 64000 * ch])
        }
        sys = aac(2); mic = aac(1)
        super.init()
        for i in (audioOnly ? [] : [video]) + [sys] + (useMic ? [mic] : []) { i.expectsMediaDataInRealTime = true; writer.add(i) }
    }

    func start(window: SCWindow) async throws {
        let c = SCStreamConfiguration()
        c.width = 1920; c.height = 1080; c.scalesToFit = true; c.preservesAspectRatio = true
        c.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.capturesAudio = true; c.sampleRate = 48000; c.channelCount = 2
        c.captureMicrophone = useMic
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        let s = SCStream(filter: SCContentFilter(desktopIndependentWindow: window), configuration: c, delegate: self)
        try s.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        try s.addStreamOutput(self, type: .audio, sampleHandlerQueue: q)
        if useMic { try s.addStreamOutput(self, type: .microphone, sampleHandlerQueue: q) }
        stream = s
        do { try await s.startCapture() } catch { writer.cancelWriting(); throw error }
    }

    /// Peaks (meeting, mic) since the last call, 0...1.
    func takeLevels() -> [Float] { levelLock.lock(); defer { levelLock.unlock() }; let p = peaks; peaks = [0, 0]; return p }
    private func note(_ b: CMSampleBuffer, _ i: Int) {
        guard let d = b.formatDescription else { return }
        let f = AVAudioFormat(cmAudioFormatDescription: d)
        guard let p = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(b.numSamples)) else { return }
        p.frameLength = p.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(b, at: 0, frameCount: Int32(b.numSamples), into: p.mutableAudioBufferList) == noErr else { return }
        var m: Float = 0
        if let c = p.floatChannelData?[0] { for k in 0..<Int(p.frameLength) { m = max(m, abs(c[k * p.stride])) } }
        else if let c = p.int16ChannelData?[0] { for k in 0..<Int(p.frameLength) { m = max(m, abs(Float(c[k * p.stride])) / 32768) } }
        levelLock.lock(); peaks[i] = max(peaks[i], m); levelLock.unlock()
    }
    func setMuted(_ m: Bool) { q.async { self.muted = m } }

    func stream(_ s: SCStream, didOutputSampleBuffer b: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !stopping, b.isValid, writer.status == .writing else { return }
        if type == .screen {
            guard let a = (CMSampleBufferGetSampleAttachmentsArray(b, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
                  let r = a[.status] as? Int, r == SCFrameStatus.complete.rawValue else { return }
        }
        // Start on the first complete video frame so all tracks share a real beginning.
        if !started {
            guard type == .screen else { return }
            writer.startSession(atSourceTime: b.presentationTimeStamp); started = true; micEnd = b.presentationTimeStamp
        }
        switch type {
        case .screen: if !audioOnly { put(b, video, 0) }
        case .audio: note(b, 0); put(b, sys, 1)
        case .microphone:
            // Muted audio is written as silence, never skipped: gaps in the track would shift all later speech earlier.
            if !muted { note(b, 1) }
            if let out = normalise(b) {
                if muted { memset(out.int16ChannelData![0], 0, Int(out.frameLength) * 2) }
                writeMic(out, at: b.presentationTimeStamp)
            }
        @unknown default: break
        }
    }
    private func writeMic(_ out: AVAudioPCMBuffer, at t: CMTime) {
        var gap = Int(CMTimeSubtract(t, micEnd).seconds * 48000)
        while gap > 2400 {   // fill anything missing over 50 ms
            let n = min(gap, 48000)
            let z = AVAudioPCMBuffer(pcmFormat: micFmt, frameCapacity: AVAudioFrameCount(n))!
            z.frameLength = AVAudioFrameCount(n); memset(z.int16ChannelData![0], 0, n * 2)
            guard appendMic(z) else { return }   // retried with the next buffer
            gap -= n
        }
        _ = appendMic(out)
    }
    private func appendMic(_ p: AVAudioPCMBuffer) -> Bool {
        guard mic.isReadyForMoreMediaData, let s = wrap(p, micEnd), mic.append(s) else { return false }
        counts[2] += 1
        micEnd = CMTimeAdd(micEnd, CMTime(value: Int64(p.frameLength), timescale: 48000))
        return true
    }
    private func put(_ b: CMSampleBuffer, _ i: AVAssetWriterInput, _ n: Int) {
        if i.isReadyForMoreMediaData, i.append(b) { counts[n] += 1 }
    }

    /// Mic format can change mid-call (e.g. AirPods connect); always hand the writer one format.
    private func normalise(_ b: CMSampleBuffer) -> AVAudioPCMBuffer? {
        guard let d = b.formatDescription else { return nil }
        let f = AVAudioFormat(cmAudioFormatDescription: d)
        guard let pcm = AVAudioPCMBuffer(pcmFormat: f, frameCapacity: AVAudioFrameCount(b.numSamples)) else { return nil }
        pcm.frameLength = pcm.frameCapacity
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(b, at: 0, frameCount: Int32(b.numSamples), into: pcm.mutableAudioBufferList) == noErr else { return nil }
        if conv == nil || conv!.inputFormat != f { conv = AVAudioConverter(from: f, to: micFmt) }
        let cap = AVAudioFrameCount(Double(pcm.frameLength) * 48000 / f.sampleRate) + 512
        guard let conv, let out = AVAudioPCMBuffer(pcmFormat: micFmt, frameCapacity: cap) else { return nil }
        var fed = false
        var e: NSError?
        conv.convert(to: out, error: &e) { _, st in
            if fed { st.pointee = .noDataNow; return nil }
            fed = true; st.pointee = .haveData; return pcm
        }
        return e == nil && out.frameLength > 0 ? out : nil
    }
    private func wrap(_ out: AVAudioPCMBuffer, _ at: CMTime) -> CMSampleBuffer? {
        var t = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 48000), presentationTimeStamp: at, decodeTimeStamp: .invalid)
        var res: CMSampleBuffer?
        CMSampleBufferCreate(allocator: nil, dataBuffer: nil, dataReady: false, makeDataReadyCallback: nil, refcon: nil,
            formatDescription: micFmt.formatDescription, sampleCount: CMItemCount(out.frameLength), sampleTimingEntryCount: 1,
            sampleTimingArray: &t, sampleSizeEntryCount: 0, sampleSizeArray: nil, sampleBufferOut: &res)
        guard let res, CMSampleBufferSetDataBufferFromAudioBufferList(res, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, bufferList: out.audioBufferList) == noErr else { return nil }
        return res
    }

    func stream(_ s: SCStream, didStopWithError error: Error) { onStop?(error) }

    func stop() async throws {
        try? await stream?.stopCapture()
        let go: Bool = q.sync { if stopping { return false }; stopping = true; return true }
        guard go else { return }
        guard started else { writer.cancelWriting(); throw NSError(domain: "Recorder", code: 1, userInfo: [NSLocalizedDescriptionKey: "No video was captured"]) }
        for i in writer.inputs { i.markAsFinished() }
        await writer.finishWriting()
        if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    }
}
