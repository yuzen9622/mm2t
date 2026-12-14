import Foundation
import MM2TCore
@testable import MM2TLocal
import Testing

struct CohereTranscriptionTests {
    @Test func keepsUntimedCharactersAndPunctuationWhileNormalizingTimedWords() throws {
        let data = Data(#"{"transcription":[{"text":"软件，OK。","offsets":{"from":80,"to":2400},"words":[{"text":"软","offsets":{"from":80,"to":240}},{"text":"OK","offsets":{"from":1000,"to":2400}}]}]}"#.utf8)
        let words = try CohereTranscription.decode(data, duration: 2, language: .chinese)
        #expect(words.map(\.text).joined() == "軟件，OK。")
        #expect(words.map(\.range) == [.init(start: 0.08, end: 0.24), .init(start: 1, end: 2)])
    }

    @Test func usesSegmentTimesWhenTheRuntimeCannotAlignWords() throws {
        let data = Data(#"{"transcription":[{"text":"hello world","offsets":{"from":1250,"to":3500},"words":[]}] }"#.utf8)
        #expect(try CohereTranscription.decode(data, duration: 4, language: .english) == [TimedWord("hello world", 1.25, 3.5)])
    }
}
