import AppKit
import Foundation
import CryptoKit
import ImageIO
import Vision
import Darwin

enum ClipKind: String, Codable, CaseIterable {
    case image, text, link, file
}

struct ClipRecord: Codable, Identifiable {
    var id: String
    var kind: ClipKind
    var createdAt: Date
    var lastCopiedAt: Date
    var title: String
    var text: String
    var sourceApp: String
    var sourceBundle: String
    var tags: [String]
    var pinned: Bool
    var imageFile: String?
    var thumbnailFile: String?
    var contentHash: String
    var savedPath: String?
}

enum ClipStoreError: LocalizedError {
    case oversized(String)
    case invalidImage
    case corruptMetadata(String)
    case missingRecord
    case invalidUpdate
    case pasteboardWrite
    case unsafeStorage

    var errorDescription: String? {
        switch self {
        case .oversized(let reason): return "Clipboard item is too large: \(reason)"
        case .invalidImage: return "The clipboard image could not be decoded."
        case .corruptMetadata(let reason): return "Clipboard metadata is corrupt: \(reason)"
        case .missingRecord: return "This clipboard item no longer exists."
        case .invalidUpdate: return "Only a record's title, tags, and pinned state may be edited."
        case .pasteboardWrite: return "Could not write the clipboard item."
        case .unsafeStorage: return "Clipboard storage contains an unsafe path or symbolic link."
        }
    }
}

/// A read-only boundary for snapshot acquisition; also permits deterministic provider/race tests.
protocol ClipPasteboardReading: AnyObject {
    var changeCount: Int { get }
    var types: [NSPasteboard.PasteboardType]? { get }
    var pasteboardItems: [NSPasteboardItem]? { get }
    func string(forType dataType: NSPasteboard.PasteboardType) -> String?
    func data(forType dataType: NSPasteboard.PasteboardType) -> Data?
    func readObjects(forClasses classArray: [AnyClass], options: [NSPasteboard.ReadingOptionKey: Any]?) -> [Any]?
}

extension NSPasteboard: ClipPasteboardReading {}

/// Confine instances to one serial queue (normally the app's main thread).
/// Metadata contains strings and file names only; image data is never retained in history.
final class ClipStore {
    private(set) var records: [ClipRecord] = []
    let root: URL
    var maxItems: Int = 500
    var maxBytes: Int64 = 500 * 1024 * 1024
    static let maximumCaptureBytes = 30 * 1024 * 1024
    static let maximumTextBytes = 1024 * 1024
    private let fm = FileManager.default
    private var metadataURL: URL { root.appendingPathComponent("index.json") }
    private var images: URL { root.appendingPathComponent("images", isDirectory: true) }
    private var thumbnails: URL { root.appendingPathComponent("thumbnails", isDirectory: true) }

    private enum CapturePayload {
        case png(Data), tiff(Data), files([URL]), string(String)
    }

    init(root: URL) throws {
        self.root = root.standardizedFileURL
        for directory in [self.root, images, thumbnails] {
            if fm.fileExists(atPath: directory.path) {
                let attrs = try fm.attributesOfItem(atPath: directory.path)
                guard attrs[.type] as? FileAttributeType == .typeDirectory else {
                    throw ClipStoreError.unsafeStorage
                }
            } else {
                try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                                       attributes: [.posixPermissions: 0o700])
            }
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        if fm.fileExists(atPath: metadataURL.path) {
            try requireRegularFile(metadataURL)
            do {
                records = try JSONDecoder().decode([ClipRecord].self, from: Data(contentsOf: metadataURL))
                var ids = Set<String>()
                var hashes = Set<String>()
                for record in records {
                    guard UUID(uuidString: record.id) != nil,
                          ids.insert(record.id).inserted, hashes.insert(record.contentHash).inserted,
                          record.contentHash.count == 64,
                          record.contentHash.allSatisfy({ $0.isHexDigit }),
                          record.createdAt.timeIntervalSince1970.isFinite,
                          record.lastCopiedAt.timeIntervalSince1970.isFinite,
                          record.text.utf8.count <= Self.maximumTextBytes,
                          (record.kind == .image
                            ? record.imageFile != nil && record.thumbnailFile != nil
                            : record.imageFile == nil && record.thumbnailFile == nil),
                          record.imageFile == nil || record.imageFile == "\(record.id).png",
                          record.thumbnailFile == nil || record.thumbnailFile == "\(record.id).png" else {
                        throw ClipStoreError.corruptMetadata("invalid record")
                    }
                    for url in [imageURL(record), thumbnailURL(record)].compactMap({ $0 }) {
                        try requireRegularFile(url)
                        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
                    }
                }
            } catch let error as ClipStoreError {
                throw error
            } catch {
                throw ClipStoreError.corruptMetadata(error.localizedDescription)
            }
            try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: metadataURL.path)
        }
        sortRecords()
    }

    func capture(_ pasteboard: NSPasteboard, sourceApp: String, sourceBundle: String) throws -> ClipRecord? {
        try capture(pasteboard as ClipPasteboardReading, sourceApp: sourceApp, sourceBundle: sourceBundle)
    }

    func capture(_ pasteboard: ClipPasteboardReading, sourceApp: String, sourceBundle: String) throws -> ClipRecord? {
        try autoreleasepool {
            let generation = pasteboard.changeCount
            let blocked = ["org.nspasteboard.TransientType", "org.nspasteboard.ConcealedType",
                           "org.nspasteboard.AutoGeneratedType", "de.petermaurer.TransientPasteboardType",
                           "com.agilebits.onepassword", "com.agilebits.onepassword.release"]
            let types = (pasteboard.types ?? []) + (pasteboard.pasteboardItems ?? []).flatMap { $0.types }
            guard !types.contains(where: { type in
                blocked.contains(type.rawValue) || type.rawValue.lowercased().contains("password")
            }) else { return nil }

            // Read all pasteboard representations before validation/conversion or storage changes.
            // Providers can replace the board while resolving promised data, even on this thread.
            let captured: CapturePayload
            if types.contains(.png), let bytes = pasteboard.data(forType: .png) {
                captured = .png(bytes)
            } else if types.contains(.tiff), let bytes = pasteboard.data(forType: .tiff) {
                captured = .tiff(bytes)
            } else if let urls = pasteboard.readObjects(forClasses: [NSURL.self],
                        options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
                captured = .files(urls)
            } else if let value = pasteboard.string(forType: .string) ?? pasteboard.string(forType: .URL), !value.isEmpty {
                captured = .string(value)
            } else {
                return nil
            }
            guard pasteboard.changeCount == generation else { return nil }

            let kind: ClipKind
            var text = ""
            var png: Data?
            let payload: Data
            // Prefer original PNG bytes, including when an image has alternate text or URLs.
            switch captured {
            case .png(let bytes):
                try checkSize(bytes.count, limit: Self.maximumCaptureBytes, label: "image exceeds 30 MB")
                try validateImage(bytes, requirePNG: true)
                kind = .image
                png = bytes
                payload = bytes
            case .tiff(let bytes):
                try checkSize(bytes.count, limit: Self.maximumCaptureBytes, label: "image exceeds 30 MB")
                try validateImage(bytes)
                guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                      let image = CGImageSourceCreateImageAtIndex(source, 0,
                          [kCGImageSourceShouldCache: false] as CFDictionary) else {
                    throw ClipStoreError.invalidImage
                }
                let converted = try pngData(image)
                try checkSize(converted.count, limit: Self.maximumCaptureBytes, label: "converted image exceeds 30 MB")
                kind = .image
                png = converted
                payload = converted
            case .files(let urls):
                kind = .file
                text = urls.map(\.absoluteString).joined(separator: "\n")
                try checkSize(text.utf8.count, limit: Self.maximumTextBytes, label: "file list exceeds 1 MB")
                payload = Data(text.utf8)
            case .string(let value):
                try checkSize(value.utf8.count, limit: Self.maximumTextBytes, label: "text exceeds 1 MB")
                text = value
                kind = Self.isWebURL(value) ? .link : .text
                payload = Data(value.utf8)
            }

            var hasher = SHA256()
            hasher.update(data: Data((kind.rawValue + "\u{0}").utf8))
            hasher.update(data: payload)
            let hash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            guard pasteboard.changeCount == generation else { return nil }
            let now = Date()
            if let index = records.firstIndex(where: { $0.contentHash == hash }) {
                var refreshed = records
                refreshed[index].lastCopiedAt = now
                refreshed[index].sourceApp = String(sourceApp.prefix(256))
                refreshed[index].sourceBundle = String(sourceBundle.prefix(256))
                let result = refreshed[index]
                try commit(refreshed)
                try enforceLimits()
                return records.first(where: { $0.id == result.id })
            }
            let id = UUID().uuidString
            let record = ClipRecord(id: id, kind: kind, createdAt: now, lastCopiedAt: now,
                title: kind == .image ? "Screenshot" : String(text.split(whereSeparator: \.isNewline).first.map(String.init)?.prefix(160) ?? "Clipboard item".prefix(160)),
                text: text, sourceApp: String(sourceApp.prefix(256)), sourceBundle: String(sourceBundle.prefix(256)),
                tags: [], pinned: false, imageFile: png == nil ? nil : "\(id).png",
                thumbnailFile: png == nil ? nil : "\(id).png", contentHash: hash, savedPath: nil)
            do {
                if let png {
                    try privateWrite(png, to: imageURL(record)!)
                    let thumbnail = try downsample(imageURL(record)!, maximum: 320)
                    try privateWrite(try pngData(thumbnail), to: thumbnailURL(record)!)
                }
                // Reject a new item that cannot itself fit the configured disk budget.
                let itemBytes = fileBytes(imageURL(record)) + fileBytes(thumbnailURL(record))
                    + Int64(try JSONEncoder().encode(record).count) + 2
                guard itemBytes <= maxBytes else {
                    throw ClipStoreError.oversized("item exceeds the configured storage limit")
                }
                try commit(records + [record])
            } catch {
                try? deleteAssets(record)
                throw error
            }
            try enforceLimits()
            return records.first(where: { $0.id == id })
        }
    }

    func update(_ record: ClipRecord) throws {
        guard let index = records.firstIndex(where: { $0.id == record.id }) else { throw ClipStoreError.missingRecord }
        let original = records[index]
        guard record.kind == original.kind, record.contentHash == original.contentHash,
              record.createdAt == original.createdAt, record.lastCopiedAt == original.lastCopiedAt,
              record.text == original.text, record.imageFile == original.imageFile,
              record.thumbnailFile == original.thumbnailFile, record.savedPath == original.savedPath,
              record.sourceApp == original.sourceApp, record.sourceBundle == original.sourceBundle,
              record.title.utf8.count <= 4096, record.tags.count <= 100,
              record.tags.allSatisfy({ $0.utf8.count <= 256 }) else { throw ClipStoreError.invalidUpdate }
        var next = records
        next[index] = record
        try commit(next)
        try enforceLimits()
    }

    func remove(ids: Set<String>) throws {
        let removed = records.filter { ids.contains($0.id) }
        try commit(records.filter { !ids.contains($0.id) })
        for record in removed { try deleteAssets(record) }
    }

    func clearUnpinned() throws {
        try remove(ids: Set(records.filter { !$0.pinned }.map(\.id)))
    }

    @discardableResult
    func copyToPasteboard(_ record: ClipRecord, pasteboard: NSPasteboard) throws -> Int {
        guard let stored = records.first(where: { $0.id == record.id }) else { throw ClipStoreError.missingRecord }
        let item = NSPasteboardItem()
        switch stored.kind {
        case .image:
            guard let url = imageURL(stored) else { throw ClipStoreError.invalidImage }
            try requireRegularFile(url)
            let data = try Data(contentsOf: url)
            item.setData(data, forType: .png)
        case .file:
            let urls = stored.text.split(separator: "\n").compactMap { URL(string: String($0)) as NSURL? }
            guard !urls.isEmpty else { throw ClipStoreError.pasteboardWrite }
            pasteboard.clearContents()
            guard pasteboard.writeObjects(urls) else { throw ClipStoreError.pasteboardWrite }
            let generation = pasteboard.changeCount
            try refreshCopied(stored.id)
            return generation
        case .text, .link:
            item.setString(stored.text, forType: .string)
            if stored.kind == .link { item.setString(stored.text, forType: .URL) }
        }
        pasteboard.clearContents()
        guard pasteboard.writeObjects([item]) else { throw ClipStoreError.pasteboardWrite }
        let generation = pasteboard.changeCount
        try refreshCopied(stored.id)
        return generation
    }

    /// OCR is performed only here, from a source downsampled to at most 2000 pixels.
    @discardableResult
    func saveImage(id: String, to folder: URL) throws -> URL {
        try autoreleasepool {
            guard let index = records.firstIndex(where: { $0.id == id }),
                  let source = imageURL(records[index]) else { throw ClipStoreError.missingRecord }
            try requireRegularFile(source)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            let image = try downsample(source, maximum: 2000)
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false
            // A recognition failure still permits a lossless export with a Screenshot filename.
            let observations: [VNRecognizedTextObservation]
            do {
                try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
                observations = request.results ?? []
            } catch {
                observations = []
            }
            // Vision observations are ordered explicitly, so filenames don't depend on result order.
            let lines = observations.sorted {
                let leftRow = Int(($0.boundingBox.midY * 100).rounded())
                let rightRow = Int(($1.boundingBox.midY * 100).rounded())
                if leftRow != rightRow { return leftRow > rightRow }
                if $0.boundingBox.minX != $1.boundingBox.minX { return $0.boundingBox.minX < $1.boundingBox.minX }
                return ($0.topCandidates(1).first?.string ?? "") < ($1.topCandidates(1).first?.string ?? "")
            }.compactMap { $0.topCandidates(1).first?.string }
            let recognized = lines.joined(separator: "\n")
            let stem = Self.filenameStem(for: recognized)
            var destination: URL
            var number = 1
            while true {
                let name = number == 1 ? stem : "\(stem) (\(number))"
                destination = folder.appendingPathComponent("\(name).png")
                do {
                    // copyItem refuses existing destinations; exports always retain original PNG pixels.
                    try fm.copyItem(at: source, to: destination)
                    break
                } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteFileExistsError {
                    number += 1
                    continue
                }
            }
            do {
                try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
                var next = records
                next[index].text = Self.boundedOCR(recognized)
                next[index].title = stem
                next[index].savedPath = destination.path
                try commit(next)
            } catch {
                try? fm.removeItem(at: destination)
                throw error
            }
            try enforceLimits()
            return destination
        }
    }

    func imageURL(_ record: ClipRecord) -> URL? {
        guard let name = record.imageFile, name == "\(record.id).png", UUID(uuidString: record.id) != nil else { return nil }
        return images.appendingPathComponent(name)
    }

    func thumbnailURL(_ record: ClipRecord) -> URL? {
        guard let name = record.thumbnailFile, name == "\(record.id).png", UUID(uuidString: record.id) != nil else { return nil }
        return thumbnails.appendingPathComponent(name)
    }

    func matching(kind: ClipKind?, query: String, tag: String? = nil, pinnedOnly: Bool = false) -> [ClipRecord] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        return records.filter { record in
            (kind == nil || record.kind == kind) && (!pinnedOnly || record.pinned)
            && (tag == nil || record.tags.contains(where: { $0.compare(tag!, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame }))
            && terms.allSatisfy { term in
                [record.title, record.text, record.sourceApp, record.sourceBundle, record.tags.joined(separator: " ")]
                    .joined(separator: "\n").range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }

    /// Logical file bytes in the storage directory, including metadata.
    var diskBytes: Int64 {
        guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
                                              options: []) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in enumerator {
            if let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), values.isRegularFile == true {
                total += Int64(values.fileSize ?? 0)
            }
        }
        return total
    }

    func enforceLimits() throws {
        var next = records
        var removed: [ClipRecord] = []
        // Pinned entries count toward usage, but are never eviction candidates.
        var projectedBytes = diskBytes
        for record in records.sorted(by: {
            $0.lastCopiedAt == $1.lastCopiedAt ? $0.id < $1.id : $0.lastCopiedAt < $1.lastCopiedAt
        }) where !record.pinned {
            let metadataSize = Int64(try JSONEncoder().encode(next).count)
            let assetBytes = projectedBytes - fileBytes(metadataURL)
            if next.count <= max(0, maxItems) && assetBytes + metadataSize <= max(0, maxBytes) { break }
            next.removeAll { $0.id == record.id }
            removed.append(record)
            projectedBytes -= fileBytes(imageURL(record)) + fileBytes(thumbnailURL(record))
        }
        if !removed.isEmpty {
            try commit(next)
            for record in removed { try deleteAssets(record) }
        }
    }

    /// First useful OCR line, at most eight words / 80 characters; path and shell punctuation removed.
    static func filenameStem(for text: String) -> String {
        for line in text.split(whereSeparator: \.isNewline) {
            let cleaned = String(line).precomposedStringWithCanonicalMapping.unicodeScalars
                .map { CharacterSet.alphanumerics.contains($0) ? String($0) : " " }.joined()
            let words = cleaned.split(whereSeparator: \.isWhitespace).prefix(8)
            guard words.contains(where: { word in word.unicodeScalars.contains(where: CharacterSet.letters.contains) }) else { continue }
            var stem = String(words.joined(separator: " ").prefix(80)).trimmingCharacters(in: .whitespaces)
            // Leave ample NAME_MAX space for a numbered duplicate suffix and extension.
            while stem.utf8.count > 160 { stem.removeLast() }
            stem = stem.trimmingCharacters(in: .whitespaces)
            if !stem.isEmpty { return stem }
        }
        return "Screenshot"
    }

    private static func boundedOCR(_ text: String) -> String {
        // OCR isn't a deduplication input; keeping complete UTF-8 scalars is sufficient here.
        var result = ""
        var bytes = 0
        for scalar in text.unicodeScalars {
            let value = String(scalar)
            bytes += value.utf8.count
            if bytes > maximumTextBytes { break }
            result += value
        }
        return result
    }

    private static func isWebURL(_ text: String) -> Bool {
        guard !text.unicodeScalars.contains(where: CharacterSet.whitespacesAndNewlines.contains),
              let components = URLComponents(string: text),
              ["http", "https"].contains(components.scheme?.lowercased() ?? ""),
              let host = components.host, !host.isEmpty,
              text.lowercased().hasPrefix("\(components.scheme!.lowercased())://"),
              components.url != nil else { return false }
        return true
    }

    private func checkSize(_ size: Int, limit: Int, label: String) throws {
        guard size <= limit else { throw ClipStoreError.oversized(label) }
    }

    private func validateImage(_ data: Data, requirePNG: Bool = false) throws {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetCount(source) > 0,
              !requirePNG || CGImageSourceGetType(source) as String? == "public.png",
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = props[kCGImagePropertyPixelHeight] as? NSNumber else { throw ClipStoreError.invalidImage }
        guard width.doubleValue > 0, height.doubleValue > 0,
              width.doubleValue <= 40_000, height.doubleValue <= 40_000,
              width.doubleValue * height.doubleValue <= 40_000_000 else {
            throw ClipStoreError.oversized("image exceeds 40 megapixels or 40000 pixels per side")
        }
    }

    private func downsample(_ url: URL, maximum: Int) throws -> CGImage {
        try requireRegularFile(url)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximum,
                kCGImageSourceShouldCacheImmediately: true
              ] as CFDictionary) else { throw ClipStoreError.invalidImage }
        return image
    }

    private func pngData(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil) else { throw ClipStoreError.invalidImage }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw ClipStoreError.invalidImage }
        return data as Data
    }

    private func requireRegularFile(_ url: URL) throws {
        let attrs = try fm.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular else { throw ClipStoreError.unsafeStorage }
    }

    private func privateWrite(_ data: Data, to url: URL) throws {
        let staging = url.deletingLastPathComponent().appendingPathComponent(".write-\(UUID().uuidString)")
        let descriptor = Darwin.open(staging.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close(); try? fm.removeItem(at: staging) }
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        guard Darwin.rename(staging.path, url.path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
    }

    private func commit(_ next: [ClipRecord]) throws {
        try privateWrite(JSONEncoder().encode(next), to: metadataURL)
        records = next
        sortRecords()
    }

    private func sortRecords() {
        records.sort { $0.lastCopiedAt == $1.lastCopiedAt ? $0.id < $1.id : $0.lastCopiedAt > $1.lastCopiedAt }
    }

    private func refreshCopied(_ id: String) throws {
        var next = records
        if let index = next.firstIndex(where: { $0.id == id }) { next[index].lastCopiedAt = Date() }
        try commit(next)
    }

    private func fileBytes(_ url: URL?) -> Int64 {
        guard let url, let attrs = try? fm.attributesOfItem(atPath: url.path),
              attrs[.type] as? FileAttributeType == .typeRegular else { return 0 }
        return (attrs[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func deleteAssets(_ record: ClipRecord) throws {
        for url in [imageURL(record), thumbnailURL(record)].compactMap({ $0 }) where fm.fileExists(atPath: url.path) {
            try fm.removeItem(at: url)
        }
    }
}
