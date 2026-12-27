import AppKit
import FolioModels
import Foundation
import Network

@MainActor
public final class GoogleDriveBrowserSignIn {
    public struct CallbackResult: Equatable, Sendable {
        public let code: String
        public let state: String

        public init(code: String, state: String) {
            self.code = code
            self.state = state
        }
    }

    private var listener: NWListener?
    private var continuation: CheckedContinuation<CallbackResult, Error>?
    private var timeoutTask: Task<Void, Never>?
    private var activeRedirectURI: String = ""

    public init() {}

    public func cancel() {
        timeoutTask?.cancel()
        timeoutTask = nil
        listener?.cancel()
        listener = nil
        if let cont = continuation {
            continuation = nil
            cont.resume(throwing: GoogleDriveAuthError.cancelled)
        }
    }

    public func signIn(
        client: GoogleDriveOAuthClientConfig,
        store: GoogleDriveAuthStore = .forIdentity(.current)
    ) async throws -> GoogleDriveOAuthSession {
        let trimmedID = client.clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            throw GoogleDriveAuthError.invalidClientConfig
        }
        let cleanClient = GoogleDriveOAuthClientConfig(
            clientID: trimmedID,
            clientSecret: client.clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        )

        let pkce = GoogleDriveOAuth.makePKCEPair()
        let state = GoogleDriveOAuth.makeRandomState()

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let nwListener = try NWListener(using: params)
        self.listener = nwListener

        let (callback, redirectURI) = try await waitForLoopbackCallback(
            listener: nwListener,
            clientID: cleanClient.clientID,
            state: state,
            codeChallenge: pkce.challenge
        )

        guard callback.state == state else {
            throw GoogleDriveAuthError.callbackMismatch
        }

        let session = try await GoogleDriveOAuth.exchangeAuthorizationCode(
            code: callback.code,
            redirectURI: redirectURI,
            codeVerifier: pkce.verifier,
            client: cleanClient
        )
        try store.saveClientConfig(cleanClient)
        try store.saveSession(session)
        NSApp?.activate(ignoringOtherApps: true)
        return session
    }

    private func waitForLoopbackCallback(
        listener nwListener: NWListener,
        clientID: String,
        state: String,
        codeChallenge: String
    ) async throws -> (CallbackResult, String) {
        activeRedirectURI = ""

        let callbackResult: CallbackResult = try await withCheckedThrowingContinuation { cont in
            self.continuation = cont

            nwListener.stateUpdateHandler = { [weak self] newState in
                Task { @MainActor [weak self] in
                    guard let self, self.continuation != nil else { return }
                    switch newState {
                    case .ready:
                        guard let port = nwListener.port?.rawValue, port > 0 else {
                            self.finishWithError(GoogleDriveAuthError.tokenRequestFailed("Could not bind loopback port."))
                            return
                        }
                        let redirectURI = "http://127.0.0.1:\(port)/oauth2/callback"
                        self.activeRedirectURI = redirectURI
                        do {
                            let authURL = try GoogleDriveOAuth.authorizationURL(
                                clientID: clientID,
                                redirectURI: redirectURI,
                                state: state,
                                codeChallenge: codeChallenge
                            )
                            if !(NSWorkspace.shared.open(authURL)) {
                                self.finishWithError(
                                    GoogleDriveAuthError.tokenRequestFailed("Could not open system browser.")
                                )
                            }
                        } catch {
                            self.finishWithError(error)
                        }
                    case .failed(let error):
                        self.finishWithError(GoogleDriveAuthError.tokenRequestFailed(error.localizedDescription))
                    default:
                        break
                    }
                }
            }

            nwListener.newConnectionHandler = { [weak self] connection in
                connection.start(queue: .main)
                let owner = self
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16_384) { data, _, _, _ in
                    let raw = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
                    let parsed = Self.parseLoopbackCallbackRequest(raw)
                    let html: String
                    switch parsed {
                    case .success:
                        html = """
                            <!doctype html><html><body style="font-family:-apple-system,sans-serif;padding:48px;text-align:center">
                            <h2>Signed in to Folio</h2>
                            <p>You can close this tab and return to Folio.</p>
                            </body></html>
                            """
                    case .failure:
                        html = """
                            <!doctype html><html><body style="font-family:-apple-system,sans-serif;padding:48px;text-align:center">
                            <h2>Sign-in did not complete</h2>
                            <p>Return to Folio for details.</p>
                            </body></html>
                            """
                    }
                    let response =
                        "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nConnection: close\r\n\r\n\(html)"
                    connection.send(
                        content: Data(response.utf8),
                        completion: .contentProcessed { _ in
                            connection.cancel()
                        }
                    )
                    Task { @MainActor in
                        switch parsed {
                        case .success(let result):
                            owner?.finishWithSuccess(result)
                        case .failure(let error):
                            owner?.finishWithError(error)
                        }
                    }
                }
            }

            nwListener.start(queue: .main)

            self.timeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(180))
                self?.finishWithError(GoogleDriveAuthError.timeout)
            }
        }

        return (callbackResult, activeRedirectURI)
    }

    private func finishWithSuccess(_ result: CallbackResult) {
        timeoutTask?.cancel()
        timeoutTask = nil
        listener?.cancel()
        listener = nil
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(returning: result)
    }

    private func finishWithError(_ error: Error) {
        timeoutTask?.cancel()
        timeoutTask = nil
        listener?.cancel()
        listener = nil
        guard let cont = continuation else { return }
        continuation = nil
        cont.resume(throwing: error)
    }

    public nonisolated static func parseLoopbackCallbackRequest(
        _ rawRequest: String
    ) -> Result<CallbackResult, GoogleDriveAuthError> {
        guard let requestLine = rawRequest.split(whereSeparator: \.isNewline).first else {
            return .failure(.callbackMismatch)
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2,
            parts[0] == "GET",
            let components = URLComponents(string: "http://127.0.0.1\(parts[1])")
        else {
            return .failure(.callbackMismatch)
        }
        let queryItems = components.queryItems ?? []
        if let oauthError = queryItems.first(where: { $0.name == "error" })?.value, !oauthError.isEmpty {
            return .failure(.oauthError(oauthError))
        }
        guard let code = queryItems.first(where: { $0.name == "code" })?.value, !code.isEmpty,
            let state = queryItems.first(where: { $0.name == "state" })?.value, !state.isEmpty
        else {
            return .failure(.callbackMismatch)
        }
        return .success(CallbackResult(code: code, state: state))
    }
}
