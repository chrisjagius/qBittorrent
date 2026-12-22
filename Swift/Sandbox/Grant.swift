import Foundation

// Run as a separate process for a disposable, explicitly supplied test folder.
// Pipe directly to SandboxProbe --receive. Never log or save the grant.
guard CommandLine.arguments.count == 2 else { exit(EXIT_FAILURE) }
let directory = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
guard
  try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)).isEmpty
else {
  throw CocoaError(.fileWriteFileExists)
}
let bookmark = try directory.bookmarkData(options: [])
try FileHandle.standardOutput.write(contentsOf: bookmark)
