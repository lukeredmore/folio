import CryptoKit
import Foundation
import Security

public protocol GoogleDriveHTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, Int)
}

public struct URLSessionGoogleDriveTransport: GoogleDriveHTTPTransport {
    private let urlSession: URLSession

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    public func send(_ request: URLRequest) async throws -> (Data, Int) {
        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw GoogleDriveAuthError.exportFailed(0, "Non-HTTP response.")
        }
        return (data, http.statusCode)
    }
}

public struct GoogleDriveOAuthClientConfig: Codable, Equatable, Sendable {
    public var clientID: String
    public var clientSecret: String

    enum CodingKeys: String, CodingKey {
        case clientID = "client_id"
        case clientSecret = "client_secret"
    }

    public init(clientID: String, clientSecret: String = "") {
        self.clientID = clientID
        self.clientSecret = clientSecret
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.clientID = try container.decode(String.self, forKey: .clientID)
        self.clientSecret = try container.decodeIfPresent(String.self, forKey: .clientSecret) ?? ""
    }

    public static func parseGoogleCredentialsJSON(_ data: Data) throws -> GoogleDriveOAuthClientConfig {
        struct InstalledWrapper: Decodable {
            let installed: GoogleDriveOAuthClientConfig?
        }

        let decoder = JSONDecoder()
        let decoded: GoogleDriveOAuthClientConfig
        if let wrapped = try? decoder.decode(InstalledWrapper.self, from: data),
            let installed = wrapped.installed
        {
            decoded = installed
        } else if let flat = try? decoder.decode(GoogleDriveOAuthClientConfig.self, from: data) {
            decoded = flat
        } else {
            throw GoogleDriveAuthError.invalidClientConfig
        }

        let trimmedID = decoded.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw GoogleDriveAuthError.invalidClientConfig
        }
        return GoogleDriveOAuthClientConfig(
            clientID: trimmedID,
            clientSecret: decoded.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

public struct GoogleDriveOAuthSession: Codable, Equatable, Sendable {
    public var clientID: String
    public var clientSecret: String
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Date
    public var accountEmail: String?

    public init(
        clientID: String,
        clientSecret: String,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date,
        accountEmail: String? = nil
    ) {
        self.clientID = clientID
        self.clientSecret = clientSecret
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.accountEmail = accountEmail
    }

    public func isAccessTokenFresh(now: Date = Date(), skew: TimeInterval = 60) -> Bool {
        !accessToken.isEmpty && expiresAt.timeIntervalSince(now) > skew
    }
}

public enum GoogleDriveAuthError: Error, LocalizedError, Equatable, Sendable {
    case invalidClientConfig
    case notSignedIn
    case sessionExpired
    case unauthorized
    case tokenRequestFailed(String)
    case exportFailed(Int, String)
    case invalidPDFResponse
    case cancelled
    case timeout
    case callbackMismatch
    case oauthError(String)

    public var errorDescription: String? {
        switch self {
        case .invalidClientConfig:
            return "Invalid Google OAuth client configuration. Provide a valid Desktop OAuth Client ID."
        case .notSignedIn:
            return "Not signed in to Google Drive."
        case .sessionExpired:
            return "Google Drive session expired. Sign in again in Folio Settings."
        case .unauthorized:
            return "Google Drive authorization was rejected."
        case .tokenRequestFailed(let detail):
            return detail.isEmpty ? "Google OAuth token request failed." : "Google OAuth token request failed: \(detail)"
        case .exportFailed(let status, let detail):
            return detail.isEmpty
                ? "Google Drive PDF export failed (HTTP \(status))."
                : "Google Drive PDF export failed (HTTP \(status)): \(detail)"
        case .invalidPDFResponse:
            return "Google Drive returned an invalid PDF response."
        case .cancelled:
            return "Google Drive sign-in was cancelled."
        case .timeout:
            return "Google Drive sign-in timed out waiting for browser authorization."
        case .callbackMismatch:
            return "OAuth callback state mismatch."
        case .oauthError(let code):
            return "Google authorization failed: \(code)"
        }
    }
}

public struct GoogleDriveAuthStore: Sendable {
    public let sessionFileURL: URL
    public let clientConfigFileURL: URL

    public init(sessionFileURL: URL, clientConfigFileURL: URL) {
        self.sessionFileURL = sessionFileURL
        self.clientConfigFileURL = clientConfigFileURL
    }

    public static func forIdentity(_ identity: FolioAppIdentity) -> GoogleDriveAuthStore {
        let appSupport = FolioAppIdentity.realApplicationSupportDirectoryURL()
        return GoogleDriveAuthStore(
            sessionFileURL: identity.googleDriveAuthFileURL(in: appSupport),
            clientConfigFileURL: identity.googleDriveClientConfigFileURL(in: appSupport)
        )
    }

    public func loadSession() -> GoogleDriveOAuthSession? {
        guard let data = try? Data(contentsOf: sessionFileURL) else { return nil }
        return try? JSONDecoder().decode(GoogleDriveOAuthSession.self, from: data)
    }

    public func saveSession(_ session: GoogleDriveOAuthSession) throws {
        try writePrivateJSON(session, to: sessionFileURL)
    }

    public func clearSession() throws {
        if FileManager.default.fileExists(atPath: sessionFileURL.path) {
            try FileManager.default.removeItem(at: sessionFileURL)
        }
    }

    public func loadClientConfig() -> GoogleDriveOAuthClientConfig? {
        guard let data = try? Data(contentsOf: clientConfigFileURL) else { return nil }
        return try? JSONDecoder().decode(GoogleDriveOAuthClientConfig.self, from: data)
    }

    public func saveClientConfig(_ config: GoogleDriveOAuthClientConfig) throws {
        try writePrivateJSON(config, to: clientConfigFileURL)
    }

    public func clearClientConfig() throws {
        if FileManager.default.fileExists(atPath: clientConfigFileURL.path) {
            try FileManager.default.removeItem(at: clientConfigFileURL)
        }
    }

    private func writePrivateJSON<T: Encodable>(_ value: T, to fileURL: URL) throws {
        let fm = FileManager.default
        let dirURL = fileURL.deletingLastPathComponent()
        if !fm.fileExists(atPath: dirURL.path) {
            try fm.createDirectory(
                at: dirURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        try data.write(to: fileURL, options: [.atomic])
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

public enum GoogleDriveOAuth {
    public static let scope = "https://www.googleapis.com/auth/drive.readonly https://www.googleapis.com/auth/userinfo.email"
    private static let authorizationEndpoint = "https://accounts.google.com/o/oauth2/v2/auth"
    private static let tokenEndpoint = "https://oauth2.googleapis.com/token"
    private static let userInfoEndpoint = "https://www.googleapis.com/oauth2/v2/userinfo"
    private static let formAllowed = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )

    public struct PKCEPair: Equatable, Sendable {
        public let verifier: String
        public let challenge: String

        public init(verifier: String, challenge: String) {
            self.verifier = verifier
            self.challenge = challenge
        }
    }

    public static func makePKCEPair() -> PKCEPair {
        let verifier = randomBase64URL(byteCount: 32)
        return PKCEPair(verifier: verifier, challenge: pkceChallenge(for: verifier))
    }

    public static func pkceChallenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLString(Data(digest))
    }

    public static func makeRandomState() -> String {
        randomBase64URL(byteCount: 24)
    }

    public static func authorizationURL(
        clientID: String,
        redirectURI: String,
        state: String,
        codeChallenge: String,
        loginHint: String? = nil
    ) throws -> URL {
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty, var components = URLComponents(string: authorizationEndpoint) else {
            throw GoogleDriveAuthError.invalidClientConfig
        }
        var items = [
            URLQueryItem(name: "client_id", value: trimmedID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "scope", value: scope),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: codeChallenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "access_type", value: "offline"),
            URLQueryItem(name: "prompt", value: "consent")
        ]
        if let hint = loginHint?.trimmingCharacters(in: .whitespacesAndNewlines), !hint.isEmpty {
            items.append(URLQueryItem(name: "login_hint", value: hint))
        }
        components.queryItems = items
        guard let url = components.url else {
            throw GoogleDriveAuthError.invalidClientConfig
        }
        return url
    }

    public static func formURLEncodedBody(_ items: [(String, String)]) -> Data {
        let encoded = items.map { key, value in
            let k = key.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? key
            let v = value.addingPercentEncoding(withAllowedCharacters: formAllowed) ?? value
            return "\(k)=\(v)"
        }.joined(separator: "&")
        return Data(encoded.utf8)
    }

    public static func exchangeAuthorizationCode(
        code: String,
        redirectURI: String,
        codeVerifier: String,
        client: GoogleDriveOAuthClientConfig,
        urlSession: URLSession = .shared,
        transport: (any GoogleDriveHTTPTransport)? = nil,
        now: Date = Date()
    ) async throws -> GoogleDriveOAuthSession {
        var params: [(String, String)] = [
            ("client_id", client.clientID),
            ("code", code),
            ("code_verifier", codeVerifier),
            ("grant_type", "authorization_code"),
            ("redirect_uri", redirectURI)
        ]
        if !client.clientSecret.isEmpty {
            params.append(("client_secret", client.clientSecret))
        }

        let resolvedTransport = transport ?? URLSessionGoogleDriveTransport(urlSession: urlSession)
        let tokenResponse = try await requestToken(params: params, transport: resolvedTransport)
        guard let refreshToken = tokenResponse.refreshToken, !refreshToken.isEmpty else {
            throw GoogleDriveAuthError.tokenRequestFailed("Missing refresh_token from Google OAuth response.")
        }

        let expiresIn = TimeInterval(max(60, tokenResponse.expiresIn ?? 3600))
        let email = await fetchUserEmail(accessToken: tokenResponse.accessToken, transport: resolvedTransport)
        return GoogleDriveOAuthSession(
            clientID: client.clientID,
            clientSecret: client.clientSecret,
            accessToken: tokenResponse.accessToken,
            refreshToken: refreshToken,
            expiresAt: now.addingTimeInterval(expiresIn),
            accountEmail: email
        )
    }

    public static func validAccessToken(
        store: GoogleDriveAuthStore,
        forceRefresh: Bool = false,
        urlSession: URLSession = .shared,
        transport: (any GoogleDriveHTTPTransport)? = nil,
        now: Date = Date()
    ) async throws -> String {
        guard let session = store.loadSession() else {
            throw GoogleDriveAuthError.notSignedIn
        }
        if !forceRefresh && session.isAccessTokenFresh(now: now) {
            return session.accessToken
        }
        guard !session.refreshToken.isEmpty else {
            throw GoogleDriveAuthError.sessionExpired
        }

        var params: [(String, String)] = [
            ("client_id", session.clientID),
            ("grant_type", "refresh_token"),
            ("refresh_token", session.refreshToken)
        ]
        if !session.clientSecret.isEmpty {
            params.append(("client_secret", session.clientSecret))
        }

        let resolvedTransport = transport ?? URLSessionGoogleDriveTransport(urlSession: urlSession)
        let tokenResponse = try await requestToken(params: params, transport: resolvedTransport)
        let expiresIn = TimeInterval(max(60, tokenResponse.expiresIn ?? 3600))
        let updated = GoogleDriveOAuthSession(
            clientID: session.clientID,
            clientSecret: session.clientSecret,
            accessToken: tokenResponse.accessToken,
            refreshToken: tokenResponse.refreshToken ?? session.refreshToken,
            expiresAt: now.addingTimeInterval(expiresIn),
            accountEmail: session.accountEmail
        )
        try? store.saveSession(updated)
        return updated.accessToken
    }

    public static func exportPDF(
        docID: String,
        resourceKey: String?,
        accessToken: String,
        urlSession: URLSession = .shared,
        transport: (any GoogleDriveHTTPTransport)? = nil
    ) async throws -> Data {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.googleapis.com"
        components.path = "/drive/v3/files/\(docID)/export"
        components.queryItems = [URLQueryItem(name: "mimeType", value: "application/pdf")]
        guard let url = components.url else {
            throw GoogleDriveAuthError.exportFailed(0, "Invalid export URL.")
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        if let rk = resourceKey?.trimmingCharacters(in: .whitespacesAndNewlines), !rk.isEmpty {
            request.setValue("\(docID)/\(rk)", forHTTPHeaderField: "X-Goog-Drive-Resource-Keys")
        }

        let resolvedTransport = transport ?? URLSessionGoogleDriveTransport(urlSession: urlSession)
        let (data, statusCode) = try await resolvedTransport.send(request)
        if statusCode == 401 {
            throw GoogleDriveAuthError.unauthorized
        }
        guard statusCode == 200 else {
            let snippet = String(data: data.prefix(240), encoding: .utf8) ?? ""
            throw GoogleDriveAuthError.exportFailed(statusCode, snippet)
        }
        guard data.starts(with: Data("%PDF".utf8)) else {
            throw GoogleDriveAuthError.invalidPDFResponse
        }
        return data
    }

    // MARK: - Private Helpers

    private struct TokenResponse: Decodable {
        let accessToken: String
        let expiresIn: Int?
        let refreshToken: String?

        enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case expiresIn = "expires_in"
            case refreshToken = "refresh_token"
        }
    }

    private struct OAuthErrorPayload: Decodable {
        let error: String?
        let errorDescription: String?

        enum CodingKeys: String, CodingKey {
            case error
            case errorDescription = "error_description"
        }
    }

    private static func requestToken(
        params: [(String, String)],
        transport: any GoogleDriveHTTPTransport
    ) async throws -> TokenResponse {
        guard let url = URL(string: tokenEndpoint) else {
            throw GoogleDriveAuthError.tokenRequestFailed("Invalid token endpoint.")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = formURLEncodedBody(params)

        let (data, status) = try await transport.send(request)
        if status == 200, let decoded = try? JSONDecoder().decode(TokenResponse.self, from: data), !decoded.accessToken.isEmpty {
            return decoded
        }

        if let err = try? JSONDecoder().decode(OAuthErrorPayload.self, from: data) {
            if err.error == "invalid_grant" {
                throw GoogleDriveAuthError.sessionExpired
            }
            let detail = [err.error, err.errorDescription].compactMap { $0 }.joined(separator: ": ")
            throw GoogleDriveAuthError.tokenRequestFailed(detail)
        }
        throw GoogleDriveAuthError.tokenRequestFailed("HTTP \(status)")
    }

    private static func fetchUserEmail(accessToken: String, transport: any GoogleDriveHTTPTransport) async -> String? {
        struct UserInfo: Decodable {
            let email: String?
        }
        guard let url = URL(string: userInfoEndpoint) else { return nil }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, status) = try? await transport.send(request),
            status == 200,
            let info = try? JSONDecoder().decode(UserInfo.self, from: data)
        else {
            return nil
        }
        return info.email
    }

    private static func randomBase64URL(byteCount: Int) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for idx in bytes.indices {
                bytes[idx] = UInt8.random(in: 0...255)
            }
        }
        return base64URLString(Data(bytes))
    }

    private static func base64URLString(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}
