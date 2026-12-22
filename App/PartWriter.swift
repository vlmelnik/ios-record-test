import AVFoundation
import AudioToolbox

func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status), userInfo: [NSLocalizedDescriptionKey: what]) }
}

/// Writes one stretch of microphone audio as AAC/ADTS (16 kHz mono), a format without a header to finish.
final class PartWriter {
    private let lock = NSLock()
    private let rate: Double
    private var file: ExtAudioFileRef?
    private var frames: Int64 = 0
    private var last: Date?
    private var peak: Float = 0
    private var status: OSStatus = noErr

    init(url: URL, input: AVAudioFormat) throws {
        rate = input.sampleRate
        var output = AudioStreamBasicDescription(
            mSampleRate: 16000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0, mBytesPerPacket: 0,
            mFramesPerPacket: 1024, mBytesPerFrame: 0, mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        var ref: ExtAudioFileRef?
        try check(ExtAudioFileCreateWithURL(url as CFURL, kAudioFileAAC_ADTSType, &output, nil,
                                            AudioFileFlags.eraseFile.rawValue, &ref), "create file")
        guard let ref else { throw NSError(domain: NSOSStatusErrorDomain, code: -1) }
        do {
            var codec = kAppleSoftwareAudioCodecManufacturer
            try check(ExtAudioFileSetProperty(ref, kExtAudioFileProperty_CodecManufacturer,
                                              UInt32(MemoryLayout<UInt32>.size), &codec), "software codec")
            var client = input.streamDescription.pointee
            try check(ExtAudioFileSetProperty(ref, kExtAudioFileProperty_ClientDataFormat,
                                              UInt32(MemoryLayout<AudioStreamBasicDescription>.size), &client), "client format")
        } catch {
            ExtAudioFileDispose(ref)
            throw error
        }
        file = ref
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        lock.lock()
        defer { lock.unlock() }
        guard let file, buffer.frameLength > 0 else { return }
        let result = ExtAudioFileWrite(file, buffer.frameLength, buffer.audioBufferList)
        if result == noErr {
            frames += Int64(buffer.frameLength)
            last = Date()
            if let samples = buffer.floatChannelData?[0] {
                for i in 0..<Int(buffer.frameLength) { peak = max(peak, abs(samples[i])) }
            }
        } else {
            status = result
        }
    }

    /// Seconds written, time of the last write and the last write error.
    var progress: (seconds: Double, last: Date?, status: OSStatus) {
        lock.lock()
        defer { lock.unlock() }
        return (Double(frames) / rate, last, status)
    }

    /// Loudest sample since the last call; 0 means iOS delivered only silence.
    func takePeak() -> Float {
        lock.lock()
        defer { lock.unlock() }
        defer { peak = 0 }
        return peak
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        if let file { ExtAudioFileDispose(file) }
        file = nil
    }
}
