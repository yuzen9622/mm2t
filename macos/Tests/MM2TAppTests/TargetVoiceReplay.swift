import Foundation
import AVFAudio
import Testing
@testable import MM2TCore
import MM2TSystem
import MM2TDiarization

/// Local experiment, disabled unless an isolated replay directory is supplied.
struct TargetVoiceReplay {
    struct Row: Decodable { let id: String; let enrollment: String? }
    struct Streams: Decodable { let id: String; let windows: [Window] }
    struct Window: Decodable { let offset: Double, start: Double, end: Double; let owner: Int?; let paths: [String]; let exclude: [Double]? }
    struct Letter { let c: Character; let time: Double; let index: Int }
    struct Assessment: Codable { let word: TimedWord; let owner: Bool }
    func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T { try JSONDecoder().decode(type, from: Data(contentsOf: url)) }

    func letters(_ words: [TimedWord], offset: Double = 0) -> [Letter] {
        var result = [Letter]()
        for (i, word) in words.enumerated() {
            let text = TraditionalChinese.convert(word.text).lowercased().filter { $0.isLetter || $0.isNumber }
            for (j,c) in text.enumerated() {
                result.append(Letter(c: c, time: offset + word.range.start + word.range.duration * (Double(j)+0.5) / Double(text.count), index:i))
            }
        }
        return result
    }

    // Require agreement of neighbouring characters as well as time. Similar volume,
    // temporal overlap, or absence from the target transcript alone is not a match.
    func support(_ source: [Letter], _ hypothesis: [Letter]) -> Set<Int> {
        var hits = Set<Int>()
        for i in source.indices {
            for j in hypothesis.indices where hypothesis[j].c == source[i].c && abs(hypothesis[j].time-source[i].time) <= 1.5 {
                var n = 0
                while i+n < source.count, j+n < hypothesis.count, source[i+n].c == hypothesis[j+n].c,
                      abs(source[i+n].time-hypothesis[j+n].time) <= 1.5 { n += 1 }
                if n >= 2 { hits.formUnion(i..<i+n) }
            }
        }
        return hits
    }

    func assessments(_ w: Window, words all: [TimedWord]) throws -> [Assessment] {
        guard let owner = w.owner else { return [] }
        let words = all.filter { let center = ($0.range.start+$0.range.end)/2; return center >= w.start && center < w.end }
        let chars = letters(words)
        let votes = try w.paths.map { p -> Set<Int> in
            let url = URL(fileURLWithPath:p).deletingPathExtension().appendingPathExtension("words.json")
            return support(chars, letters(try read([TimedWord].self,url), offset:w.offset))
        }
        var result = [Assessment](), start = 0
        for i in words.indices {
            let punctuated = words[i].text.last.map { "。？！.!?".contains($0) } ?? false
            guard punctuated || i+1 == words.count || words[i+1].range.start-words[i].range.end > 0.8 else { continue }
            let indexes = chars.indices.filter { start...i ~= chars[$0].index }
            func decide(_ subset: [Int]) -> Bool? {
                guard !subset.isEmpty else { return nil }
                let a=subset.filter(votes[owner].contains).count, b=subset.filter(votes[1-owner].contains).count
                if a >= 2 && a*3 >= subset.count*2 && b == 0 { return true }
                if b >= 2 && b*3 >= subset.count*2 && a == 0 { return false }
                return nil
            }
            if let decision = decide(indexes) {
                result += words[start...i].map { Assessment(word:$0,owner:decision) }
            } else {
                for k in start...i {
                    let idx = indexes.filter { chars[$0].index==k }; guard !idx.isEmpty else { continue }
                    if idx.allSatisfy(votes[owner].contains), idx.allSatisfy({ !votes[1-owner].contains($0) }) { result.append(.init(word:words[k],owner:true)) }
                    else if idx.allSatisfy(votes[1-owner].contains), idx.allSatisfy({ !votes[owner].contains($0) }) { result.append(.init(word:words[k],owner:false)) }
                }
            }
            start = i+1
        }
        // A same-meeting enrollment excerpt is not independent evidence for assigning its own words.
        return result.filter { vote in
            guard let span = w.exclude, span.count == 2 else { return true }
            return vote.word.range.end < span[0] || vote.word.range.start > span[1]
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["EXTRACTION_BASELINE"] != nil))
    func baseline() async throws {
        let env=ProcessInfo.processInfo.environment, out=URL(fileURLWithPath:env["EXTRACTION_BASELINE"]!), source=URL(fileURLWithPath:env["SOURCE_FIXTURES"]!)
        // Never reprocess a live library. The opt-in fixture builder creates the marker.
        try #require(FileManager.default.fileExists(atPath:out.appending(path:".target-voice-fixture").path))
        let rows=try read([Row].self,source.appending(path:"controlled.json"));let models=DiarizationModels(directory:URL(fileURLWithPath:env["HOLDOUT_MODELS"]!));let emb=VoiceprintEmbedder(models:models);let model=NemotronDiarizer(models:models,embedder:emb)
        let lib=MeetingLibrary(root:out);let store=try VoiceprintStore(fileURL:out.appending(path:"evaluation-prints.json"))
        let pipe=MeetingProcessingPipeline(library:lib,voiceprints:store,diarizer:model,embedder:emb,transcription:TranscriptionChain([]),llm:nil,thresholds:.eres2NetV2,vocabulary:[],micCleaner:EchoRemover())
        for row in rows {
            let url=source.appending(path:try #require(row.enrollment));let audio=try AVAudioFile(forReading:url);let seconds=Double(audio.length)/audio.processingFormat.sampleRate
            let k=ClusterID("owner");let v=try await emb.voiceprints(track:url,segments:[.init(cluster:k,range:.init(start:0,end:min(8,seconds)))],includingBrief:true);try await store.enrollUser(name:"Enrolled",embeddings:try #require(v.kept[k] ?? v.brief[k]))
            let result=try await pipe.reseparateSpeakers(MeetingID(try #require(UUID(uuidString:row.id))));guard case .local=result.attribution else { Issue.record("no local result");continue }
        }
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["EXTRACT_ASSIGN"] != nil))
    func attribute() async throws {
        let env=ProcessInfo.processInfo.environment;let root=URL(fileURLWithPath:env["EXTRACT_ASSIGN"]!);let dir=URL(fileURLWithPath:env["MEETINGS_FOR_ASSIGN"]!)
        let lib=MeetingLibrary(root:dir), rows=try read([Streams].self,root.appending(path:"streams.json"));var proposals=[String:[Assessment]]()
        for row in rows {
            let id=try #require(UUID(uuidString:env["REAL_MEETING_ID"] ?? row.id));let m=try await lib.meeting(MeetingID(id));let words=try #require(m.transcription?.me.words)
            proposals[row.id]=try row.windows.flatMap { try assessments($0,words:words) }
        }
        try JSONEncoder().encode(proposals).write(to:root.appending(path:"proposals.json"),options:.atomic)
    }
    struct DeleteCase: Decodable { let id: String; let speakers: [String] }
    struct DeleteCheck: Codable { let id: String; let speaker: String; let exact: Bool; let remoteUnchanged: Bool; let expected: Int; let removed: Int }
    @Test(.enabled(if: ProcessInfo.processInfo.environment["VERIFY_EXTRACT_DELETE"] != nil))
    func deleteInIndependentCopies() async throws {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["VERIFY_EXTRACT_DELETE"]!)
        let cases = try read([DeleteCase].self,root.appending(path:"delete-cases.json")); var checks = [DeleteCheck]()
        let source = MeetingLibrary(root:root)
        for row in cases {
            let id = MeetingID(try #require(UUID(uuidString:row.id)))
            let original = try await source.meeting(id)
            for name in row.speakers {
                let folder=root.appending(path:"delete-verification/"+row.id+"/"+name)
                let lib=MeetingLibrary(root:folder); try await lib.save(original)
                let speaker=SpeakerID(name), words=Set(original.utterances.filter{$0.speaker==speaker}.flatMap(\.words))
                let editor=SpeakerEditing(library:lib,voiceprints:try VoiceprintStore(fileURL:folder.appending(path:"unused-prints.json")))
                _ = try await editor.delete(speaker,in:id);let edited=try await lib.meeting(id)
                let before=original.transcription!.me.words, after=edited.transcription!.me.words
                let exact=before.filter{!words.contains($0)}==after && edited.utterances==original.utterances.filter{$0.speaker != speaker} && !edited.speakers.contains{$0.id==speaker}
                checks.append(.init(id:row.id,speaker:name,exact:exact,remoteUnchanged:edited.transcription?.remote==original.transcription?.remote,expected:words.count,removed:before.count-after.count))
            }
        }
        try JSONEncoder().encode(checks).write(to:root.appending(path:"delete-outcomes.json"),options:.atomic)
        #expect(checks.allSatisfy{$0.exact && $0.remoteUnchanged})
    }

}
