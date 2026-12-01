import Foundation
import MM2TApp
import Testing

struct StorageUsageTests {
    @Test func includesSavedAndInProgressAudioAndExternalModelDirectory() throws {
        let files = FileManager.default
        let base = files.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? files.removeItem(at: base) }
        let paths = AppPaths(root: base.appending(component: "mm2t"))
        let external = base.appending(component: "drive")
        for folder in [paths.meetings, paths.recordings, external] {
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try files.createSymbolicLink(at: paths.models, withDestinationURL: external)
        for (url, size) in [(paths.meetings.appending(component: "mic.wav"), 13),
                            (paths.recordings.appending(component: "remote.wav"), 19),
                            (paths.meetings.appending(component: "meeting.json"), 7),
                            (external.appending(component: "model.gguf"), 23)] {
            try Data(repeating: 0, count: size).write(to: url)
        }
        let result = try StorageUsage.measure(paths)
        #expect(result.total == 62)
        #expect(result.recordings == 32)
        #expect(result.models == 23)
    }
}
