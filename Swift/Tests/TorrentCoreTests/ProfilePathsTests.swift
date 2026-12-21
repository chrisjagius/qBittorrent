import Foundation
import Testing
import TorrentCore

@Suite("Profile isolation")
struct ProfilePathsTests {
  @Test("Metadata and resume files stay under the supplied profile")
  func separateDirectories() throws {
    let root = URL.temporaryDirectory.appending(
      component: UUID().uuidString, directoryHint: .isDirectory)
    let profile = try #require(ProfilePaths(root: root))

    #expect(profile.torrents == root.appending(path: "Torrents/"))
    #expect(profile.resumeData == root.appending(path: "ResumeData/"))
    #expect(!FileManager.default.fileExists(atPath: root.path()))
  }

  @Test(
    "A profile requires an absolute file URL",
    arguments: ["https://example.invalid/profile/", "profile", "file:relative"]
  )
  func rejectsInvalidRoot(_ input: String) throws {
    let root = try #require(URL(string: input))
    #expect(ProfilePaths(root: root) == nil)
  }
}
