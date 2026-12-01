import Foundation
import MM2TProviders
import Testing

struct AssistantCLITests {
    @Test(.enabled(if: ProcessInfo.processInfo.environment["MM2T_CLI_FIXTURE"] != nil))
    func authenticatedProviderAnswers() async throws {
        let name = try #require(ProcessInfo.processInfo.environment["MM2T_CLI_FIXTURE"])
        let cli = try #require(AssistantCLI(rawValue: name))
        #expect(await cli.status() == .signedIn)
        let text = try await CLILanguageModel(cli).generateText(system: "Respond with the single word the user supplies.", input: "apricot")
        #expect(text.lowercased().contains("apricot"))
        let rewrite = try await CLILanguageModel(cli).rewrite("The meeting is at nine.", instruction: "Rewrite in English using the numeral 9.")
        #expect(rewrite.contains("9"))
    }
}
