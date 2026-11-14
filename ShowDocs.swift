import AppKit

func htmlEscaped(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;")
        .replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;")
        .replacingOccurrences(of: "\"", with: "&quot;")
}

func markdownToHTML(_ md: String) -> String {
    var html = ""
    var inCodeBlock = false
    var inList = false

    for line in md.components(separatedBy: "\n") {
        if line.hasPrefix("```") {
            if inCodeBlock {
                html += "</code></pre>\n"
                inCodeBlock = false
            } else {
                if inList { html += "</ul>\n"; inList = false }
                html += "<pre><code>"
                inCodeBlock = true
            }
            continue
        }
        if inCodeBlock {
            html += htmlEscaped(line) + "\n"
            continue
        }

        let l = line

        if l.hasPrefix("# ") {
            if inList { html += "</ul>\n"; inList = false }
            html += "<h1>" + inline(l.dropFirst(2)) + "</h1>\n"
        } else if l.hasPrefix("## ") {
            if inList { html += "</ul>\n"; inList = false }
            html += "<h2>" + inline(l.dropFirst(3)) + "</h2>\n"
        } else if l.hasPrefix("### ") {
            if inList { html += "</ul>\n"; inList = false }
            html += "<h3>" + inline(l.dropFirst(4)) + "</h3>\n"
        } else if l.hasPrefix("#### ") {
            if inList { html += "</ul>\n"; inList = false }
            html += "<h4>" + inline(l.dropFirst(5)) + "</h4>\n"
        } else if l.hasPrefix("- ") || l.hasPrefix("* ") {
            if !inList { html += "<ul>\n"; inList = true }
            html += "<li>" + inline(l.dropFirst(2)) + "</li>\n"
        } else if l.trimmingCharacters(in: .whitespaces).isEmpty {
            if inList { html += "</ul>\n"; inList = false }
            html += "<br>\n"
        } else {
            if inList { html += "</ul>\n"; inList = false }
            html += "<p>" + inline(l) + "</p>\n"
        }
    }
    if inCodeBlock { html += "</code></pre>\n" }
    if inList { html += "</ul>\n" }
    return html
}

func inline(_ s: any StringProtocol) -> String {
    var t = htmlEscaped(String(s))
    t = regexReplace(t, pattern: "`([^`]+)`", template: "<code>$1</code>")
    t = regexReplace(t, pattern: "\\*\\*([^*]+)\\*\\*", template: "<strong>$1</strong>")
    t = regexReplace(t, pattern: "\\*([^*]+)\\*", template: "<em>$1</em>")
    t = regexReplace(t, pattern: "\\[([^\\]]+)\\]\\(([^)]+)\\)", template: "<a href=\"$2\">$1</a>")
    return t
}

func regexReplace(_ s: String, pattern: String, template: String) -> String {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
    let range = NSRange(s.startIndex..., in: s)
    return re.stringByReplacingMatches(in: s, range: range, withTemplate: template)
}

let css = """
body { font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', sans-serif;
       max-width: 760px; margin: 40px auto; padding: 0 24px;
       color: #1d1d1f; background: #fff; line-height: 1.6; }
h1 { font-size: 1.8em; border-bottom: 1px solid #d2d2d7; padding-bottom: .3em; }
h2 { font-size: 1.4em; margin-top: 1.6em; border-bottom: 1px solid #d2d2d7; padding-bottom: .2em; }
h3 { font-size: 1.15em; margin-top: 1.2em; }
code { background: #f5f5f7; padding: 2px 6px; border-radius: 4px;
       font-family: 'SF Mono', Menlo, monospace; font-size: .9em; }
pre { background: #f5f5f7; padding: 16px; border-radius: 8px; overflow-x: auto; }
pre code { background: none; padding: 0; }
a { color: #0066cc; }
li { margin: .2em 0; }
"""

let usage = """
show-docs <file.md|url> [more...]

Open a markdown file rendered in your browser, or open URLs directly.
With no arguments, opens README.md in the current directory.
"""

let args = Array(CommandLine.arguments.dropFirst())

let targets: [String]
if args.isEmpty {
    let cwd = FileManager.default.currentDirectoryPath
    let readme = cwd + "/README.md"
    if FileManager.default.fileExists(atPath: readme) {
        targets = [readme]
    } else {
        FileHandle.standardError.write((usage + "\n").data(using: .utf8)!)
        exit(1)
    }
} else {
    targets = args
}

for target in targets {
    if target.hasPrefix("http://") || target.hasPrefix("https://") {
        NSWorkspace.shared.open(URL(string: target)!)
        continue
    }

    let path = (target as NSString).standardizingPath
    guard FileManager.default.fileExists(atPath: path) else {
        fputs("File not found: \(path)\n", stderr)
        exit(1)
    }

    let ext = (path as NSString).pathExtension.lowercased()
    if ext == "md" || ext == "markdown" || ext == "txt" {
        let md = try! String(contentsOfFile: path, encoding: .utf8)
        let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let body = markdownToHTML(md)
        let fullHTML = """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <title>\(htmlEscaped(title))</title>
        <style>\(css)</style></head><body>\(body)</body></html>
        """
        let tmp = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("show-docs-\(UUID().uuidString).html")
        try! fullHTML.write(to: tmp, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(tmp)
    } else if ["docx", "doc", "rtf", "rtfd", "odt", "html", "webarchive"].contains(ext) {
        let title = ((path as NSString).lastPathComponent as NSString).deletingPathExtension
        let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("show-docs-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let outHTML = tmpDir.appendingPathComponent("doc.html")

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/textutil")
        proc.arguments = ["-convert", "html", "-output", outHTML.path, path]
        try! proc.run()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let raw = try? String(contentsOf: outHTML, encoding: .utf8) else {
            fputs("Failed to convert \(ext) file.\n", stderr)
            exit(1)
        }

        // Strip textutil's own <head>/<style> so our CSS applies, keep the body content.
        let body: String
        if let range = raw.range(of: "<body[^>]*>", options: .regularExpression) {
            body = String(raw[range.upperBound...])
                .replacingOccurrences(of: "</body>.*$", with: "", options: .regularExpression)
        } else {
            body = raw
        }
        let fullHTML = """
        <!DOCTYPE html><html><head><meta charset="utf-8">
        <title>\(htmlEscaped(title))</title>
        <style>\(css)\nbody { word-wrap: break-word; }\ntable { border-collapse: collapse; margin: 1em 0; }\ntd, th { border: 1px solid #d2d2d7; padding: 6px 12px; }\n</style></head><body>\(body)</body></html>
        """
        let finalHTML = tmpDir.appendingPathComponent("show-docs.html")
        try! fullHTML.write(to: finalHTML, atomically: true, encoding: .utf8)
        NSWorkspace.shared.open(finalHTML)
    } else {
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }
}
