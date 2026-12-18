import Foundation
import MM2TCore
import Observation

@MainActor @Observable
public final class TodoStatus {
    private struct Anchor: Codable {
        let fingerprint: String
        let done: Bool
    }
    public private(set) var done: Set<String> = []
    public private(set) var storageError: String?
    public enum Mark: String, Codable { case pinned, deleted, personal }
    public private(set) var lastDeleted: String?
    public private(set) var marks: [String: Set<Mark>] = [:]
    private var marksFile: URL { file.deletingLastPathComponent().appending(path: "todo-marks.json") }

    @discardableResult public func set(_ mark: Mark, for key: String, enabled: Bool) -> Bool {
        guard !loadFailed else { return false }
        var next = marks
        if enabled { next[key, default: []].insert(mark) } else { next[key]?.remove(mark) }
        if next[key]?.isEmpty == true { next.removeValue(forKey: key) }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(next).write(to: marksFile, options: .atomic)
            if mark == .deleted {
                if enabled { lastDeleted = key } else if lastDeleted == key { lastDeleted = nil }
            }
            marks = next; storageError = nil
            return true
        } catch { storageError = String(describing: error); return false }
    }

    public var snapshot: TodoSnapshot {
        .init(done: done, anchors: anchors.mapValues(\.fingerprint), anchorMarks: anchors.mapValues(\.done), storageError: storageError, deleted: Set(marks.compactMap { $0.value.contains(.deleted) ? $0.key : nil }))
    }
    @ObservationIgnored var onLocalChange: ((String) -> Void)?
    @ObservationIgnored public var onToggle: ((String, Bool) -> Void)?
    @ObservationIgnored private let file: URL
    @ObservationIgnored private var anchors: [String: Anchor] = [:]
    @ObservationIgnored private var loadFailed = false
    private var anchorFile: URL { file.deletingLastPathComponent().appending(path: "todo-anchors.json") }

    public init(file: URL) {
        self.file = file
        do {
            if FileManager.default.fileExists(atPath: marksFile.path) { marks = try JSONDecoder().decode([String: Set<Mark>].self, from: Data(contentsOf: marksFile)) }
            if FileManager.default.fileExists(atPath: file.path) { done = Set(try JSONDecoder().decode([String].self, from: Data(contentsOf: file))) }
            if FileManager.default.fileExists(atPath: anchorFile.path) { anchors = try JSONDecoder().decode([String: Anchor].self, from: Data(contentsOf: anchorFile)) }
        } catch { storageError = String(describing: error); loadFailed = true }
    }

    public static func id(meeting: some CustomStringConvertible, index: Int) -> String { "\(meeting)#\(index)" }
    public func isDone(_ id: String) -> Bool { done.contains(id) }

    public func toggle(_ id: String, anchor: String? = nil) {
        let value = !done.contains(id)
        if write(id, done: value, anchor: anchor) {
            onLocalChange?(id)
            onToggle?(id, value)
        }
    }

    func carryActionItemState(from old: Meeting, to new: Meeting) {
        guard old.id == new.id, let before = old.outputs.summary?.actionItems, let after = new.outputs.summary?.actionItems,
              before.count == after.count else { return }
        for index in before.indices where before[index] != after[index] {
            let oldPrint = AssistantTaskRef.fingerprint(before[index]), newPrint = AssistantTaskRef.fingerprint(after[index])
            carry(Self.id(meeting: old.id, index: index),
                  marksFrom: AssistantTaskRef.markKey(in: old, at: index, fingerprint: oldPrint),
                  to: AssistantTaskRef.markKey(in: new, at: index, fingerprint: newPrint),
                  anchor: newPrint, replacing: oldPrint)
        }
    }

    /// An action item reworded in place keeps its pins, deletion and verified done state.
    func carry(_ id: String, marksFrom oldKey: String, to newKey: String, anchor newFingerprint: String, replacing oldFingerprint: String) {
        if !loadFailed, oldKey != newKey, let carried = marks[oldKey] {
            var next = marks
            next[oldKey] = nil
            next[newKey, default: []].formUnion(carried)
            do {
                try JSONEncoder().encode(next).write(to: marksFile, options: .atomic)
                marks = next
                if lastDeleted == oldKey { lastDeleted = newKey }
            } catch { storageError = String(describing: error) }
        }
        // Keep the anchor's own done flag: a mismatch with `done` marks the state unverified, and moving
        // the anchor must not verify it.
        guard !loadFailed, let anchor = anchors[id], anchor.fingerprint == oldFingerprint else { return }
        var next = anchors
        next[id] = .init(fingerprint: newFingerprint, done: anchor.done)
        do {
            try JSONEncoder().encode(next).write(to: anchorFile, options: .atomic)
            anchors = next
            onLocalChange?(id)
        } catch { storageError = String(describing: error) }
    }

    public func set(_ id: String, done: Bool) {
        guard self.done.contains(id) != done else { return }
        if write(id, done: done, anchor: nil) { onLocalChange?(id) }
    }

    func set(_ id: String, done: Bool, cloudAnchor: String?) -> Bool {
        if self.done.contains(id) == done, anchors[id]?.fingerprint == cloudAnchor { return true }
        return write(id, done: done, anchor: cloudAnchor, clearAnchor: cloudAnchor == nil)
    }

    private func write(_ id: String, done value: Bool, anchor: String?, clearAnchor: Bool = false) -> Bool {
        guard !loadFailed else { return false }
        var next = done
        if value { next.insert(id) } else { next.remove(id) }
        var nextAnchors = anchors
        if clearAnchor { nextAnchors[id] = nil }
        if let anchor { nextAnchors[id] = .init(fingerprint: anchor, done: value) }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            // An interrupted pair of writes has mismatched mark/anchor states and is treated as unverified.
            try JSONEncoder().encode(nextAnchors).write(to: anchorFile, options: .atomic)
            try JSONEncoder().encode(next.sorted()).write(to: file, options: .atomic)
            done = next; anchors = nextAnchors; storageError = nil
            return true
        } catch { storageError = String(describing: error); return false }
    }
}
