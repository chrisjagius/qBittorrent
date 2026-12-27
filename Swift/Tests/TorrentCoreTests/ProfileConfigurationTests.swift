import Foundation
import Testing

@testable import TorrentCore

struct ProfileConfigurationTests {
  @Test(arguments: ["ini", "conf"])
  func preservesSessionSettingsAndGlobalTags(fileExtension: String) throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let ini = Data(
      #"""
      [BitTorrent]
      Session\GlobalDLSpeedLimit=1024
      Session\DefaultSavePath="Folder, subtitles"
      Session\Tags=films, "archive;2026", ドラマ
      Session\AdditionalTrackers=ignored
      [Preferences]
      WebUI\Password_PBKDF2=ignored
      [Unknown]
      Option=ignored
      """#.utf8)
    let settings = root.appending(component: "qBittorrent.\(fileExtension)")
    try ini.write(to: settings)
    var profile = LibraryProfile(tags: ["films", "work"])
    var unsupported = Set<String>()
    try ProfileConfiguration.merge(copy: root, into: &profile, unsupported: &unsupported)
    #expect(profile.tags == ["archive;2026", "films", "work", "ドラマ"])
    #expect(
      profile.settings == [
        "BitTorrent/Session/GlobalDLSpeedLimit": "1024",
        "BitTorrent/Session/DefaultSavePath": "Folder, subtitles",
      ])
    #expect(
      unsupported.isSuperset(of: [
        "BitTorrent/Session/AdditionalTrackers", "Preferences/WebUI/Password_PBKDF2",
        "Unknown/Option",
      ]))
    #expect(try Data(contentsOf: settings) == ini)
  }

  @Test(arguments: ["Never", "IfAdded", "Always"], [true, false])
  func archivesFilePreferences(mode: String, remember: Bool) async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    let backup = root.appending(component: "BT_backup")
    let config = root.appending(component: "config")
    let archive = root.appending(component: "archive")
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
    let file = config.appending(component: "qBittorrent.ini")
    let ini = Data(
      """
      [AddNewTorrentDialog]
      RememberLastSavePath=\(remember)
      SavePathHistory=ignored
      [Core]
      AutoDeleteAddedTorrentFile=\(mode)
      [Preferences]
      General\\DeleteTorrentsFilesAsDefault=\(!remember)
      """.utf8)
    try ini.write(to: file)
    let report = try await ProfileStore(archive).importCopy(.legacy(backup), configuration: config)
    let reopened = try await ProfileStore(archive).load()
    #expect(report == ["AddNewTorrentDialog/SavePathHistory"])
    #expect(
      reopened.settings == [
        "AddNewTorrentDialog/RememberLastSavePath": String(remember),
        "Core/AutoDeleteAddedTorrentFile": mode,
        "Preferences/General/DeleteTorrentsFilesAsDefault": String(!remember),
      ])
    #expect(try Data(contentsOf: file) == ini)
  }

  @Test(arguments: [
    "[AddNewTorrentDialog]\nRememberLastSavePath=yes",
    "[Preferences]\nGeneral\\DeleteTorrentsFilesAsDefault=1",
    "[Core]\nAutoDeleteAddedTorrentFile=",
    "[Core]\nAutoDeleteAddedTorrentFile=always",
    "[Core]\nAutoDeleteAddedTorrentFile=2",
  ])
  func invalidFilePreferencesPreventPublication(input: String) async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    let backup = root.appending(component: "BT_backup")
    let archive = root.appending(component: "archive")
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(input.utf8).write(to: root.appending(component: "qBittorrent.conf"))
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await ProfileStore(archive).importCopy(.legacy(backup), configuration: root)
    }
    #expect(!FileManager.default.fileExists(atPath: archive.path(percentEncoded: false)))
  }

  @Test func retainsUnusedCategoryOptionsAndPendingSettings() async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let json = Data(
      #"""
      {
        "archive": {"save_path":"archive","download_path":false},
        "archive/music":{
          "save_path":"music","download_path":"temp",
          "ratio_limit":1.3,"seeding_time_limit":720,
          "inactive_seeding_time_limit":24,
          "share_limits_mode":"MatchAny","share_limit_action":"Stop"
        },
        "empty":{"download_path":null}
      }
      """#.utf8)
    let categories = root.appending(component: "categories.json")
    try json.write(to: categories)
    let initial = Data("[BitTorrent]\nSession\\Tags=obsolete".utf8)
    let pending = Data(
      "[BitTorrent]\nSession\\Tags=@@featured, unused\nSession\\MaxActiveDownloads=5".utf8)
    let current = root.appending(component: "qBittorrent.ini")
    let next = root.appending(component: "qBittorrent_new.ini")
    try initial.write(to: current)
    try pending.write(to: next)
    var profile = LibraryProfile(categories: ["other"])
    var unsupported = Set<String>()
    try ProfileConfiguration.merge(copy: root, into: &profile, unsupported: &unsupported)
    let target = root.appending(component: "library")
    try await ProfileStore(target).save(profile)
    let reopened = try await ProfileStore(target).load()
    #expect(reopened.categories == ["archive", "archive/music", "empty", "other"])
    #expect(reopened.categoryOptions == json)
    #expect(reopened.tags == ["@featured", "unused"])
    #expect(reopened.settings["BitTorrent/Session/MaxActiveDownloads"] == "5")
    #expect(try Data(contentsOf: categories) == json)
    #expect(try Data(contentsOf: current) == initial)
    #expect(try Data(contentsOf: next) == pending)
  }

  @Test(arguments: [
    "[]", #"{"tag":[]}"#, #"{"bad":{"save_path":true}}"#, #"{"bad":{"download_path":3}}"#,
  ])
  func invalidCategories(input: String) throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    try Data(input.utf8).write(to: root.appending(component: "categories.json"))
    var profile = LibraryProfile()
    var unsupported = Set<String>()
    #expect(throws: (any Error).self) {
      try ProfileConfiguration.merge(copy: root, into: &profile, unsupported: &unsupported)
    }
  }

  @Test func legacyCategoryMap() throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    // QSettings::IniFormat serializes a QVariantMap of QStrings in this format.
    let data = Data(
      #"""
      [BitTorrent]
      Session\Categories=@Variant(\0\0\0\b\0\0\0\x3\0\0\0\x6\0R\0&\0\x44\0\0\0\n\0\0\0\0\0\0\0\b\0W\0o\0r\0k\0\0\0\n\0\0\0\n\0t\0\x61\0s\0k\0s\0\0\0\x4\xd8<\xdf\xd4\0\0\0\n\0\0\0\x10\0m\0o\0u\0n\0t\0\x61\0i\0n)
      Session\Tags=仕事, quoted \", @@assets, "weekly;2026", 🪴, Folder\\Group, foo\tbar
      """#.utf8)
    try data.write(to: root.appending(component: "qBittorrent.ini"))
    var profile = LibraryProfile()
    var unsupported = Set<String>()
    try ProfileConfiguration.merge(copy: root, into: &profile, unsupported: &unsupported)
    let options = try #require(profile.categoryOptions)
    let decoded = try JSONDecoder().decode([String: [String: String]].self, from: options)
    #expect(
      decoded == [
        "R&D": ["save_path": ""], "Work": ["save_path": "tasks"], "🏔": ["save_path": "mountain"],
      ])
    #expect(
      profile.tags
        == ["仕事", "quoted \"", "@assets", "weekly;2026", "🪴", "Folder\\Group", "foo\tbar"].sorted())
    #expect(unsupported.isEmpty)
  }

  @Test func completeImportIsAtomic() async throws {
    let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
    let backup = root.appending(component: "BT_backup")
    let config = root.appending(component: "config")
    let archive = root.appending(component: "archive")
    try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try FileManager.default.createDirectory(at: config, withIntermediateDirectories: false)
    let store = ProfileStore(archive)
    let file = config.appending(component: "qBittorrent.ini")
    let categories = config.appending(component: "categories.json")
    let source = Data(
      "[BitTorrent]\nSession\\Tags=unused\n[Preferences]\nWebUI\\Password_PBKDF2=omitted".utf8)
    try source.write(to: file)
    try FileManager.default.createSymbolicLink(at: categories, withDestinationURL: file)
    await #expect(throws: ProfileStore.Failure.invalidRecord) {
      _ = try await store.importCopy(.legacy(backup), configuration: config)
    }
    #expect(!FileManager.default.fileExists(atPath: archive.path(percentEncoded: false)))
    try FileManager.default.removeItem(at: categories)
    let json = Data(#"{"archive":{"save_path":"Archive","unknown":"omitted"}}"#.utf8)
    try json.write(to: categories)
    let report = try await store.importCopy(.legacy(backup), configuration: config)
    let result = try await ProfileStore(archive).load()
    #expect(report == ["Preferences/WebUI/Password_PBKDF2", "categories.json/unknown"])
    #expect(result.settings.isEmpty)
    #expect(result.categories == ["archive"])
    #expect(result.tags == ["unused"])
    let options = try #require(result.categoryOptions)
    #expect(
      try JSONDecoder().decode([String: [String: String]].self, from: options) == [
        "archive": ["save_path": "Archive"]
      ])
    #expect(try Data(contentsOf: file) == source)
    #expect(try Data(contentsOf: categories) == json)
  }
}
