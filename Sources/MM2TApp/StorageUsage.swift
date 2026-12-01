import Foundation

public struct StorageUsage: Sendable {
    public private(set) var total: Int64 = 0
    public private(set) var recordings: Int64 = 0
    public private(set) var models: Int64 = 0

    public static func measure(_ paths: AppPaths) throws -> Self {
        var usage = Self()
        let files = FileManager.default
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey]
        for child in try files.contentsOfDirectory(at: paths.root, includingPropertiesForKeys: keys) {
            let name = child.lastPathComponent
            let root = child.resolvingSymlinksInPath()
            func count(_ file: URL, _ values: URLResourceValues) {
                guard values.isRegularFile == true, let size = values.fileSize else { return }
                usage.total += Int64(size)
                if name == paths.models.lastPathComponent { usage.models += Int64(size) }
                if (name == paths.recordings.lastPathComponent || name == paths.meetings.lastPathComponent),
                   ["wav", "m4a", "mp3", "flac", "aiff", "caf", "mp4", "aac", "ogg"].contains(file.pathExtension.lowercased()) {
                    usage.recordings += Int64(size)
                }
            }
            let values = try root.resourceValues(forKeys: Set(keys))
            if values.isDirectory != true { count(root, values); continue }
            var failure: Error?
            guard let entries = files.enumerator(at: root, includingPropertiesForKeys: keys,
                                                  errorHandler: { _, error in failure = error; return false }) else {
                throw CocoaError(.fileReadUnknown)
            }
            for case let file as URL in entries {
                try Task.checkCancellation()
                count(file, try file.resourceValues(forKeys: Set(keys)))
            }
            if let failure { throw failure }
        }
        return usage
    }
}
