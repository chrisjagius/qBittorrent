import AppKit
import ProbeSupport

@main
struct SandboxProbe {
  enum Failure: Error { case cancelled, unknownCommand, missingSandbox }

  @MainActor
  static func main() async {
    do {
      guard ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] != nil else {
        throw Failure.missingSandbox
      }
      let store = URL.applicationSupportDirectory.appending(path: "probe.bookmark")
      let result: TransferProbe
      switch CommandLine.arguments.dropFirst().first {
      case nil:
        result = try await TransferProbe.run(in: .temporaryDirectory)
      case "--choose", "--receive":
        let folder: URL
        if CommandLine.arguments[1] == "--choose" {
          let app = NSApplication.shared
          app.setActivationPolicy(.regular)
          app.finishLaunching()
          app.activate()
          let panel = NSOpenPanel()
          panel.canChooseDirectories = true
          panel.canChooseFiles = false
          panel.message = "Choose an empty test folder for a temporary 1 MiB loopback transfer."
          guard panel.runModal() == .OK, let chosen = panel.url else { throw Failure.cancelled }
          folder = chosen
        } else {
          // Test harness passes an implicit grant on stdin. Only the app can
          // persist the explicit security-scoped bookmark used on the next launch.
          var stale = false
          folder = try URL(
            resolvingBookmarkData: FileHandle.standardInput.readDataToEndOfFile(),
            options: [.withoutUI, .withoutMounting], relativeTo: nil, bookmarkDataIsStale: &stale)
          guard !stale else { throw FolderAccess.Failure.reselectDirectory }
        }
        defer { folder.stopAccessingSecurityScopedResource() }
        let bookmark = try folder.bookmarkData(options: .withSecurityScope)
        result = try await TransferProbe.run(in: folder)
        try FileManager.default.createDirectory(
          at: .applicationSupportDirectory, withIntermediateDirectories: true)
        try bookmark.write(to: store, options: .atomic)
      case "--restore":
        result = try await FolderAccess.run(bookmark: Data(contentsOf: store))
      case "--forget":
        try FileManager.default.removeItem(at: store)
        return
      default:
        throw Failure.unknownCommand
      }
      print(
        "Sandbox verified \(result.verifiedBytes) bytes, restored \(result.restoredPieces) pieces.")
    } catch {
      // Never emit a selected path or bookmark in diagnostics.
      let failure = error as NSError
      print("Probe failed: \(failure.domain) (\(failure.code))")
      exit(EXIT_FAILURE)
    }
  }
}
