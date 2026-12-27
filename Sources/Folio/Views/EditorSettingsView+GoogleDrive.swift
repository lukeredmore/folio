import AppKit
import FolioModels
import Observation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
@Observable
final class GoogleDriveQuickLookAuthController {
    var clientID: String = ""
    var clientSecret: String = ""
    var session: GoogleDriveOAuthSession?
    var isSigningIn: Bool = false
    var errorMessage: String?

    @ObservationIgnored private let store: GoogleDriveAuthStore
    @ObservationIgnored private var signInController: GoogleDriveBrowserSignIn?

    init(store: GoogleDriveAuthStore = .forIdentity(.current)) {
        self.store = store
        if let config = store.loadClientConfig() {
            self.clientID = config.clientID
            self.clientSecret = config.clientSecret
        }
        self.session = store.loadSession()
    }

    func importCredentialsJSON() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json]
        panel.prompt = "Import OAuth JSON"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        do {
            let data = try Data(contentsOf: url)
            let config = try GoogleDriveOAuthClientConfig.parseGoogleCredentialsJSON(data)
            try store.saveClientConfig(config)
            clientID = config.clientID
            clientSecret = config.clientSecret
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func persistClientConfig() {
        let trimmedID = clientID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else { return }
        let config = GoogleDriveOAuthClientConfig(
            clientID: trimmedID,
            clientSecret: clientSecret.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        try? store.saveClientConfig(config)
    }

    func startSignIn() {
        guard !isSigningIn else { return }
        errorMessage = nil
        isSigningIn = true

        let config = GoogleDriveOAuthClientConfig(
            clientID: clientID,
            clientSecret: clientSecret
        )
        let browserSignIn = GoogleDriveBrowserSignIn()
        signInController = browserSignIn

        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.isSigningIn = false
                self.signInController = nil
            }
            do {
                let newSession = try await browserSignIn.signIn(client: config, store: self.store)
                self.session = newSession
                self.errorMessage = nil
            } catch GoogleDriveAuthError.cancelled {
                self.errorMessage = nil
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    func cancelSignIn() {
        signInController?.cancel()
    }

    func signOut() {
        do {
            try store.clearSession()
            session = nil
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct GoogleDriveQuickLookSettingsCard: View {
    @State private var controller = GoogleDriveQuickLookAuthController()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let session = controller.session {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.system(size: 12))
                    Text(session.accountEmail.map { "Signed in as \($0)" } ?? "Signed in to Google Drive")
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Sign Out") {
                        controller.signOut()
                    }
                    .controlSize(.small)
                }
            } else {
                HStack(spacing: 8) {
                    Text("Desktop OAuth Client")
                        .font(.system(size: 12, weight: .medium))
                    Spacer()
                    Button("Import OAuth JSON…") {
                        controller.importCredentialsJSON()
                    }
                    .controlSize(.small)
                }

                TextField("Google OAuth Client ID", text: $controller.clientID)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .onChange(of: controller.clientID) { _, _ in
                        controller.persistClientConfig()
                    }

                SecureField("Client Secret (optional for PKCE)", text: $controller.clientSecret)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .onChange(of: controller.clientSecret) { _, _ in
                        controller.persistClientConfig()
                    }

                HStack(spacing: 8) {
                    if controller.isSigningIn {
                        Button("Cancel Sign-In") {
                            controller.cancelSignIn()
                        }
                        .controlSize(.small)
                        ProgressView()
                            .controlSize(.small)
                        Text("Waiting for browser…")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    } else {
                        Button("Sign in with Browser") {
                            controller.startSignIn()
                        }
                        .controlSize(.small)
                        .disabled(controller.clientID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }

            if let errorMessage = controller.errorMessage, !errorMessage.isEmpty {
                Text(errorMessage)
                    .font(.system(size: 10.5))
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text(
                "Uses your default browser to authorize read-only Google Drive access so Quick Look renders private Docs, Sheets, Slides, and Drawings as native PDFs. Public link-shared files work without signing in."
            )
            .font(.system(size: 10.5))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension EditorSettingsView {
    @ViewBuilder
    var googleDriveQuickLookSection: some View {
        settingsCard(title: "GOOGLE DRIVE QUICK LOOK") {
            GoogleDriveQuickLookSettingsCard()
        }
    }
}
