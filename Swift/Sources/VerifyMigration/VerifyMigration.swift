import Foundation
import MigrationSupport

@main
struct VerifyMigration {
  static func main() async {
    let result = await MigrationCommand.run(Array(CommandLine.arguments.dropFirst()))
    print(result.message)
    exit(result.status)
  }
}
