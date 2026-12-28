import FolioModels
import Foundation
import WebKit

/// Routes Google Drive OAuth and PDF export requests through `WKWebView`'s sandboxed
/// `com.apple.WebKit.Networking` XPC service, because Apple's `quicklook-preview` sandbox
/// blocks direct `URLSession` DNS/outbound connections from the `.appex` process itself.
@MainActor
public final class WebKitHTTPTransport: NSObject, GoogleDriveHTTPTransport, WKNavigationDelegate {
    private var webView: WKWebView?
    private var isLoaded = false
    private var readyContinuations: [CheckedContinuation<Void, Error>] = []

    public override init() {
        super.init()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let web = WKWebView(frame: .zero, configuration: config)
        web.navigationDelegate = self
        self.webView = web
        web.loadHTMLString(
            "<!doctype html><html><body></body></html>",
            baseURL: URL(string: "https://folio.local/")
        )
    }

    public func invalidate() {
        let pending = readyContinuations
        readyContinuations.removeAll()
        for cont in pending {
            cont.resume(throwing: CancellationError())
        }
        webView?.navigationDelegate = nil
        webView = nil
    }

    public nonisolated func send(_ request: URLRequest) async throws -> (Data, Int) {
        guard let url = request.url?.absoluteString else {
            throw GoogleDriveAuthError.exportFailed(0, "Missing request URL.")
        }
        let method = request.httpMethod ?? "GET"
        let headers = request.allHTTPHeaderFields ?? [:]
        let bodyText = request.httpBody.flatMap { String(data: $0, encoding: .utf8) }
        return try await sendOnMain(url: url, method: method, headers: headers, bodyText: bodyText)
    }

    private func sendOnMain(
        url: String,
        method: String,
        headers: [String: String],
        bodyText: String?
    ) async throws -> (Data, Int) {
        try await waitUntilReady()
        guard let webView else {
            throw CancellationError()
        }

        var args: [String: Any] = [
            "url": url,
            "method": method,
            "headers": headers
        ]
        if let bodyText {
            args["body"] = bodyText
        }

        let script = """
            const init = { method, headers };
            if (typeof body === "string") {
                init.body = body;
            }
            const resp = await fetch(url, init);
            const buf = await resp.arrayBuffer();
            const bytes = new Uint8Array(buf);
            let binary = "";
            const chunk = 0x8000;
            for (let i = 0; i < bytes.length; i += chunk) {
                binary += String.fromCharCode(...bytes.subarray(i, i + chunk));
            }
            return { status: resp.status, bodyBase64: btoa(binary) };
            """

        let rawResult = try await webView.callAsyncJavaScript(
            script,
            arguments: args,
            in: nil,
            contentWorld: .page
        )
        guard let dict = rawResult as? [String: Any],
            let status = dict["status"] as? Int,
            let bodyBase64 = dict["bodyBase64"] as? String,
            let data = Data(base64Encoded: bodyBase64)
        else {
            throw GoogleDriveAuthError.exportFailed(0, "Unexpected WebKit fetch bridge response.")
        }
        return (data, status)
    }

    private func waitUntilReady() async throws {
        if isLoaded { return }
        guard webView != nil else { throw CancellationError() }
        try await withCheckedThrowingContinuation { cont in
            readyContinuations.append(cont)
        }
    }

    public func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoaded = true
        let pending = readyContinuations
        readyContinuations.removeAll()
        for cont in pending {
            cont.resume()
        }
    }

    public func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let pending = readyContinuations
        readyContinuations.removeAll()
        for cont in pending {
            cont.resume(throwing: error)
        }
    }

    public func webView(
        _ webView: WKWebView,
        didFailProvisionalNavigation navigation: WKNavigation!,
        withError error: Error
    ) {
        let pending = readyContinuations
        readyContinuations.removeAll()
        for cont in pending {
            cont.resume(throwing: error)
        }
    }
}
