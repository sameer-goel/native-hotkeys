import AppKit
import Foundation

let board = NSPasteboard.general
let types = (board.types ?? []).map(\.rawValue).sorted()
let report: [String: Any] = [
    "changeCount": board.changeCount,
    "currentItemCount": board.pasteboardItems?.count ?? 0,
    "types": types,
    "containsImageRepresentation": types.contains("public.png") || types.contains("public.tiff"),
    "containsTextRepresentation": types.contains("public.utf8-plain-text"),
    "historicalItemsAccessible": false,
    "note": "Formats only. No clipboard contents read or written."
]
let data = try JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys])
print(String(decoding: data, as: UTF8.self))
