import AudioToolbox
import Foundation
import MM2TCore

/// Decode in bounded chunks to the same aligned PCM tracks as a live recording.
public enum RecordingImport {
    public static func decode(_ source: URL, in directory: URL) throws -> Recording {
        var opened: ExtAudioFileRef?
        try check(ExtAudioFileOpenURL(source as CFURL, &opened), "open recording")
        guard let file = opened else { throw CocoaError(.fileReadCorruptFile) }
        defer { ExtAudioFileDispose(file) }

        let rate = 16_000
        var format = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        try check(ExtAudioFileSetProperty(file, kExtAudioFileProperty_ClientDataFormat,
                  UInt32(MemoryLayout.size(ofValue: format)), &format), "set recording format")

        let mic = try WAVWriter(url: directory.appending(path: "mic.wav"), sampleRate: rate)
        let remote = try WAVWriter(url: directory.appending(path: "remote.wav"), sampleRate: rate)
        var samples = [Int16](repeating: 0, count: rate)
        while true {
            var count = UInt32(samples.count)
            try samples.withUnsafeMutableBytes { bytes in
                var buffers = AudioBufferList(mNumberBuffers: 1, mBuffers: AudioBuffer(mNumberChannels: 1,
                    mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress))
                try check(ExtAudioFileRead(file, &count, &buffers), "read recording")
            }
            guard count > 0 else { break }
            guard remote.framesAppended + Int(count) <= (Int(UInt32.max) - 36) / 2 else {
                throw CocoaError(.fileReadTooLarge)
            }
            remote.appendPCM(count == samples.count ? samples : Array(samples.prefix(Int(count))))
            mic.appendSilence(frames: Int(count))
            try remote.flush()
            try mic.flush()
        }
        try remote.close()
        try mic.close()
        guard remote.framesWritten > 0 else { throw CocoaError(.fileReadCorruptFile) }
        let metadata = MeetingMetadata(title: source.deletingPathExtension().lastPathComponent,
                                      startedAt: Date(), duration: Double(remote.framesWritten) / Double(rate))
        return Recording(micTrack: mic.url, remoteTrack: remote.url, highlights: [], metadata: metadata)
    }
}
