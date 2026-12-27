import Foundation

public struct GoogleDriveShortcut: Decodable, Equatable, Sendable {
    public let docID: String?
    public let resourceKey: String?
    public let email: String?
    public let url: String?

    enum CodingKeys: String, CodingKey {
        case docID = "doc_id"
        case resourceKey = "resource_key"
        case email
        case url
    }

    public init(
        docID: String? = nil,
        resourceKey: String? = nil,
        email: String? = nil,
        url: String? = nil
    ) {
        self.docID = docID
        self.resourceKey = resourceKey
        self.email = email
        self.url = url
    }
}

public enum GoogleDrivePreviewError: Error, LocalizedError, Equatable {
    case unsupportedFile
    case unreadableFile
    case invalidShortcutFormat
    case invalidPreviewURL

    public var errorDescription: String? {
        switch self {
        case .unsupportedFile:
            return "Unsupported Google Drive shortcut type."
        case .unreadableFile:
            return "Could not read the Google Drive shortcut file."
        case .invalidShortcutFormat:
            return "Google Drive shortcut file is not valid JSON."
        case .invalidPreviewURL:
            return "Google Drive shortcut does not contain a valid preview URL."
        }
    }
}

public struct ResolvedGoogleDriveShortcut: Equatable, Sendable {
    public let docID: String?
    public let resourceKey: String?
    public let email: String?
    public let previewURL: URL
    public let supportsPDFExport: Bool

    public init(
        docID: String?,
        resourceKey: String?,
        email: String?,
        previewURL: URL,
        supportsPDFExport: Bool
    ) {
        self.docID = docID
        self.resourceKey = resourceKey
        self.email = email
        self.previewURL = previewURL
        self.supportsPDFExport = supportsPDFExport
    }
}

public struct GoogleDrivePreviewTarget: Equatable, Sendable {
    public static let supportedExtensions: Set<String> = [
        "gdoc", "gsheet", "gslides", "gdraw", "gform"
    ]

    private static let allowedFallbackHosts: Set<String> = [
        "docs.google.com",
        "drive.google.com",
        "sheets.google.com",
        "slides.google.com"
    ]

    public static func isGoogleDriveFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    public static func resolvePreviewURL(from data: Data, fileExtension: String) throws -> URL {
        try parseShortcut(from: data, fileExtension: fileExtension).previewURL
    }

    public static func parseShortcut(
        from data: Data,
        fileExtension: String
    ) throws -> ResolvedGoogleDriveShortcut {
        let ext = fileExtension.lowercased()
        guard supportedExtensions.contains(ext) else {
            throw GoogleDrivePreviewError.unsupportedFile
        }

        let shortcut: GoogleDriveShortcut
        do {
            shortcut = try JSONDecoder().decode(GoogleDriveShortcut.self, from: data)
        } catch {
            throw GoogleDrivePreviewError.invalidShortcutFormat
        }

        let resourceKey = shortcut.resourceKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanResourceKey = (resourceKey?.isEmpty == false) ? resourceKey : nil
        let email = shortcut.email?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEmail = (email?.isEmpty == false) ? email : nil

        if let rawDocID = shortcut.docID?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawDocID.isEmpty
        {
            guard isValidDocID(rawDocID) else {
                throw GoogleDrivePreviewError.invalidPreviewURL
            }
            let path: String
            switch ext {
            case "gdoc":
                path = "/document/d/\(rawDocID)/preview"
            case "gsheet":
                path = "/spreadsheets/d/\(rawDocID)/preview"
            case "gslides":
                path = "/presentation/d/\(rawDocID)/preview"
            case "gdraw":
                path = "/drawings/d/\(rawDocID)/preview"
            case "gform":
                path = "/forms/d/\(rawDocID)/viewform"
            default:
                throw GoogleDrivePreviewError.unsupportedFile
            }
            var components = URLComponents()
            components.scheme = "https"
            components.host = "docs.google.com"
            components.path = path
            if let cleanResourceKey {
                components.queryItems = [URLQueryItem(name: "resourcekey", value: cleanResourceKey)]
            }
            guard let url = components.url else {
                throw GoogleDrivePreviewError.invalidPreviewURL
            }
            return ResolvedGoogleDriveShortcut(
                docID: rawDocID,
                resourceKey: cleanResourceKey,
                email: cleanEmail,
                previewURL: url,
                supportsPDFExport: ext != "gform"
            )
        }

        if let rawURL = shortcut.url?.trimmingCharacters(in: .whitespacesAndNewlines),
            !rawURL.isEmpty,
            let parsed = URL(string: rawURL),
            parsed.scheme?.lowercased() == "https",
            let host = parsed.host?.lowercased(),
            allowedFallbackHosts.contains(host)
        {
            return ResolvedGoogleDriveShortcut(
                docID: nil,
                resourceKey: cleanResourceKey,
                email: cleanEmail,
                previewURL: parsed,
                supportsPDFExport: false
            )
        }

        throw GoogleDrivePreviewError.invalidPreviewURL
    }

    private static func isValidDocID(_ docID: String) -> Bool {
        !docID.isEmpty
            && docID.unicodeScalars.allSatisfy { scalar in
                (scalar.value >= 65 && scalar.value <= 90)
                    || (scalar.value >= 97 && scalar.value <= 122)
                    || (scalar.value >= 48 && scalar.value <= 57)
                    || scalar == "_"
                    || scalar == "-"
            }
    }
}
