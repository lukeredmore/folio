import XCTest
@testable import FolioModels
@testable import FolioWorkspace

final class RemoteFileMountTargetPathTests: XCTestCase {
    private func fileMount() throws -> RemoteMountSpec {
        try RemoteMountSpec.parse(connectionString: "ops@prod:/srv/docs/operations.md", targetKind: .file)
    }

    func testFileMountOwnNameTargetsTheRemoteFile() throws {
        let mount = try fileMount()
        XCTAssertEqual(SSHRemoteTransport.remoteTargetPath(relativePath: "", for: mount), "/srv/docs/operations.md")
        XCTAssertEqual(
            SSHRemoteTransport.remoteTargetPath(relativePath: "operations.md", for: mount),
            "/srv/docs/operations.md"
        )
    }

    func testFileMountCompanionCommentsTargetSiblingNotTheDocument() throws {
        let mount = try fileMount()
        XCTAssertEqual(
            SSHRemoteTransport.remoteTargetPath(relativePath: "operations.comments.folio.md", for: mount),
            "/srv/docs/operations.comments.folio.md"
        )
    }

    func testFolderMountJoinsRelativePath() throws {
        let mount = try RemoteMountSpec.parse(connectionString: "ops@prod:/srv/docs", targetKind: .folder)
        XCTAssertEqual(
            SSHRemoteTransport.remoteTargetPath(relativePath: "/notes/a.md", for: mount),
            "/srv/docs/notes/a.md"
        )
    }
}
