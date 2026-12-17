import Foundation
import OpusArtifactsKit
import UniformTypeIdentifiers

struct ReplyMedia: Hashable {
    enum Kind { case image, video, pdf, document }

    let url: URL
    let kind: Kind
    let size: Int
    let modified: Date?

    init?(path: String, cwd: String) {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf": kind = .pdf
        case "mov", "mp4", "m4v", "avi", "webm", "mkv", "mpg", "mpeg": kind = .video
        case "txt", "md", "rtf", "csv", "tsv", "doc", "docx", "xls", "xlsx", "ppt", "pptx",
             "odt", "ods", "odp", "pages", "numbers", "key", "epub": kind = .document
        default:
            if ArtifactClassifier.defaultIsImage(path) {
                kind = .image
            } else if let type = UTType(filenameExtension: ext), type.conforms(to: .movie) {
                kind = .video
            } else if let type = UTType(filenameExtension: ext),
                      [.presentation, .spreadsheet, .compositeContent].contains(where: { type.conforms(to: $0) }) {
                kind = .document
            } else {
                return nil
            }
        }
        let candidate = ArtifactCandidate(payload: .path(path), cwd: cwd, filesOnly: true)
        guard let resolved = ArtifactClassifier.classify(candidate)?.resolvedPath,
              FileManager.default.isReadableFile(atPath: resolved) else { return nil }
        url = URL(fileURLWithPath: resolved)
        guard let values = try? url.resolvingSymlinksInPath().resourceValues(
            forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
              values.isRegularFile == true else { return nil }
        size = values.fileSize ?? 0
        modified = values.contentModificationDate
    }

    var description: String {
        let type = url.pathExtension.uppercased()
        return "\(type)  ·  \(ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file))"
    }
}

struct ReplyPresentation {
    enum Row {
        case text(ReplyBlock, Int)
        case media(ReplyMedia)
    }

    let text: String?
    let cwd: String?
    let blocks: [ReplyBlock]
    private(set) var rows: [Row] = []

    init(text: String?, cwd: String? = nil) {
        self.text = text
        self.cwd = cwd
        blocks = text.map(ReplyMarkdown.blocks) ?? []
        var shown = Set<URL>()
        for (index, block) in blocks.enumerated() {
            if case .code = block.kind {
                rows.append(.text(block, index))
                continue
            }
            guard let cwd else {
                rows.append(.text(block, index))
                continue
            }
            var media: [ReplyMedia] = []
            var items: [String] = []
            var markers: [String] = []
            let paragraph = block.kind == .paragraph
            let lines = paragraph ? (block.items.first ?? "").components(separatedBy: "\n") : block.items

            func flush() {
                if !items.isEmpty || block.kind == .rule {
                    let body = paragraph ? [items.joined(separator: "\n")] : items
                    rows.append(.text(ReplyBlock(block.kind, items: body, markers: markers), index))
                }
                rows += media.map(Row.media)
                media.removeAll()
                items.removeAll()
                markers.removeAll()
            }

            for (i, item) in lines.enumerated() {
                var output = ""
                var cursor = item.startIndex
                for ref in LocalReference.matches(in: item) {
                    guard let file = ReplyMedia(path: ref.path, cwd: cwd) else { continue }
                    output += item[cursor..<ref.range.lowerBound]
                    cursor = ref.range.upperBound
                    if ref.range != item.startIndex..<item.endIndex || block.kind == .table {
                        output += ref.label.flatMap { $0.isEmpty ? nil : $0 } ?? file.url.lastPathComponent
                    }
                    if shown.insert(file.url).inserted { media.append(file) }
                }
                output += item[cursor...]
                if !output.isEmpty || item.isEmpty {
                    items.append(output)
                    if block.markers.indices.contains(i) { markers.append(block.markers[i]) }
                }
                if paragraph && !media.isEmpty { flush() }
            }
            flush()
        }
    }
}
