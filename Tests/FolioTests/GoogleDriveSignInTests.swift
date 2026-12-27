import Folio
import FolioModels
import XCTest

final class GoogleDriveSignInTests: XCTestCase {
    func testParseLoopbackCallbackRequest() {
        let valid = "GET /oauth2/callback?code=auth-code-123&state=st-456 HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n"
        XCTAssertEqual(
            GoogleDriveBrowserSignIn.parseLoopbackCallbackRequest(valid),
            .success(.init(code: "auth-code-123", state: "st-456"))
        )

        let denied = "GET /oauth2/callback?error=access_denied&state=st-456 HTTP/1.1\r\n\r\n"
        XCTAssertEqual(
            GoogleDriveBrowserSignIn.parseLoopbackCallbackRequest(denied),
            .failure(.oauthError("access_denied"))
        )

        let missingParams = "GET /oauth2/callback?state=st-456 HTTP/1.1\r\n\r\n"
        XCTAssertEqual(
            GoogleDriveBrowserSignIn.parseLoopbackCallbackRequest(missingParams),
            .failure(.callbackMismatch)
        )
    }
}
