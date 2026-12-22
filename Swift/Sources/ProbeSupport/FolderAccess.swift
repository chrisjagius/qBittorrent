import Foundation

/// Only use a grant for the lifetime of a transfer, including engine shutdown.
package enum FolderAccess {
  package enum Failure: Error { case reselectDirectory }

  package static func run(bookmark: Data) async throws -> TransferProbe {
    var stale = false
    let folder = try URL(
      resolvingBookmarkData: bookmark, options: [.withSecurityScope, .withoutUI, .withoutMounting],
      relativeTo: nil, bookmarkDataIsStale: &stale)
    return try await run(folder: folder, stale: stale) { $0.startAccessingSecurityScopedResource() }
  }

  package static func run(folder: URL, stale: Bool, begin: (URL) -> Bool) async throws
    -> TransferProbe
  {
    guard !stale, begin(folder) else { throw Failure.reselectDirectory }
    defer { folder.stopAccessingSecurityScopedResource() }
    return try await TransferProbe.run(in: folder)
  }
}
