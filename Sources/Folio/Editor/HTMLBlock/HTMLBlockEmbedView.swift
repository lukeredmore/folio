import AppKit
import WebKit

/// A live wiki embed: a web page that loads with the session cookie file over its placeholder in
/// an `HTMLBlockWebView`.
///
/// It is a top-level web view, not an iframe, so the session cookies are first-party and WebKit's
/// third-party cookie blocking does not apply. Only trusted `https` pages load; links that open
/// a new window open in the browser.
@MainActor
final class HTMLBlockEmbedView: WKWebView, WKNavigationDelegate, WKUIDelegate {

    let embedURL: URL
    private var loadTask: Task<Void, Never>?

    init(url: URL) {
        embedURL = url
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = FolioEmbedDataStore.store
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = false
        super.init(frame: .zero, configuration: configuration)
        navigationDelegate = self
        uiDelegate = self
        allowsBackForwardNavigationGestures = false
        allowsLinkPreview = false
        underPageBackgroundColor = .clear
        loadTask = Task { @MainActor [weak self] in
            await FolioEmbedDataStore.prepare()
            guard let self, !Task.isCancelled else { return }
            self.load(URLRequest(url: url))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func tearDown() {
        loadTask?.cancel()
        loadTask = nil
        navigationDelegate = nil
        uiDelegate = nil
        stopLoading()
        removeFromSuperview()
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        let scheme = navigationAction.request.url?.scheme?.lowercased() ?? ""
        return ["https", "http", "about", "blob", "data"].contains(scheme) ? .allow : .cancel
    }

    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if let url = navigationAction.request.url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        load(URLRequest(url: embedURL))
    }
}
