import Foundation

/// A resolved download link to hand to another tool.
public struct ExportedLink: Equatable, Sendable {
    public var fileName: String
    /// Relative folder below the export root ("" for top level).
    public var folder: String
    public var url: URL
    public var headers: [String: String]

    public init(fileName: String, folder: String = "", url: URL, headers: [String: String] = [:]) {
        self.fileName = fileName
        self.folder = folder
        self.url = url
        self.headers = headers
    }
}

/// Writes resolved links as a plain list, a curl script or an aria2c input
/// file. Drive links are signed and short-lived (minutes to hours), so the
/// exports are for using right away, not for keeping.
public enum CloudLinkExport: String, CaseIterable, Sendable {
    case plain, curl, aria2

    public var title: String {
        switch self {
        case .plain: return String(localized: "纯直链")
        case .curl: return "curl"
        case .aria2: return "aria2c"
        }
    }

    public var fileExtension: String {
        switch self {
        case .plain: return "txt"
        case .curl: return "sh"
        case .aria2: return "aria2.txt"
        }
    }

    public func render(_ links: [ExportedLink]) -> String {
        switch self {
        case .plain:
            return links.map(\.url.absoluteString).joined(separator: "\n") + "\n"
        case .curl:
            var lines = ["#!/bin/sh", "# Sooogood Media Catch — 链接有时效，请尽快运行。", "set -e"]
            for link in links {
                let path = link.folder.isEmpty ? link.fileName : link.folder + "/" + link.fileName
                var parts = ["curl", "-L", "-C", "-", "--create-dirs", "-o", Self.shellQuoted(path)]
                for (name, value) in link.headers.sorted(by: { $0.key < $1.key }) {
                    parts += ["-H", Self.shellQuoted("\(name): \(value)")]
                }
                parts.append(Self.shellQuoted(link.url.absoluteString))
                lines.append(parts.joined(separator: " "))
            }
            return lines.joined(separator: "\n") + "\n"
        case .aria2:
            // aria2c -i <file>: a URI line, then indented options.
            var lines: [String] = []
            for link in links {
                lines.append(link.url.absoluteString)
                lines.append("  out=\(link.fileName)")
                if !link.folder.isEmpty { lines.append("  dir=\(link.folder)") }
                for (name, value) in link.headers.sorted(by: { $0.key < $1.key }) {
                    lines.append("  header=\(name): \(value)")
                }
            }
            return lines.joined(separator: "\n") + "\n"
        }
    }

    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
