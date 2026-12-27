import Foundation
import Testing

@testable import MigrationSupport

@Suite("Migration verifier command")
struct MigrationCommandTests {
  @Test func help() async {
    let result = await MigrationCommand.run(["--help"])
    #expect(result.status == 0)
    #expect(result.message.contains("--legacy"))
    #expect(result.message.contains("--sqlite"))
    #expect(result.message.contains("--config"))
    #expect(result.message.contains("copy"))
  }

  @Test(arguments: [
    [], ["--sqlite"], ["--config", "secret"], ["--legacy", ""],
    ["--legacy", "secret", "--sqlite", "secret"],
    ["--legacy", "secret", "--legacy", "secret"],
    ["--unknown", "secret"], ["--sqlite", "--config"],
    ["--legacy", "secret", "--config", "secret", "--config", "secret"],
  ])
  func usage(_ arguments: [String]) async {
    let result = await MigrationCommand.run(arguments)
    #expect(result.status == 2)
    #expect(!result.message.contains("secret"))
  }

  @Test func unreadableSource() async {
    let missing = URL.temporaryDirectory.appending(component: UUID().uuidString)
    let result = await MigrationCommand.run(["--legacy", missing.path(percentEncoded: false)])
    #expect(result.status == 1)
    #expect(result.message.contains("FAIL"))
    #expect(!result.message.contains(missing.lastPathComponent))
  }
}
