// Read-only troubleshooting: report provenance/markers, never copied text.
import AppKit
import Foundation

func containsToolLog(_ text: String) -> Bool {
    text.contains("Running in Projects/native-hotkeys") ||
        text.contains("pgrep -fl ClipboardShelf") ||
        text.contains("runtime/clipboard-shelf/diagnostics.json")
}

let board = NSPasteboard.general
let generation = board.changeCount
let types = (board.types ?? []).map(\.rawValue).sorted()
let text = board.string(forType: .string) ?? ""
let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let index = project.appendingPathComponent("runtime/clipboard-shelf/index.json")
var summary: [String: Any] = [
    "currentTypes": types,
    "currentContainsToolLog": containsToolLog(text),
    "currentReadGenerationStable": board.changeCount == generation,
    "frontmostApp": NSWorkspace.shared.frontmostApplication?.localizedName ?? "unknown",
    "note": "Read-only; no clipboard text, titles, links, or images included."
]
if FileManager.default.fileExists(atPath: index.path) {
    let records = try JSONSerialization.jsonObject(with: Data(contentsOf: index)) as? [[String: Any]] ?? []
    let matches = records.filter { containsToolLog($0["text"] as? String ?? "") }
    summary["storedRecordCount"] = records.count
    summary["storedToolLogCount"] = matches.count
    summary["matchingRecordSources"] = matches.map { record -> [String: Any] in
        ["sourceApp": record["sourceApp"] ?? "unknown",
         "sourceBundle": record["sourceBundle"] ?? "unknown",
         "kind": record["kind"] ?? "unknown",
         "pinned": record["pinned"] ?? false]
    }
}
let report = try JSONSerialization.data(withJSONObject: summary, options: [.prettyPrinted, .sortedKeys])
print(String(decoding: report, as: UTF8.self))
