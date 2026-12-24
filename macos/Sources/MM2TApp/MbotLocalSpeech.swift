import Foundation
import MM2TCore
import MM2TProviders
import MM2TDiarization
import Observation

@MainActor @Observable public final class MbotIdentities {
    public struct Profile: Sendable {
        public let name: String
        public let appearance: SpeakerAppearance
    }
    private var profiles: [String: Profile] = [:]
    private var order: [String] = []

    public func profile(meeting: String, speaker: String?) -> Profile? {
        guard let speaker, speaker != SpeakerID.sharedAudioWireID else { return nil }
        return profiles[meeting.lowercased() + ":" + speaker]
    }

    func remember(_ person: Person, meeting: String, speaker: String) {
        guard speaker != SpeakerID.sharedAudioWireID else { return }
        let key = meeting.lowercased() + ":" + speaker
        guard profiles[key] == nil else { return }
        if order.count >= 256 { profiles.removeValue(forKey: order.removeFirst()) }
        profiles[key] = Profile(name: person.name, appearance: SpeakerAppearance(person))
        order.append(key)
    }

    func clear() { profiles.removeAll(); order.removeAll() }
}


@MainActor final class MbotLocalSpeech {
    struct Frame: Decodable { let stream: String; let pcm: Data; let speakerId: String? }
    private var connection: Task<Void, Never>?
    private var current: String?
    private let identities: MbotIdentities
    private let setup: PipelineSetup
    private var matching: [String: Task<Void, Never>] = [:]
    private let service: CollabService
    private let provider: () -> (any StreamingTranscriptionProvider)?

    init(service: CollabService, identities: MbotIdentities, setup: PipelineSetup, provider: @escaping () -> (any StreamingTranscriptionProvider)?) {
        self.identities = identities
        self.setup = setup
        self.service = service
        self.provider = provider
    }

    func connect(owner: String?) {
        guard current != owner else { return }
        connection?.cancel()
        matching.values.forEach { $0.cancel() }
        matching.removeAll()
        identities.clear()
        current = owner
        guard let owner else { connection = nil; return }
        connection = Task { [weak self, service] in
            while !Task.isCancelled {
                do {
                    let socket = try await service.mbotSocket(owner: owner, channel: "listen", voices: self?.setup.catalog.localSpeakerModels() != nil)
                    defer { socket.cancel(with: .goingAway, reason: nil) }
                    socket.resume()
                    try await withTaskCancellationHandler {
                        var streams: [String: Input] = [:]
                        defer { for input in streams.values { input.stop() } }
                        while !Task.isCancelled {
                            let message = try await socket.receive()
                            guard case .string(let json) = message, self?.current == owner else { return }
                            let frame = try JSONDecoder().decode(Frame.self, from: Data(json.utf8))
                            if let id = frame.speakerId {
                                self?.identify(frame, speaker: id, owner: owner, socket: socket)
                                continue
                            }
                            if streams[frame.stream] == nil, let provider = self?.provider() {
                                streams[frame.stream] = Input(socket: socket, stream: frame.stream, provider: provider)
                            }
                            let id = frame.stream
                            if let input = streams[id], !input.send(frame.pcm, expired: {
                                streams.removeValue(forKey: id)?.stop()
                            }) {
                                streams[id] = nil
                                let data = try JSONEncoder().encode(Unavailable(stream: id))
                                try await socket.send(.string(String(decoding: data, as: UTF8.self)))
                            }
                        }
                    } onCancel: { socket.cancel(with: .goingAway, reason: nil) }
                } catch { try? await Task.sleep(for: .seconds(3)) }
            }
        }
    }

    func identify(_ frame: Frame, speaker: String, owner: String, socket: URLSessionWebSocketTask) {
        let key = frame.stream + ":" + speaker
        guard speaker != SpeakerID.sharedAudioWireID, frame.pcm.count == 384000, matching.count < 4,
              matching[key] == nil, identities.profile(meeting: frame.stream, speaker: speaker) == nil,
              let model = setup.catalog.localSpeakerModels()?.embedder as? VoiceprintEmbedder else { return }
        matching[key] = Task { [weak self, setup] in
            defer { if !Task.isCancelled { self?.matching.removeValue(forKey: key) } }
            guard let vectors = try? await model.participantVoice(Self.samples(frame.pcm)),
                  case .autoName(let id, _) = await setup.voiceprints.matchParticipant(vectors, thresholds: setup.catalog.thresholds),
                  let person = await setup.voiceprints.person(id), !Task.isCancelled, self?.current == owner else { return }
            self?.identities.remember(person, meeting: frame.stream, speaker: speaker)
            // Only the owner match goes back on the socket that delivered this sample.
            // Names, comparison scores and voiceprint vectors stay on this Mac.
            if person.isUser == true, let result = try? JSONEncoder().encode(["stream": frame.stream, "selfSpeaker": speaker]) {
                try? await socket.send(.string(String(decoding: result, as: UTF8.self)))
            }
        }
    }

    static func samples(_ pcm: Data) -> [Float] {
        pcm.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count - 1, by: 2).map {
                Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: Int16.self))) / 32768
            }
        }
    }

    struct Unavailable: Encodable {
        let stream: String
        let unavailable = true
    }

    @MainActor final class Input {
        private let frames = AsyncStream<Data>.makeStream(bufferingPolicy: .bufferingNewest(32))
        private var job: Task<Void, Never>?
        private var timeout: Task<Void, Never>?
        private var reader: Task<Void, Error>?

        init(socket: URLSessionWebSocketTask, stream: String, provider: any StreamingTranscriptionProvider) {
            job = Task { [weak self, frames] in
                do {
                    let session = try await provider.open(.init(languageCode: nil, hints: ["Mbot"], sampleRate: 16_000))
                    guard !Task.isCancelled else {
                        await session.discard()
                        await provider.stop(retainingLeaseFor: nil)
                        return
                    }
                    let reader = Task {
                        for try await event in session.events {
                            let text: String
                            switch event {
                            case .partial: continue
                            case .final(let value): text = value
                            case .timed(let final, _): text = final.map(\.text).joined()
                            }
                            guard !Task.isCancelled else { return }
                            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { continue }
                            let json = try JSONEncoder().encode(["stream": stream, "text": TraditionalChinese.convert(text)])
                            try await socket.send(.string(String(decoding: json, as: UTF8.self)))
                        }
                    }
                    self?.reader = reader
                    do {
                        for await data in frames.stream {
                            try Task.checkCancellation()
                            try await session.send(MbotLocalSpeech.samples(data))
                        }
                    } catch { reader.cancel() }
                    reader.cancel()
                    await session.discard()
                } catch { /* Recording continues when the local model is unavailable. */ }
                await provider.stop(retainingLeaseFor: nil)
            }
        }
        // Dropping even one batch invalidates the activity-to-text association.
        func send(_ data: Data, expired: @escaping @MainActor () -> Void) -> Bool {
            guard case .enqueued = frames.continuation.yield(data) else {
                stop()
                return false
            }
            timeout?.cancel()
            timeout = Task {
                try? await Task.sleep(for: .seconds(4))
                if !Task.isCancelled { expired() }
            }
            return true
        }
        func stop() {
            timeout?.cancel()
            reader?.cancel()
            job?.cancel()
            frames.continuation.finish()
        }
    }
}
