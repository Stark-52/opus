import Foundation

public struct LocalReference {
    public let range: Range<String.Index>
    public let path: String
    public let label: String?
    private let explicit: Bool

    // Consume a whole link even when it is remote. Its label and path can
    // both look like local files in the session directory.
    private static let pattern = try! NSRegularExpression(pattern: [
        #"!?\[([^\]\n]*)\]\((<[^>\n]+>|(?:[^()\n]|\([^()\n]*\))+)\)"#,
        #"(?<!\w)([`"'])([^\n]+?)\3(?=[\s,;:.!?)}\]|]|$)"#,
        #"[a-zA-Z][a-zA-Z0-9+.-]*://[^\s<>`"']+"#,
        #"(?<![\w./])(?:[~.]?/|\.\./)(?:[^\n,;|<>`"']{1,240}?)\.[\p{L}\d]{1,10}(?=[\s,;:!?)\].]|$)"#,
        #"(?<![\w./])(?:[^\s<>`"'|,;*()\[\]]|\\ )+\.[\p{L}\d]{1,10}(?=[\s,;:!?)\].|*]|$)"#
    ].joined(separator: "|"))

    public static func matches(in text: String) -> [Self] {
        pattern.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { match in
            guard var range = Range(match.range, in: text) else { return nil }
            let link = Range(match.range(at: 2), in: text)
            let quoted = Range(match.range(at: 4), in: text)
            if link == nil && quoted == nil {
                while let last = text[range].last, ".,;:!?)]".contains(last) {
                    range = range.lowerBound..<text.index(before: range.upperBound)
                }
            }
            var value = String(text[link ?? quoted ?? range]).trimmingCharacters(in: .whitespaces)
            if link != nil {
                value = value.replacingOccurrences(of: #"\s+"[^"]*"$"#, with: "", options: .regularExpression)
                if value.hasPrefix("<"), value.hasSuffix(">") { value = String(value.dropFirst().dropLast()) }
            }
            let file = value.lowercased().hasPrefix("file:")
            if file {
                guard let url = URL(string: value), url.isFileURL,
                      ["", "localhost"].contains(url.host?.lowercased() ?? ""),
                      url.path.hasPrefix("/") else { return nil }
                value = url.path
            } else {
                guard !value.contains("://"), !value.contains(":") else { return nil }
                if link != nil { value = value.removingPercentEncoding ?? value }
                value = value.replacingOccurrences(of: "\\ ", with: " ")
            }
            guard !value.hasPrefix("//"), !value.contains("\0"), value.contains("/") || value.contains(".") else { return nil }
            let label = Range(match.range(at: 1), in: text).map { String(text[$0]) }
            return Self(range: range, path: value, label: label,
                        explicit: file || link != nil || quoted != nil || value.contains(" "))
        }
    }

    static func explicitPaths(in text: String) -> [String] {
        matches(in: text).filter(\.explicit).map(\.path)
    }
}
