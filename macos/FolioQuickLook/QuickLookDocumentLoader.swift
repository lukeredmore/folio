import Foundation

public struct QuickLookDocumentContent: Equatable, Sendable {
    public let text: String
    public let documentURL: URL
    public let baseDirectoryURL: URL

    public init(text: String, documentURL: URL, baseDirectoryURL: URL) {
        self.text = text
        self.documentURL = documentURL
        self.baseDirectoryURL = baseDirectoryURL
    }
}

public enum QuickLookDocumentLoaderError: Error, LocalizedError, Equatable {
    case unreadableDocument
    case emptyTextBundle

    public var errorDescription: String? {
        switch self {
        case .unreadableDocument:
            return "Could not decode this document as text."
        case .emptyTextBundle:
            return "This TextBundle does not contain a readable text file."
        }
    }
}

public enum QuickLookDocumentLoader {
    public static func loadDocument(at url: URL) throws -> QuickLookDocumentContent {
        if url.pathExtension.lowercased() == "textbundle" {
            let entryURL = try resolveTextBundleEntry(in: url)
            let text = try readText(at: entryURL)
            return QuickLookDocumentContent(
                text: text,
                documentURL: entryURL,
                baseDirectoryURL: url
            )
        }

        let text = try readText(at: url)
        return QuickLookDocumentContent(
            text: text,
            documentURL: url,
            baseDirectoryURL: url.deletingLastPathComponent()
        )
    }

    private static func resolveTextBundleEntry(in bundleURL: URL) throws -> URL {
        let fm = FileManager.default
        let preferredNames = ["text.md", "text.markdown", "text.txt"]
        for name in preferredNames {
            let candidate = bundleURL.appendingPathComponent(name, isDirectory: false)
            if fm.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        let entries =
            (try? fm.contentsOfDirectory(
                at: bundleURL,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            )) ?? []
        if let firstMarkdown = entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }).first(where: {
            let ext = $0.pathExtension.lowercased()
            return ext == "md" || ext == "markdown" || ext == "txt"
        }) {
            return firstMarkdown
        }
        throw QuickLookDocumentLoaderError.emptyTextBundle
    }

    private static func readText(at url: URL) throws -> String {
        let data = try Data(contentsOf: url)
        if let utf8 = String(data: data, encoding: .utf8) {
            return utf8
        }
        if let utf16 = String(data: data, encoding: .utf16) {
            return utf16
        }
        if let latin1 = String(data: data, encoding: .isoLatin1) {
            return latin1
        }
        throw QuickLookDocumentLoaderError.unreadableDocument
    }
}
