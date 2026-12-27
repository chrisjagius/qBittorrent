import Foundation
import SwiftData
import XCTest

private enum Original: VersionedSchema {
  static let versionIdentifier = Schema.Version(1, 0, 0)
  static var models: [any PersistentModel.Type] { [Transfer.self] }
  @Model final class Transfer {
    var position: Int
    var resume: Data
    init(position: Int, resume: Data) {
      self.position = position
      self.resume = resume
    }
  }
}

private enum Current: VersionedSchema {
  static let versionIdentifier = Schema.Version(2, 0, 0)
  static var models: [any PersistentModel.Type] { [Transfer.self] }
  @Model final class Transfer {
    var position: Int
    var resume: Data
    var category: String?
    init(position: Int, resume: Data) {
      self.position = position
      self.resume = resume
    }
  }
}

private enum Upgrade: SchemaMigrationPlan {
  static var schemas: [any VersionedSchema.Type] { [Original.self, Current.self] }
  static var stages: [MigrationStage] {
    [.lightweight(fromVersion: Original.self, toVersion: Current.self)]
  }
}

final class ProfileBenchmark: XCTestCase {
  func testMigration() throws {
    guard let count = Int(ProcessInfo.processInfo.environment["QBT_PROFILE_COUNT"] ?? ""), count > 0
    else { throw XCTSkip("Set QBT_PROFILE_COUNT to benchmark migration") }
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = ModelConfiguration(
      url: root.appending(component: "sample.store"), cloudKitDatabase: .none)
    try autoreleasepool {
      let store = try ModelContainer(
        for: Schema(versionedSchema: Original.self), configurations: [config])
      let context = ModelContext(store)
      for index in 0..<count {
        context.insert(
          Original.Transfer(
            position: index, resume: Data(repeating: UInt8(truncatingIfNeeded: index), count: 4096))
        )
      }
      try context.save()
    }
    let options = XCTMeasureOptions()
    options.iterationCount = 1
    measure(metrics: [XCTClockMetric()], options: options) {
      do {
        let store = try ModelContainer(
          for: Schema(versionedSchema: Current.self), migrationPlan: Upgrade.self,
          configurations: [config])
        let rows = try ModelContext(store).fetch(
          FetchDescriptor<Current.Transfer>(sortBy: [SortDescriptor(\.position)]))
        XCTAssertEqual(rows.count, count)
        for (index, row) in rows.enumerated() {
          XCTAssertEqual(row.position, index)
          XCTAssertEqual(row.resume, Data(repeating: UInt8(truncatingIfNeeded: index), count: 4096))
          XCTAssertNil(row.category)
        }
      } catch { XCTFail("Migration failed: \(error)") }
    }
  }
}
