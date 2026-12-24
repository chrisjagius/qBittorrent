import Foundation

/// qBittorrent settings interpreted without granting access to imported paths or executing actions.
package struct ImportedTorrent: Codable, Equatable, Sendable {
  package var stopped: Bool?
  package var requiresPathMapping = false
  package var name = ""
  package var comment = ""
  package var targetSavePath = ""
  package var downloadPath = ""
  package var contentLayout = "Original"
  package var ratioLimit = -2.0
  package var seedingTimeLimit = -2
  package var inactiveSeedingTimeLimit = -2
  package var shareLimitsMode = "Default"
  package var shareLimitAction = "Default"
  package var firstLastPiecePriority = false
  package var hasFinishedStatus = false
  package var operatingMode = "AutoManaged"
  package var stopCondition = "None"
  package var certificate = Data()
  package var dhParameters = Data()

  package var usesAutomaticManagement: Bool { targetSavePath.isEmpty }
}

extension ImportedTorrent {
  /// The two backends store the same policy with different names and units.
  init(source: [String: Data], columns: [String: Data]?, unsupported: inout Set<String>) throws {
    self.init()
    var remaining = Set(columns?.keys.map { $0 } ?? source.keys.filter { $0.hasPrefix("qBt-") })
    remaining.subtract([
      "torrent_id", "queue_position", "id", "category", "tags", "qBt-category", "qBt-tags",
      "ssl_private_key",
    ])
    func value(_ legacy: String, _ sql: String) throws -> Data? {
      remaining.remove(columns == nil ? legacy : sql)
      if let columns { return columns[sql] }
      return try ResumeReader.scalar(source[legacy])
    }
    func text(_ legacy: String, _ sql: String, _ fallback: String = "") throws -> String {
      guard let data = try value(legacy, sql) else { return fallback }
      return try ResumeReader.text(data)
    }
    func number(_ data: Data?, default fallback: Int = 0) throws -> Int {
      guard let data else { return fallback }
      guard let number = Int(try ResumeReader.text(data)) else {
        throw ProfileStore.Failure.invalidRecord
      }
      return number
    }
    func flag(_ key: String) throws -> Bool {
      try number(ResumeReader.scalar(source[key])) != 0
    }
    name = try text("qBt-name", "name")
    comment = try text("qBt-comment", "comment")
    targetSavePath = try text("qBt-savePath", "target_save_path")
    downloadPath = try text("qBt-downloadPath", "download_path")
    let legacyRoot = try number(value("qBt-hasRootFolder", "has_root_folder")) != 0
    contentLayout = try text(
      "qBt-contentLayout", "content_layout",
      columns == nil && !legacyRoot ? "NoSubfolder" : "Original")
    if let ratio = try value("qBt-ratioLimit", "ratio_limit") {
      if columns == nil && source["qBt-ratioLimit"]?.first != 105 {
        guard let limit = Double(try ResumeReader.text(ratio)), limit.isFinite else {
          throw ProfileStore.Failure.invalidRecord
        }
        ratioLimit = limit
      } else {
        ratioLimit = try Double(number(ratio)) / 1000
      }
    }
    seedingTimeLimit = try number(value("qBt-seedingTimeLimit", "seeding_time_limit"), default: -2)
    inactiveSeedingTimeLimit = try number(
      value("qBt-inactiveSeedingTimeLimit", "inactive_seeding_time_limit"), default: -2)
    shareLimitsMode = try text("qBt-shareLimitsMode", "share_limits_mode", "Default")
    shareLimitAction = try text("qBt-shareLimitAction", "share_limit_action", "Default")
    firstLastPiecePriority =
      try number(value("qBt-firstLastPiecePriority", "has_outer_pieces_priority")) != 0
    hasFinishedStatus = try number(value("qBt-seedStatus", "has_seed_status")) != 0
    stopCondition = try text("qBt-stopCondition", "stop_condition", "None")
    if try flag("stop_when_ready") { stopCondition = "FilesChecked" }
    if let columns {
      remaining.subtract(["stopped", "operating_mode"])
      if let data = columns["stopped"] { stopped = try number(data) != 0 }
      if let mode = columns["operating_mode"] { operatingMode = try ResumeReader.text(mode) }
    } else if source["paused"] != nil {
      let paused = try flag("paused")
      let managed = try flag("auto_managed")
      stopped = paused && !managed
      operatingMode = paused || managed ? "AutoManaged" : "Forced"
    }
    certificate = try value("qBt-sslCertificate", "ssl_certificate") ?? Data()
    dhParameters = try value("qBt-sslDhParams", "ssl_dh_params") ?? Data()
    requiresPathMapping = try ResumeReader.list(source["mapped_files"]).contains { !$0.isEmpty }
    if requiresPathMapping { unsupported.insert("mapped_files") }
    unsupported.formUnion(remaining)
  }
}
