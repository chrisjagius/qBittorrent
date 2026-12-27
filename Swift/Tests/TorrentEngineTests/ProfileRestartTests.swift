import Foundation
import ProbeSupport
import Testing
import TorrentCore
import TorrentEngine

@Suite("Copied profiles in managed sessions", .timeLimit(.minutes(1)))
struct ProfileRestartTests {
  @Test("Import, restart, edit, save and reopen with no network", arguments: [false, true])
  func roundTrip(sqlite: Bool) async throws {
    try await CopiedLibrary().run(sqlite: sqlite)
  }
}

private actor CopiedLibrary {
  // Fixture generation and byte comparisons run on a dedicated, retained queue.
  private let executor = DispatchSerialQueue(label: "TorrentEngineTests.profile")
  nonisolated var unownedExecutor: UnownedSerialExecutor {
    unsafe executor.asUnownedSerialExecutor()
  }

  private let files = FileManager.default
  private let root = URL.temporaryDirectory.resolvingSymlinksInPath().appending(
    component: UUID().uuidString)
  private var copy: URL { root.appending(component: "copy") }
  private var database: URL { copy.appending(component: "copy.db") }
  private var archive: URL { root.appending(component: "archive") }

  func run(sqlite: Bool) async throws {
    try files.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? files.removeItem(at: root) }
    try files.createDirectory(at: copy, withIntermediateDirectories: false)
    let creator = TorrentSession.offline()
    let first = TorrentSession.offline()
    let second = TorrentSession.offline()
    do {
      try await exercise(sqlite: sqlite, creator: creator, first: first, second: second)
    } catch {
      await creator.shutdown()
      await first.shutdown()
      await second.shutdown()
      throw error
    }
    await second.shutdown()
  }

  private func exercise(
    sqlite: Bool, creator: TorrentSession, first: TorrentSession, second: TorrentSession
  ) async throws {
    var directories: [String: URL] = [:]
    for count in [2, 3] {
      let directory = root.appending(component: String(count))
      try files.createDirectory(at: directory, withIntermediateDirectories: false)
      let fixture = Fixture(pieceCount: count)
      let id = try await creator.add(.metadata(fixture.metadata), to: directory, stopped: true)
      try await creator.perform(.limits(download: 65536, upload: 32768), on: id)
      try await creator.perform(.priority(file: 0, .high), on: id)
      let record = try #require(try await creator.checkpoint().queue.last)
      directories[record.id] = directory
    }
    var records = try await creator.checkpoint().queue
    await creator.shutdown()
    // Both Qt writers move the info dictionary into separate metadata.
    // The two-piece fixture contains only that entry inside the outer d...e.
    let metadata = try #require(records.first?.metadata)
    let info = metadata.dropFirst().dropLast()
    let range = try #require(records[0].resume.range(of: info))
    records[0].resume.removeSubrange(range)
    // Populate a real two-piece download only after releasing the original engine.
    let payload = root.appending(path: "2/payload.bin")
    let expected = Fixture(pieceCount: 2).payload
    try expected.write(to: payload)
    let keys = records.reversed().map(\.id)
    try makeCopy(Array(records.reversed()), sqlite: sqlite)
    let original = try sourceBytes()
    let input: ProfileStore.ImportSource = sqlite ? .sqlite(database) : .legacy(copy)
    let cancelled = ProfileStore(archive) { staged, target in
      // Fail at publication, after the complete archive has reached disk.
      #expect(try Data(contentsOf: staged).isEmpty == false)
      #expect(!FileManager.default.fileExists(atPath: target.path(percentEncoded: false)))
      throw CancellationError()
    }
    let beforeImport = try files.contentsOfDirectory(atPath: root.path(percentEncoded: false))
      .sorted()
    do {
      _ = try await cancelled.importCopy(input, configuration: copy)
      Issue.record("Interrupted import committed an archive")
      return
    } catch is CancellationError {}
    #expect(
      try files.contentsOfDirectory(atPath: root.path(percentEncoded: false)).sorted()
        == beforeImport)
    #expect(try sourceBytes() == original)
    let store = ProfileStore(archive)
    let unsupported = try await store.importCopy(
      input, configuration: copy)
    #expect(unsupported.isEmpty)
    let imported = try await store.load()
    #expect(imported.queue.map(\.id) == keys)
    #expect(imported.categories == ["work"])
    #expect(imported.tags == ["extra", "tag"])
    #expect(imported.settings["BitTorrent/Session/MaxActiveDownloads"] == "4")
    // Simulate an unavailable volume on the second admission. The first
    // transfer must not remain active and the archive must stay retryable.
    let unavailable = TorrentSession.offline()
    var missing = directories
    let missingKey = try #require(keys.last)
    missing[missingKey] = root.appending(component: "unmounted")
    let before = try Data(contentsOf: archive)
    let inaccessible = missing
    do {
      try await store.restore(into: unavailable, directories: inaccessible)
      Issue.record("An absent directory was accepted")
    } catch {
      #expect(await unavailable.snapshot.torrents.isEmpty)
    }
    await unavailable.shutdown()
    #expect(try Data(contentsOf: archive) == before)
    #expect(try sourceBytes() == original)
    let reader = ProfileStore(archive)
    try await reader.restore(into: first, directories: directories)
    let torrents = await first.snapshot.torrents
    #expect(torrents.map(\.isStopped) == [true, true])
    #expect(torrents.map(\.category) == ["work", "work"])
    #expect(torrents.map(\.tags) == [["tag"], ["tag"]])
    #expect(torrents.map(\.downloadLimit) == [65536, 65536])
    #expect(torrents.map(\.uploadLimit) == [32768, 32768])
    #expect(torrents.flatMap(\.files).map(\.priority) == [.high, .high])
    let firstID = try #require(torrents.first?.id)
    try await first.perform(.limits(download: 1024, upload: 2048), on: firstID)
    try await first.move([firstID], .bottom)
    try await reader.save(first)
    await first.shutdown()
    let final = ProfileStore(archive)
    try await final.restore(into: second, directories: directories)
    let reopened = try await final.load()
    #expect(await second.snapshot.torrents.map(\.downloadLimit) == [65536, 1024])
    #expect(reopened.settings == imported.settings)
    #expect(reopened.tags == imported.tags)
    #expect(reopened.categoryOptions == imported.categoryOptions)
    #expect(reopened.queue.map(\.id) == Array(keys.reversed()))
    for (saved, old) in zip(reopened.queue, imported.queue.reversed()) {
      #expect(saved.imported == old.imported)
      #expect(saved.fields == old.fields)
      #expect(saved.originalResume == old.resume)
      #expect(saved.metadata == old.metadata)
      #expect(saved.tags == old.tags)
      #expect(saved.category == old.category)
    }
    let active = try #require(await second.snapshot.torrents.first?.id)
    try await second.perform(.start, on: active)
    while true {
      let event = try await second.nextEvent()
      if event == .finished(active) { break }
      guard event != .sessionFailure, event != .failed(active) else {
        throw EngineError.nativeFailure
      }
    }
    #expect(
      await second.snapshot.torrents.first(where: { $0.id == active })?.completedBytes
        == Int64(expected.count))
    #expect(try Data(contentsOf: payload) == expected)
    #expect(try sourceBytes() == original)
  }

  private func sourceBytes() throws -> [String: Data] {
    let names = try files.contentsOfDirectory(atPath: copy.path(percentEncoded: false))
    return try Dictionary(
      uniqueKeysWithValues: names.map { ($0, try Data(contentsOf: copy.appending(component: $0))) })
  }

  private func makeCopy(_ records: [LibraryProfile.Record], sqlite: Bool) throws {
    let ini = #"""
      [BitTorrent]
      Session\MaxActiveDownloads=4
      Session\Tags=extra
      """#
    try Data(ini.utf8).write(to: copy.appending(component: "qBittorrent.ini"))
    try Data(#"{"work":{"save_path":"","download_path":null}}"#.utf8).write(
      to: copy.appending(component: "categories.json"))
    if !sqlite {
      try Data(records.map(\.id).joined(separator: "\n").utf8).write(
        to: copy.appending(component: "queue"))
      for record in records {
        let resume = record.resume.dropLast() + Data("12:qBt-category4:work8:qBt-tagsl3:tagee".utf8)
        try resume.write(to: copy.appending(component: record.id + ".fastresume"))
        try record.metadata?.write(to: copy.appending(component: record.id + ".torrent"))
      }
      return
    }
    func hex(_ value: Data) -> String {
      value.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
    }
    var sql = """
      CREATE TABLE meta(name TEXT, value BLOB);
      INSERT INTO meta VALUES('version',10);
      CREATE TABLE torrents(torrent_id TEXT, queue_position INTEGER, stopped INTEGER, category TEXT,
      tags TEXT, metadata BLOB, libtorrent_resume_data BLOB);
      """
    for (position, record) in records.enumerated().reversed() {
      let metadata = try #require(record.metadata)
      sql += """
        INSERT INTO torrents VALUES('\(record.id)', \(position), 1, 'work', 'tag',
          x'\(hex(metadata))', x'\(hex(record.resume))');
        """
    }
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
    process.arguments = [database.path(percentEncoded: false), sql]
    try process.run()
    process.waitUntilExit()
    try #require(process.terminationStatus == 0)
  }
}
