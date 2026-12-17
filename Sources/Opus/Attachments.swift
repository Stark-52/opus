import AppKit
import AVFoundation
import CoreServices
import ImageIO
import OpusArtifactsKit
import UniformTypeIdentifiers

enum AttachmentInput {
    case files([URL])
    case image(Data)
    case text(String)

    static let mediaTypes: [NSPasteboard.PasteboardType] = [.fileURL, .png, .tiff, .init("public.jpeg")]

    static func read(_ board: NSPasteboard) -> Self? {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]
        return resolve(files: urls, image: board.data(forType: .png) ?? board.data(forType: .tiff)
                        ?? board.data(forType: .init("public.jpeg")), text: board.string(forType: .string))
    }

    static func resolve(files: [URL]?, image: @autoclosure () -> Data?, text: @autoclosure () -> String?) -> Self? {
        // Finder also advertises the display name and sometimes an icon.
        if let files, !files.isEmpty { return .files(files) }
        if let data = image() { return .image(data) }
        if let value = text(), !value.isEmpty { return .text(value) }
        return nil
    }

    static func finderSelection() throws -> [URL] {
        let source = """
            tell application "Finder"
                set paths to {}
                repeat with f in (get selection)
                    set end of paths to POSIX path of (f as alias)
                end repeat
                return paths
            end tell
            """
        var error: NSDictionary?
        guard let list = NSAppleScript(source: source)?.executeAndReturnError(&error), error == nil
        else { throw CocoaError(.fileReadNoPermission) }
        return (0..<list.numberOfItems).compactMap { index in
            list.atIndex(index + 1)?.stringValue.map { URL(fileURLWithPath: $0) }
        }
    }
}

final class AttachmentStorage {
    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent("Opus-Attachments")
    private static let prepare: Void = {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.creationDateKey])
        for url in children ?? [] where UUID(uuidString: url.lastPathComponent) != nil {
            if let date = try? url.resourceValues(forKeys: [.creationDateKey]).creationDate,
               date.timeIntervalSinceNow < -86400 { try? fm.removeItem(at: url) }
        }
    }()

    let folder: URL
    var inserted = false

    init() throws {
        _ = Self.prepare
        folder = Self.root.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
    }

    deinit {
        // Both CLIs may open a reference well after the paste has returned.
        if !inserted { try? FileManager.default.removeItem(at: folder) }
    }
}

struct Attachment {
    enum Source {
        case file(URL)
        case screenshot(Data)
    }

    let url: URL
    var subtitle: String
    var thumbnail: CGImage?
    var imageURL: URL?
    var video: String?
    var storage: AttachmentStorage?

    static func quote(_ path: String) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        return String(decoding: (try? encoder.encode(path)) ?? Data(), as: UTF8.self)
    }

    var reference: String {
        let path = Self.quote(url.path)
        if let video { return "Video \(path) (\(video))" }
        return imageURL == nil ? "File \(path)" : "Image \(path)"
    }

    static func pastes(_ items: [Attachment], codex: Bool, template: String?) -> [String] {
        // Codex classifies a whole paste as one path. Adding a caption or
        // another path inside the same bracket pair turns it into plain text.
        var images: [String] = []
        for image in items.compactMap(\.imageURL) {
            // Claude can leave an image as a literal path. Keep adjacent
            // paths readable even in that case. Codex adds its own space.
            if !codex, !images.isEmpty { images.append(" ") }
            images.append(codex ? image.absoluteString : image.path)
        }
        let format = template ?? ""
        let custom = !format.isEmpty && format != "{clipboard}"
        let refs = items.filter { $0.imageURL == nil || custom }.map(\.reference)
        guard !refs.isEmpty else { return images }
        let text = AppDelegate.composeSendPayload(template: format, clipboard: refs.joined(separator: "\n"))
        return images + [" " + text + " "]
    }

    static func prepare(_ source: Source) async throws -> Attachment {
        switch source {
        case .screenshot(let bytes):
            guard let src = CGImageSourceCreateWithData(bytes as CFData, nil) else { throw CocoaError(.fileReadCorruptFile) }
            let storage = try AttachmentStorage()
            let date = DateFormatter()
            date.locale = Locale(identifier: "en_US_POSIX")
            date.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            let url = storage.folder.appendingPathComponent("Screenshot-\(date.string(from: Date())).png")
            try save(try scaled(src), to: url, type: .png)
            return try photo(src, original: url, storage: storage)
        case .file(let url):
            let info = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .fileSizeKey])
            if info.isDirectory == true { return Attachment(url: url, subtitle: "Folder") }
            guard info.isRegularFile == true, FileManager.default.isReadableFile(atPath: url.path)
            else { throw CocoaError(.fileReadNoPermission) }
            let ext = url.pathExtension.lowercased()
            let type = UTType(filenameExtension: ext)
            let size = ByteCountFormatter.string(fromByteCount: Int64(info.fileSize ?? 0), countStyle: .file)
            if type?.conforms(to: .movie) == true || ["mp4", "mov", "m4v", "webm", "mkv", "avi"].contains(ext) {
                return await movie(url, size: size)
            }
            if ArtifactClassifier.defaultIsImage(url.path) {
                if let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                   let item = try? photo(src, original: url) {
                    return item
                }
                return Attachment(url: url, subtitle: "Path only · \(size)")
            }
            let pages = ext == "pdf" ? CGPDFDocument(url as CFURL)?.numberOfPages :
                MDItemCreateWithURL(nil, url as CFURL).flatMap { MDItemCopyAttribute($0, kMDItemNumberOfPages) as? Int }
            let label = ext.isEmpty ? "File" : ext.uppercased()
            let detail = pages.flatMap { $0 > 0 ? "\($0) " + ($0 == 1 ? "page" : "pages") : nil } ?? size
            return Attachment(url: url, subtitle: "\(label) · \(detail)")
        }
    }

    static func scaled(_ src: CGImageSource, limit: Int? = nil) throws -> CGImage {
        var options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true]
        if let limit { options[kCGImageSourceThumbnailMaxPixelSize] = limit }
        guard let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary)
        else { throw CocoaError(.fileReadCorruptFile) }
        return image
    }

    static func save(_ image: CGImage, to url: URL, type: UTType) throws {
        guard let dest = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)
        else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else { throw CocoaError(.fileWriteUnknown) }
    }

    private static func photo(_ src: CGImageSource, original: URL, storage: AttachmentStorage? = nil) throws -> Attachment {
        let thumb = try scaled(src, limit: 144)
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let width = props?[kCGImagePropertyPixelWidth] as? Int ?? thumb.width
        let height = props?[kCGImagePropertyPixelHeight] as? Int ?? thumb.height
        var item = Attachment(url: original, subtitle: "\(width) × \(height)", thumbnail: thumb,
                              imageURL: original, storage: storage)
        let ext = original.pathExtension.lowercased()
        let convert = !["png", "jpg", "jpeg", "webp", "gif"].contains(ext)
        let unsafe = CharacterSet(charactersIn: "'\"\\").union(.whitespacesAndNewlines).union(.controlCharacters)
        if storage == nil, convert || original.path.rangeOfCharacter(from: unsafe) != nil {
            let cache = try AttachmentStorage()
            let safe = cache.folder.appendingPathComponent(convert ? "Image.png" : "Image." + ext)
            if convert { try save(try scaled(src), to: safe, type: .png) }
            else { try FileManager.default.copyItem(at: original.resolvingSymlinksInPath(), to: safe) }
            item.imageURL = safe
            item.storage = cache
        }
        return item
    }

    static func sampleTimes(seconds: Double) -> [Double] {
        guard seconds.isFinite, seconds > 0 else { return [0] }
        let count = Int(min(6, ceil(seconds * 2)))
        return (0..<count).map { seconds * 0.95 * Double($0) / Double(max(1, count - 1)) }
    }

    static func duration(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < 1e9 else { return "Unknown duration" }
        let total = Int(seconds.rounded())
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private static func movie(_ url: URL, size: String) async -> Attachment {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let seconds = try? await asset.load(.duration).seconds, seconds.isFinite else {
            return Attachment(url: url, subtitle: "Path only · \(size)", video: "\(size), preview unavailable")
        }
        let duration = duration(seconds)
        var details = [duration, size]
        if let natural = try? await track.load(.naturalSize), let transform = try? await track.load(.preferredTransform) {
            let dims = natural.applying(transform)
            details.append("\(Int(abs(dims.width))) × \(Int(abs(dims.height)))")
        }
        if let fps = try? await track.load(.nominalFrameRate), fps > 0 {
            details.append(String(format: "%.2f fps", fps))
        }
        if let tracks = try? await asset.loadTracks(withMediaType: .audio) {
            details.append(tracks.isEmpty ? "no audio" : "audio track")
        }
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1600, height: 1600)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = CMTime(seconds: 0.15, preferredTimescale: 600)
        return await sampledMovie(url, seconds: seconds, metadata: details) { time in
            let frame = try await generator.image(at: CMTime(seconds: time, preferredTimescale: 600))
            return (frame.image, frame.actualTime.seconds)
        }
    }

    static func sampledMovie(_ url: URL, seconds: Double, metadata: [String],
                             frameAt: (Double) async throws -> (CGImage, Double)) async -> Attachment {
        var details = metadata
        var item = Attachment(url: url, subtitle: duration(seconds))
        let cache = try? AttachmentStorage()
        var frames: [String] = []
        for time in sampleTimes(seconds: seconds) {
            if Task.isCancelled { break }
            guard let (image, actual) = try? await frameAt(time) else { continue }
            if item.thumbnail == nil { item.thumbnail = image }
            guard let cache else { break }
            let name = String(format: "%02d-%.2fs.jpg", frames.count + 1, actual.isFinite ? actual : time)
            if (try? save(image, to: cache.folder.appendingPathComponent(name), type: .jpeg)) != nil {
                frames.append(name)
            }
        }
        if let cache, !frames.isEmpty {
            item.storage = cache
            item.subtitle += " · \(frames.count) " + (frames.count == 1 ? "frame" : "frames")
            details.append("Inspect sampled frames in \(quote(cache.folder.path)): " + frames.joined(separator: ", "))
        } else { item.subtitle += " · Path only" }
        item.video = details.joined(separator: ", ")
        return item
    }
}
