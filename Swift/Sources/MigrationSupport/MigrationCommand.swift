import Foundation
import TorrentCore
import TorrentEngine

/// Offline verification of a supplied copy. Never print paths, field names or underlying errors.
package enum MigrationCommand {
  private static let usage = """
    verify-migration --legacy <BT_backup folder> [--config <settings folder>]
    verify-migration --sqlite <torrents.db file> [--config <settings folder>]

    Use a separate copy made after closing qBittorrent. Keep it private.
    This checks an interrupted import, a retry and two offline sessions.
    Download files are never opened. Only recorded progress is checked.
    """

  private static func parse(_ arguments: [String]) -> ProfileInput? {
    var options = arguments[...]
    var source: ProfileStore.ImportSource?
    var configuration: URL?
    while let option = options.popFirst() {
      guard let path = options.popFirst(), !path.isEmpty, !path.hasPrefix("--") else { return nil }
      switch option {
      case "--legacy" where source == nil:
        source = .legacy(URL(filePath: path, directoryHint: .isDirectory))
      case "--sqlite" where source == nil:
        source = .sqlite(URL(filePath: path, directoryHint: .notDirectory))
      case "--config" where configuration == nil:
        configuration = URL(filePath: path, directoryHint: .isDirectory)
      default: return nil
      }
    }
    guard let source else { return nil }
    return ProfileInput(source: source, configuration: configuration)
  }

  /// Exit status 0 means success or help, 1 means verification failed and 2 means invalid usage.
  package static func run(_ arguments: [String]) async -> (status: Int32, message: String) {
    if arguments == ["--help"] || arguments == ["-h"] { return (0, usage) }
    guard let input = parse(arguments) else { return (2, usage) }
    do {
      return (0, try await MigrationVerifier().verify(input))
    } catch {
      return (1, "FAIL  " + diagnostic(error))
    }
  }

  private static func diagnostic(_ error: any Error) -> String {
    switch error {
    case let failure as VerificationFailure:
      failure.message
    case ProfileInput.Failure.unsafePath:
      "Use ordinary files in a separate folder without symbolic or hard links."
    case ProfileInput.Failure.pendingTransaction:
      "SQLite has a pending WAL or journal. Close qBittorrent and make a fresh consistent copy."
    case ProfileInput.Failure.invalidDatabase:
      "Cannot read the SQLite torrent table. Check the copied database."
    case ProfileInput.Failure.invalidRecordID:
      "A record identifier is invalid or duplicated."
    case ProfileInput.Failure.emptyProfile:
      "No torrents found. Check the copied BT_backup folder or database."
    case ProfileInput.Failure.emptyConfiguration:
      "No supported settings found. Check the copied settings folder or omit --config."
    case ProfileStore.Failure.unsupportedVersion:
      "Unsupported profile schema version."
    case ProfileStore.Failure.invalidRecord:
      "Import rejected a record or setting. Check the copy for invalid data or embedded private keys."
    case is EngineError, is SessionError:
      "Native restore or checkpoint failed. Check the copied metadata and resume data."
    default:
      "Cannot read the copy or write temporary files. Check permissions and free disk space."
    }
  }
}
