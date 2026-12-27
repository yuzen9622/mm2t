import Foundation

/// Default output transitions on the same pause-excluding clock as mic.wav.
package enum OutputRouteChanges {
    package static func url(beside mic: URL) -> URL {
        mic.deletingLastPathComponent().appending(path: "output-route-changes.json")
    }

    package static func read(beside mic: URL) throws -> [TimeInterval] {
        do {
            return try JSONDecoder().decode([TimeInterval].self, from: Data(contentsOf: url(beside: mic)))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }

    package static func write(_ times: [TimeInterval], beside mic: URL) throws {
        try JSONEncoder().encode(times).write(to: url(beside: mic), options: .atomic)
    }
}
