import Foundation
import ProbeSupport
import Testing

@Suite("Scoped folder access")
struct BookmarkTests {
  @Test("Invalid bookmarks fail before writing a fixture")
  func invalidBookmark() async {
    await #expect(throws: (any Error).self) {
      try await FolderAccess.run(bookmark: Data([0, 1, 2]))
    }
  }

  @Test("Refuse stale or revoked grants before starting the engine", arguments: [true, false])
  func revoked(stale: Bool) async {
    let folder = URL.temporaryDirectory
    await #expect(throws: FolderAccess.Failure.reselectDirectory) {
      try await FolderAccess.run(
        folder: folder, stale: stale,
        begin: { _ in
          #expect(!stale)
          return false
        })
    }
  }
}
