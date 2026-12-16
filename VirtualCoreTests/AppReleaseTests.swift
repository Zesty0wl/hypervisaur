import Foundation
import Testing
import BuddyFoundation
@testable import VirtualCore

struct AppReleaseTests {
    private func decode(_ json: String) throws -> AppRelease {
        try JSONDecoder().decode(AppRelease.self, from: Data(json.utf8))
    }

    @Test func releasesAreReadFromGitHub() throws {
        let release = try decode("""
        {
            "tag_name": "v0.10.2",
            "name": "Hypervisaur 0.10.2",
            "html_url": "https://github.com/Zesty0wl/hypervisaur/releases/tag/v0.10.2",
            "draft": false,
            "prerelease": false
        }
        """)

        #expect(release.version == SoftwareVersion(major: 0, minor: 10, patch: 2))
        #expect(release.name == "Hypervisaur 0.10.2")
        #expect(release.pageURL == URL(string: "https://github.com/Zesty0wl/hypervisaur/releases/tag/v0.10.2"))
    }

    @Test func versionsAreComparedAsNumbers() throws {
        let release = try decode(#"{"tag_name": "v0.10.0", "name": "", "html_url": "https://github.com/Zesty0wl/hypervisaur/releases/tag/v0.10.0"}"#)

        #expect(release.version > SoftwareVersion(major: 0, minor: 9, patch: 0))
        #expect(!(release.version > SoftwareVersion(major: 0, minor: 10, patch: 0)))
        #expect(release.name == "Hypervisaur 0.10.0")
    }

    @Test func installerPackageIsFoundAmongAssets() throws {
        let release = try decode("""
        {
            "tag_name": "v0.11.0",
            "name": "Hypervisaur 0.11.0",
            "html_url": "https://github.com/Zesty0wl/hypervisaur/releases/tag/v0.11.0",
            "assets": [
                {"name": "QEMU-sources.tar", "digest": "sha256:11", "browser_download_url": "https://github.com/QEMU-sources.tar"},
                {"name": "Hypervisaur-0.11.0.pkg", "digest": "sha256:AB12", "browser_download_url": "https://github.com/Hypervisaur-0.11.0.pkg"}
            ]
        }
        """)

        #expect(release.package == AppRelease.Package(url: URL(string: "https://github.com/Hypervisaur-0.11.0.pkg")!, sha256: "ab12"))
    }

    @Test(arguments: [#"null"#, #""md5:11""#]) func packagesWithoutAChecksumArentUsed(digest: String) throws {
        let release = try decode("""
        {
            "tag_name": "v0.11.0",
            "html_url": "https://github.com/Zesty0wl/hypervisaur/releases/tag/v0.11.0",
            "assets": [{"name": "Hypervisaur.pkg", "digest": \(digest), "browser_download_url": "https://github.com/Hypervisaur.pkg"}]
        }
        """)

        #expect(release.package == nil)
    }

    @Test func tagsThatArentVersionsAreRejected() {
        #expect(throws: DecodingError.self) {
            try decode(#"{"tag_name": "nightly", "name": "Nightly", "html_url": "https://github.com/Zesty0wl/hypervisaur/releases/tag/nightly"}"#)
        }
    }
}
