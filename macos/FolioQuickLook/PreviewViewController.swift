import AppKit
import FolioEditor
import FolioModels
import PDFKit
import Quartz
import WebKit

@objc(FolioQuickLookPreviewViewController)
public final class PreviewViewController: NSViewController, QLPreviewingController, WKNavigationDelegate {
    private var preferences = FolioPreviewPreferences()
    private var scrollView: NSScrollView?
    private var textView: HybridMarkdownTextView?
    private var webView: WKWebView?
    private var pdfView: PDFView?
    private var lastStyledViewportWidth: CGFloat = 0
    private var currentDocumentContent: QuickLookDocumentContent?

    private var frameObserver: NSObjectProtocol?
    private var mediaLoadObserver: NSObjectProtocol?
    private var appearanceObservation: NSKeyValueObservation?

    private var pendingCompletion: ((Error?) -> Void)?
    private var webLoadTimeoutWorkItem: DispatchWorkItem?
    private var activeDriveTask: Task<Void, Never>?
    private var driveTransport: WebKitHTTPTransport?

    public override func loadView() {
        let rootView = NSView(frame: NSRect(x: 0, y: 0, width: 820, height: 680))
        rootView.wantsLayer = true
        self.view = rootView
    }

    isolated deinit {
        cleanupCurrentPreview()
    }

    nonisolated public func preparePreviewOfFile(
        at url: URL,
        completionHandler handler: @escaping (Error?) -> Void
    ) {
        nonisolated(unsafe) let completion = handler
        MainActor.assumeIsolated {
            preparePreviewOnMain(at: url, completionHandler: completion)
        }
    }

    @MainActor
    private func preparePreviewOnMain(
        at url: URL,
        completionHandler handler: @escaping (Error?) -> Void
    ) {
        cleanupCurrentPreview()
        loadViewIfNeeded()

        reloadPreferences()
        applyRootBackgroundColor()

        if GoogleDrivePreviewTarget.isGoogleDriveFile(url) {
            prepareGoogleDrivePreview(at: url, completionHandler: handler)
        } else {
            prepareDocumentPreview(at: url, completionHandler: handler)
        }
    }

    // MARK: - Preferences & Appearance

    private func reloadPreferences() {
        let hostBundleID = FolioPreviewPreferences.hostBundleIdentifier(
            forExtensionBundleIdentifier: Bundle.main.bundleIdentifier
        )
        let defaults = UserDefaults(suiteName: hostBundleID)
        preferences = FolioPreviewPreferences.load(
            from: defaults,
            systemIsDark: resolvedSystemIsDark()
        )
    }

    private func resolvedSystemIsDark() -> Bool {
        let appearance = isViewLoaded ? view.effectiveAppearance : NSAppearance.currentDrawing()
        return appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    private func applyRootBackgroundColor() {
        view.wantsLayer = true
        view.layer?.backgroundColor = preferences.theme.editorBackgroundNSColor.cgColor
    }

    private func observeSystemAppearance() {
        appearanceObservation = view.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.handleEffectiveAppearanceChanged()
            }
        }
    }

    private func handleEffectiveAppearanceChanged() {
        guard preferences.appearanceMode == .system else { return }
        let isDark = resolvedSystemIsDark()
        guard preferences.theme.isDark != isDark else { return }
        preferences.theme.isDark = isDark
        applyRootBackgroundColor()
        pdfView?.backgroundColor = preferences.theme.editorBackgroundNSColor
        if let scrollView, let textView {
            scrollView.backgroundColor = preferences.theme.editorBackgroundNSColor
            textView.backgroundColor = preferences.theme.editorBackgroundNSColor
            textView.currentTheme = preferences.theme
            restyleDocument(force: true)
        }
    }

    // MARK: - Google Drive Preview

    private func prepareGoogleDrivePreview(
        at url: URL,
        completionHandler handler: @escaping (Error?) -> Void
    ) {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            showMessage("Could not read this Google Drive shortcut file.")
            handler(nil)
            return
        }

        let resolved: ResolvedGoogleDriveShortcut
        do {
            resolved = try GoogleDrivePreviewTarget.parseShortcut(
                from: data,
                fileExtension: url.pathExtension
            )
        } catch {
            showMessage(error.localizedDescription)
            handler(nil)
            return
        }

        let hostBundleID = FolioPreviewPreferences.hostBundleIdentifier(
            forExtensionBundleIdentifier: Bundle.main.bundleIdentifier
        )
        let authStore = GoogleDriveAuthStore.forIdentity(FolioAppIdentity(bundleIdentifier: hostBundleID))

        if resolved.supportsPDFExport,
            let docID = resolved.docID,
            authStore.loadSession() != nil
        {
            self.pendingCompletion = handler
            activeDriveTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.loadAuthenticatedGoogleDrivePDF(
                    docID: docID,
                    resourceKey: resolved.resourceKey,
                    fallbackURL: resolved.previewURL,
                    authStore: authStore
                )
            }
            return
        }

        self.pendingCompletion = handler
        loadGoogleDriveWebPreview(url: resolved.previewURL)
    }

    private func loadAuthenticatedGoogleDrivePDF(
        docID: String,
        resourceKey: String?,
        fallbackURL: URL,
        authStore: GoogleDriveAuthStore
    ) async {
        let transport = WebKitHTTPTransport()
        self.driveTransport = transport
        defer {
            transport.invalidate()
            if self.driveTransport === transport {
                self.driveTransport = nil
            }
        }

        do {
            let pdfData: Data
            do {
                let token = try await GoogleDriveOAuth.validAccessToken(
                    store: authStore,
                    transport: transport
                )
                pdfData = try await GoogleDriveOAuth.exportPDF(
                    docID: docID,
                    resourceKey: resourceKey,
                    accessToken: token,
                    transport: transport
                )
            } catch GoogleDriveAuthError.unauthorized {
                let refreshedToken = try await GoogleDriveOAuth.validAccessToken(
                    store: authStore,
                    forceRefresh: true,
                    transport: transport
                )
                pdfData = try await GoogleDriveOAuth.exportPDF(
                    docID: docID,
                    resourceKey: resourceKey,
                    accessToken: refreshedToken,
                    transport: transport
                )
            }

            guard !Task.isCancelled else { return }
            if let document = PDFDocument(data: pdfData) {
                let pdf = PDFView(frame: view.bounds)
                pdf.translatesAutoresizingMaskIntoConstraints = false
                pdf.autoScales = true
                pdf.displayMode = .singlePageContinuous
                pdf.displaysPageBreaks = true
                pdf.backgroundColor = preferences.theme.editorBackgroundNSColor
                pdf.document = document
                view.addSubview(pdf)
                NSLayoutConstraint.activate([
                    pdf.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                    pdf.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                    pdf.topAnchor.constraint(equalTo: view.topAnchor),
                    pdf.bottomAnchor.constraint(equalTo: view.bottomAnchor)
                ])
                self.pdfView = pdf
                observeSystemAppearance()
                finishPendingWebPreview(nil)
                return
            }
        } catch is CancellationError {
            return
        } catch GoogleDriveAuthError.sessionExpired {
            guard !Task.isCancelled else { return }
            showMessage("Google Drive session expired.\nOpen Folio → Settings → Editor to sign in again.")
            finishPendingWebPreview(nil)
            return
        } catch {
            // Fall through to public WKWebView preview.
        }

        guard !Task.isCancelled else { return }
        loadGoogleDriveWebPreview(url: fallbackURL)
    }

    private func loadGoogleDriveWebPreview(url previewURL: URL) {
        let config = WKWebViewConfiguration()
        let web = WKWebView(frame: view.bounds, configuration: config)
        web.translatesAutoresizingMaskIntoConstraints = false
        web.navigationDelegate = self
        web.setValue(false, forKey: "drawsBackground")
        view.addSubview(web)
        NSLayoutConstraint.activate([
            web.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            web.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            web.topAnchor.constraint(equalTo: view.topAnchor),
            web.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
        self.webView = web

        let timeoutItem = DispatchWorkItem { [weak self] in
            self?.finishPendingWebPreview(nil)
        }
        self.webLoadTimeoutWorkItem = timeoutItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 8.0, execute: timeoutItem)

        web.load(URLRequest(url: previewURL))
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishPendingWebPreview(nil)
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        handleWebLoadError(error)
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        handleWebLoadError(error)
    }

    private func handleWebLoadError(_ error: Error) {
        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            return
        }
        webView?.removeFromSuperview()
        webView = nil
        showMessage("Unable to load Google Drive preview.\nMake sure link sharing is enabled and you are online.")
        finishPendingWebPreview(nil)
    }

    private func finishPendingWebPreview(_ error: Error?) {
        webLoadTimeoutWorkItem?.cancel()
        webLoadTimeoutWorkItem = nil
        guard let completion = pendingCompletion else { return }
        pendingCompletion = nil
        completion(error)
    }

    // MARK: - Markdown / LaTeX / BibTeX Preview

    private func prepareDocumentPreview(
        at url: URL,
        completionHandler handler: @escaping (Error?) -> Void
    ) {
        let content: QuickLookDocumentContent
        do {
            content = try QuickLookDocumentLoader.loadDocument(at: url)
        } catch {
            showMessage(error.localizedDescription)
            handler(nil)
            return
        }
        currentDocumentContent = content

        let scroll = NSScrollView(frame: view.bounds)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = true
        scroll.backgroundColor = preferences.theme.editorBackgroundNSColor
        scroll.postsFrameChangedNotifications = true

        let textStorage = NSTextStorage()
        let layoutManager = WideBlockLayoutManager()
        textStorage.addLayoutManager(layoutManager)

        let textContainer = WideBlockTextContainer(
            containerSize: NSSize(width: 720, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = false
        textContainer.lineFragmentPadding = 0
        layoutManager.addTextContainer(textContainer)

        let tv = HybridMarkdownTextView(frame: .zero, textContainer: textContainer)
        layoutManager.delegate = tv.softLineBreakLayoutDelegate
        tv.minSize = NSSize(width: 0, height: 400)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        tv.importsGraphics = false
        tv.drawsBackground = true
        tv.backgroundColor = preferences.theme.editorBackgroundNSColor
        tv.currentTheme = preferences.theme
        tv.typographySettings = preferences.typography

        // Keep a trailing blank line so the selection sits outside document lines and every line renders prettily.
        tv.string = content.text.hasSuffix("\n\n") ? content.text : content.text + "\n\n"
        scroll.documentView = tv

        view.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: view.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])

        self.scrollView = scroll
        self.textView = tv

        restyleDocument(force: true)
        scroll.contentView.scroll(to: .zero)
        scroll.reflectScrolledClipView(scroll.contentView)

        frameObserver = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification,
            object: scroll,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.restyleDocument(force: false)
            }
        }

        mediaLoadObserver = NotificationCenter.default.addObserver(
            forName: FolioMediaImageCache.imageDidLoadNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.restyleDocument(force: true)
            }
        }

        observeSystemAppearance()
        handler(nil)
    }

    private func restyleDocument(force: Bool) {
        guard let scrollView, let textView, let storage = textView.textStorage, let content = currentDocumentContent else {
            return
        }
        let rawWidth = scrollView.contentView.bounds.width > 0 ? scrollView.contentView.bounds.width : view.bounds.width
        let viewportWidth = max(320.0, rawWidth)
        if !force, abs(viewportWidth - lastStyledViewportWidth) <= 1.0 {
            return
        }
        lastStyledViewportWidth = viewportWidth

        let maxWrite = preferences.typography.maxColumnWidth
        let horizontalPad = max(40.0, floor((viewportWidth - maxWrite) / 2.0))
        let proseWidth = max(200.0, viewportWidth - horizontalPad * 2.0)

        textView.textContainerInset = NSSize(width: 40.0, height: 36.0)
        textView.horizontalColumnInset = horizontalPad
        textView.proseColumnWidth = proseWidth
        textView.frame.size.width = viewportWidth
        textView.textContainer?.containerSize = NSSize(width: proseWidth, height: CGFloat.greatestFiniteMagnitude)

        let caret = NSRange(location: storage.length, length: 0)
        let analysis = MarkdownLiveStyler.applyStyles(
            to: storage,
            theme: preferences.theme,
            typography: preferences.typography,
            sourceCodeMode: false,
            focusMode: false,
            selectedRange: caret,
            containerWidth: proseWidth,
            prettyMode: true,
            baseDirectoryURL: content.baseDirectoryURL,
            textAlignment: preferences.textAlignment.nsAlignment,
            fileURL: content.documentURL,
            tableLayoutMode: preferences.tableLayoutMode,
            tableLayoutOverrides: [:]
        )
        textView.lineDecorations = analysis.decorations
        textView.needsDisplay = true
    }

    // MARK: - Helpers

    private func showMessage(_ message: String) {
        let label = NSTextField(wrappingLabelWithString: message)
        label.translatesAutoresizingMaskIntoConstraints = false
        label.alignment = .center
        label.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        label.textColor = preferences.theme.secondaryTextNSColor
        view.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            label.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -64)
        ])
    }

    private func cleanupCurrentPreview() {
        activeDriveTask?.cancel()
        activeDriveTask = nil
        driveTransport?.invalidate()
        driveTransport = nil
        webLoadTimeoutWorkItem?.cancel()
        webLoadTimeoutWorkItem = nil
        pendingCompletion = nil

        if let frameObserver {
            NotificationCenter.default.removeObserver(frameObserver)
            self.frameObserver = nil
        }
        if let mediaLoadObserver {
            NotificationCenter.default.removeObserver(mediaLoadObserver)
            self.mediaLoadObserver = nil
        }
        appearanceObservation?.invalidate()
        appearanceObservation = nil

        scrollView?.removeFromSuperview()
        scrollView = nil
        textView = nil
        pdfView?.removeFromSuperview()
        pdfView = nil
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        currentDocumentContent = nil
        lastStyledViewportWidth = 0

        if isViewLoaded {
            for subview in view.subviews {
                subview.removeFromSuperview()
            }
        }
    }
}
