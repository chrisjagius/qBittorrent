import Foundation
import Testing

@testable import TorrentCore

struct ProfileTests {
  @Test func restart() async throws {
    let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let profile = LibraryProfile(
      settings: ["limit": "30"], categories: ["work"], tags: ["one"],
      queue: [
        .init(
          id: String(repeating: "a", count: 40), metadata: Data([1]), resume: Data([2]),
          category: "work", tags: ["one"])
      ])
    try await ProfileStore(url).save(profile)
    let reopened = try await ProfileStore(url).load()
    #expect(reopened == profile)
  }
}
extension ProfileTests {
  @Test(arguments: [false, true]) func copiedProfile(sqlite: Bool) async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = String(repeating: "62", count: 20)
    let resume =
      "d9:info-hash20:" + String(repeating: "b", count: 20)
      + "12:qBt-category4:work8:qBt-tagsl3:oneee"
    let source = root.appending(component: sqlite ? "copy.db" : id + ".fastresume")
    if sqlite {
      let process = Process()
      process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
      process.arguments = [
        source.path(percentEncoded: false),
        """
        CREATE TABLE meta(name TEXT, value BLOB);
        INSERT INTO meta VALUES ('version',10);
        CREATE TABLE torrents(torrent_id TEXT, queue_position INTEGER, category TEXT,tags TEXT,metadata BLOB,libtorrent_resume_data BLOB,stopped INTEGER);
        INSERT INTO torrents VALUES ('\(id)',1,'work','one',NULL,CAST('\(resume)' AS BLOB),1);
        """,
      ]
      try process.run()
      process.waitUntilExit()
      try #require(process.terminationStatus == 0)
    } else {
      try Data(resume.utf8).write(to: source)
    }
    let original = try Data(contentsOf: source)
    let store = root.appending(component: "profile")
    let unsupported = try await ProfileStore(store).importCopy(
      sqlite ? .sqlite(source) : .legacy(root))
    let profile = try await ProfileStore(store).load()
    let record = try #require(profile.queue.first)
    #expect(record.id == id)
    #expect(record.category == "work")
    #expect(record.tags == ["one"])
    #expect(record.resume == Data(resume.utf8))
    if sqlite {
      #expect(unsupported.isEmpty)
      #expect(record.imported?.stopped == true)
    }
    #expect(try Data(contentsOf: source) == original)
  }
}

extension ProfileTests {
  @Test func failedImportLeavesBothCopiesIntact() async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(component: String(repeating: "61", count: 20) + ".fastresume")
    let target = root.appending(component: "archive")
    let store = ProfileStore(target)
    try await store.save(.init(tags: ["previous"]))
    let before = try Data(contentsOf: target)
    let header = "d9:info-hash20:" + String(repeating: "a", count: 20)
    // The last input is valid. Its publication must still refuse an existing archive.
    for value in [
      "d", "d1:x999999999999999999999:a", header + "17:qBt-sslPrivateKey1:xe", header + "e",
    ] {
      let input = Data(value.utf8)
      try input.write(to: file)
      await #expect(throws: (any Error).self) {
        _ = try await store.importCopy(.legacy(root))
      }
      #expect(try Data(contentsOf: file) == input)
      #expect(try Data(contentsOf: target) == before)
    }
    try FileManager.default.removeItem(at: file)
    try FileManager.default.createSymbolicLink(at: file, withDestinationURL: target)
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await store.importCopy(.legacy(root))
    }
  }

  @Test func cancelledSaveLeavesArchiveIntact() async throws {
    let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let store = ProfileStore(url)
    let expected = LibraryProfile(tags: ["saved"])
    try await store.save(expected)
    let gate = AsyncStream.makeStream(of: Void.self)
    let task = Task {
      for await _ in gate.stream { break }
      try await store.save(.init())
    }
    task.cancel()
    gate.continuation.finish()
    await #expect(throws: CancellationError.self) { try await task.value }
    let actual = try await ProfileStore(url).load()
    #expect(actual == expected)
  }
}

extension ProfileTests {
  @Test func queueAndRollback() async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let ids = ["62", "61"].map { String(repeating: $0, count: 20) }
    let target = root.appending(component: "archive")
    let store = ProfileStore(target)
    try Data(ids.joined(separator: "\n").utf8).write(to: root.appending(component: "queue"))
    func valid(_ byte: String) -> Data {
      Data(("d9:info-hash20:" + String(repeating: byte, count: 20) + "11:qBt-stoppedi1ee").utf8)
    }
    for (id, byte) in zip(ids, ["b", "a"]) {
      try valid(byte).write(to: root.appending(component: id + ".fastresume"))
    }
    let last = root.appending(component: ids[1] + ".fastresume")
    try Data("d".utf8).write(to: last)
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await store.importCopy(.legacy(root))
    }
    #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
    try valid("a").write(to: last)
    let unsupported = try await store.importCopy(.legacy(root))
    #expect(unsupported == ["qBt-stopped"])
    let profile = try await ProfileStore(target).load()
    #expect(profile.queue.map(\.id) == ids)
    #expect(profile.queue.first?.fields["qBt-stopped"] == Data("i1e".utf8))
    #expect(profile.queue.first?.metadata == nil)
  }
}

extension ProfileTests {
  @Test func versionOneRestoresSQLiteOverridesWithoutRewriting() async throws {
    let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let id = String(repeating: "61", count: 20)
    let bytes = Data(("d9:info-hash20:" + String(repeating: "a", count: 20) + "6:pausedi0ee").utf8)
    let old = LibraryProfile.Record(
      id: id, resume: bytes, category: "work", tags: ["tag"],
      fields: [
        "stopped": Data("1".utf8), "comment": Data("note".utf8), "queue_position": Data("1".utf8),
      ])
    let input = try PropertyListEncoder().encode(
      ProfileStore.Archive(version: 1, profile: .init(queue: [old])))
    try input.write(to: url)
    let profile = try await ProfileStore(url).load()
    let record = try #require(profile.queue.first)
    #expect(record.imported?.stopped == true)
    #expect(record.imported?.comment == "note")
    #expect(record.category == old.category)
    #expect(record.tags == old.tags)
    #expect(try Data(contentsOf: url) == input)
  }

  @Test func rejectUnknownVersion() async throws {
    let url = URL.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: url) }
    let input = try PropertyListEncoder().encode(
      ProfileStore.Archive(version: 99, profile: .init()))
    try input.write(to: url)
    await #expect(throws: ProfileStore.Failure.unsupportedVersion) {
      _ = try await ProfileStore(url).load()
    }
    #expect(try Data(contentsOf: url) == input)
  }
}
