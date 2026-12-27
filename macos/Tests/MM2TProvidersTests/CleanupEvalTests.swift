import Foundation
@testable import MM2TCore
import Testing
@testable import MM2TProviders

/// Scores the cleaned transcript on `Evaluation/cleanup/cases.json` with a real OpenAI-compatible
/// model: ASR mishearings that only the meeting's topic resolves, look-alike words that are
/// already right, numbers and names to keep, and fillers to drop. Each case runs with the
/// processing chunk size and with recording checkpoints' small chunks. `MM2T_CLEAN_EVAL` names
/// the JSONL report; `MM2T_CLEAN_EVAL_KEY`, `_MODEL` and `_URL` (OpenRouter by default) the model.
@Suite(.serialized) struct CleanupEvalTests {
    struct Case: Decodable {
        let id: String
        let domain: String
        let lines: [[String]]
        let fixes: [[String]]
        let keep: [String]
        let fillers: [String]
        /// Real start and end seconds per line; synthetic cases leave a pause between lines.
        let times: [[Double]]?
    }

    static let environment = ProcessInfo.processInfo.environment
    static let report = environment["MM2T_CLEAN_EVAL"]

    @Test(.enabled(if: report != nil && environment["MM2T_CLEAN_EVAL_KEY"] != nil && environment["MM2T_CLEAN_EVAL_MODEL"] != nil))
    func scoresCleanupOnASRMishearings() async throws {
        let fixture = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../Evaluation/cleanup/cases.json")
        let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: fixture))
        let only = ProcessInfo.processInfo.environment["MM2T_CLEAN_EVAL_CASES"].map { Set($0.split(separator: ",").map(String.init)) }
        // A fresh provider per run, so one configuration's response cache cannot answer another's.
        func provider(limits: OpenAICompatibleLLM.Limits = .init()) -> OpenAICompatibleLLM {
            OpenAICompatibleLLM(
                baseURL: URL(string: Self.environment["MM2T_CLEAN_EVAL_URL"] ?? "https://openrouter.ai/api/v1")!,
                apiKey: Secret(Self.environment["MM2T_CLEAN_EVAL_KEY"]!), model: Self.environment["MM2T_CLEAN_EVAL_MODEL"]!, limits: limits)
        }
        let output = FileHandle(forWritingAtPath: Self.report!) ?? {
            FileManager.default.createFile(atPath: Self.report!, contents: nil)
            return FileHandle(forWritingAtPath: Self.report!)!
        }()
        output.seekToEndOfFile()
        var totals = (fixed: 0, fixes: 0, kept: 0, keeps: 0, dropped: 0, fillers: 0, covered: 0, lines: 0)
        for item in cases where only?.contains(item.id) ?? true {
            let utterances = item.lines.enumerated().map { index, line in
                LLMUtterance(id: UtteranceID("u\(index + 1)"), speaker: SpeakerID(line[0]),
                             range: item.times.map { TimeRange(start: $0[index][0], end: $0[index][1]) } ?? TimeRange(start: Double(index * 9), end: Double(index * 9 + 8)), text: line[1], isHighlighted: false)
            }
            var transcript = LLMTranscript(utterances: utterances)
            transcript.outputLanguage = .traditionalChinese
            // "whole" sends the meeting in one request, to compare against chunked cleanup.
            let modes = Self.environment["MM2T_CLEAN_EVAL_MODES"]?.split(separator: ",").map(String.init) ?? ["processing", "recording"]
            for chunk in modes {
                let llm = switch chunk {
                case "recording": provider().forRecording()
                case "whole": provider(limits: .init(cleanChunkCharacters: 1_000_000))
                default: provider()
                }
                let started = Date()
                let cleaned = try await llm.cleanTranscript(transcript)
                let seconds = Date().timeIntervalSince(started)
                let text = cleaned.paragraphs.map(\.text).joined(separator: "\n")
                let flat = Self.flat(text)
                // A fix's right side may list accepted spellings separated by "|".
                let fixed = item.fixes.filter { fix in
                    fix[1].split(separator: "|").contains { flat.contains(Self.flat(String($0))) } && !flat.contains(Self.flat(fix[0]))
                }
                let kept = item.keep.filter { $0.split(separator: "|").contains { flat.contains(Self.flat(String($0))) } }
                let dropped = item.fillers.filter { !text.contains($0) }
                let cited = Set(cleaned.paragraphs.flatMap(\.sources))
                let covered = utterances.filter { cited.contains($0.id) }
                totals.fixed += fixed.count; totals.fixes += item.fixes.count
                totals.kept += kept.count; totals.keeps += item.keep.count
                totals.dropped += dropped.count; totals.fillers += item.fillers.count
                totals.covered += covered.count; totals.lines += utterances.count
                // The brief the cleanup would see, recorded to explain a miss or an over-correction.
                let raw: String
                do {
                    raw = try await provider().generate(system: LLMPrompts.cleanSystem, input: LLMPrompts.briefRequest(utterances, glossary: []),
                                                        schema: LLMPrompts.briefSchema)
                } catch { raw = "error: \(error)" }
                let row: [String: Any] = [
                    "brief": raw,
                    "case": item.id, "chunk": chunk, "seconds": (seconds * 10).rounded() / 10,
                    "fixed": "\(fixed.count)/\(item.fixes.count)", "kept": "\(kept.count)/\(item.keep.count)",
                    "fillersDropped": "\(dropped.count)/\(item.fillers.count)", "covered": "\(covered.count)/\(utterances.count)",
                    "missedFixes": item.fixes.filter { fixed.map { $0[0] }.contains($0[0]) == false }.map { $0.joined(separator: "→") },
                    "lostKeeps": item.keep.filter { !kept.contains($0) },
                    "paragraphs": cleaned.paragraphs.map { "\($0.speaker.rawValue) \($0.sources.map(\.rawValue).joined(separator: ",")): \($0.text)" },
                ]
                let data = try JSONSerialization.data(withJSONObject: row, options: [.sortedKeys, .withoutEscapingSlashes])
                output.write(data + Data("\n".utf8))
                print(String(decoding: data, as: UTF8.self))
            }
        }
        print("TOTAL fixed \(totals.fixed)/\(totals.fixes) kept \(totals.kept)/\(totals.keeps) fillers \(totals.dropped)/\(totals.fillers) covered \(totals.covered)/\(totals.lines)")
    }

    static func flat(_ text: String) -> String {
        text.lowercased().filter { !$0.isWhitespace }
    }
}
