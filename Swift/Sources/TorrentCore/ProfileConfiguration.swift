import Foundation

/// Reads an explicitly supplied copy of the Qt configuration, never the user's defaults.
/// Paths and settings are archival values. They grant no access or engine capabilities.
enum ProfileConfiguration {
  private static let invalid = ProfileStore.Failure.invalidRecord

  static func merge(copy: URL, into profile: inout LibraryProfile, unsupported: inout Set<String>)
    throws
  {
    guard copy.isFileURL else { throw invalid }
    let root = try copy.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
    guard root.isDirectory == true, root.isSymbolicLink == false else {
      throw invalid
    }
    let names = Set(
      try FileManager.default.contentsOfDirectory(atPath: copy.path(percentEncoded: false)))
    if names.contains("categories.json") {
      let bytes = try read(copy.appending(component: "categories.json"), limit: 1024 * 1024)
      try mergeCategories(bytes, into: &profile, unsupported: &unsupported)
    }
    let settings = try readSettings(in: copy, names: names)
    for (key, value) in settings {
      switch key {
      case "BitTorrent/Session/Categories":
        guard profile.categoryOptions == nil, value != "@Invalid()" else { continue }
        var legacy = try LegacyCategories(scalar(value))
        try mergeCategories(legacy.json(), into: &profile, unsupported: &unsupported)
      case "BitTorrent/Session/Tags":
        if value == "@Invalid()" { continue }
        var tags = Set(profile.tags)
        for item in value.split(separator: ",") {
          let tag = try scalar(String(item)).trimmingCharacters(in: .whitespacesAndNewlines)
          if !tag.isEmpty { tags.insert(tag) }
        }
        profile.tags = tags.sorted()
      case "AddNewTorrentDialog/RememberLastSavePath",
        "Preferences/General/DeleteTorrentsFilesAsDefault":
        let flag = try scalar(value)
        guard flag == "true" || flag == "false" else { throw invalid }
        profile.settings[key] = flag
      case "Core/AutoDeleteAddedTorrentFile":
        // Qt stores TorrentFileGuard::AutoDeleteMode by name. Import never authorizes deletion.
        let mode = try scalar(value)
        guard ["Never", "IfAdded", "Always"].contains(mode) else { throw invalid }
        profile.settings[key] = mode
      case _ where archivalSettings.contains(key):
        profile.settings[key] = try scalar(value)
      default:
        // Omit credentials, commands, tracker URLs and all unrecognized values.
        unsupported.insert(key)
      }
    }
  }

  private static func readSettings(in directory: URL, names: Set<String>) throws -> [String: String]
  {
    // SettingsStorage::readNativeSettings chooses a nonempty _new before the final copy.
    let extensions = ["ini", "conf"].filter {
      names.contains("qBittorrent.\($0)") || names.contains("qBittorrent_new.\($0)")
    }
    guard extensions.count <= 1 else { throw invalid }
    guard let suffix = extensions.first else { return [:] }
    for name in ["qBittorrent_new.\(suffix)", "qBittorrent.\(suffix)"] where names.contains(name) {
      let data = try read(directory.appending(component: name), limit: 8 * 1024 * 1024)
      let settings = try parse(data)
      if !settings.isEmpty { return settings }
    }
    return [:]
  }

  // CategoryOptions::toJSON uses null for inherited download paths, false for disabled
  // paths and a string for an enabled path. Preserve the distinction across restart.
  private static func mergeCategories(
    _ data: Data, into profile: inout LibraryProfile, unsupported: inout Set<String>
  ) throws {
    guard var categories = try JSONSerialization.jsonObject(with: data) as? [String: [String: Any]]
    else { throw invalid }
    var filtered = false
    for (name, options) in categories {
      guard !name.isEmpty, !name.contains("\\"), !name.hasPrefix("/"),
        !name.hasSuffix("/"), !name.contains("//")
      else { throw invalid }
      for (key, value) in options {
        // JSONSerialization bridges both booleans and numbers to NSNumber.
        let boolean = (value as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } ?? false
        switch key {
        case "save_path", "share_limits_mode", "share_limit_action":
          guard value is String else { throw invalid }
        case "download_path":
          guard value is NSNull || value is String || boolean else { throw invalid }
        case "ratio_limit":
          guard !boolean, value is Double else { throw invalid }
        case "seeding_time_limit", "inactive_seeding_time_limit":
          guard !boolean, value is Int else { throw invalid }
        default:
          filtered = true
          unsupported.insert("categories.json/" + key)
          categories[name]?[key] = nil
        }
      }
    }
    profile.categories = Set(profile.categories).union(categories.keys).sorted()
    profile.categoryOptions =
      filtered ? try JSONSerialization.data(withJSONObject: categories, options: .sortedKeys) : data
  }

  private static func read(_ url: URL, limit: Int) throws -> Data {
    let file = try url.resourceValues(forKeys: [
      .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
    ])
    guard file.isRegularFile == true, file.isSymbolicLink == false, let size = file.fileSize,
      size <= limit
    else { throw invalid }
    return try Data(contentsOf: url)
  }

  private static func parse(_ bytes: Data) throws -> [String: String] {
    guard var text = String(data: bytes, encoding: .utf8) else { throw invalid }
    if text.first == "\u{feff}" { text.removeFirst() }
    var group = ""
    var values: [String: String] = [:]
    for raw in text.split(whereSeparator: \.isNewline) {
      let line = raw.trimmingCharacters(in: .whitespaces)
      guard !line.isEmpty, !line.hasPrefix(";"), !line.hasPrefix("#") else { continue }
      if line.hasPrefix("[") {
        guard line.hasSuffix("]") else { throw invalid }
        let section = line.dropFirst().dropLast()
        group = section == "General" ? "" : String(section) + "/"
        continue
      }
      guard let separator = line.firstIndex(of: "=") else { throw invalid }
      let name = line[..<separator].trimmingCharacters(in: .whitespaces)
      guard !name.isEmpty else { throw invalid }
      let key = group + name.replacingOccurrences(of: "\\", with: "/")
      values[key] = line[line.index(after: separator)...].trimmingCharacters(in: .whitespaces)
    }
    return values
  }

  /// QSettings quotes values containing punctuation and doubles a literal leading '@'.
  private static func scalar(_ raw: String) throws -> String {
    var value = raw.trimmingCharacters(in: .whitespaces)
    if value.hasPrefix("\"") {
      guard value.count >= 2, value.hasSuffix("\"") else { throw invalid }
      value = String(value.dropFirst().dropLast())
    }
    if value.hasPrefix("@@") { value.removeFirst() }
    var decoded = ""
    var chars = value[...]
    while let c = chars.popFirst() {
      guard c == "\\" else {
        decoded.append(c)
        continue
      }
      guard let escaped = chars.popFirst() else { throw invalid }
      switch escaped {
      case "0": decoded.append("\0")
      case "a": decoded.append("\u{07}")
      case "b": decoded.append("\u{08}")
      case "f": decoded.append("\u{0c}")
      case "v": decoded.append("\u{0b}")
      case "x":
        let digits = chars.prefix(4).prefix(while: \.isHexDigit)
        guard let code = UInt32(digits, radix: 16), let scalar = Unicode.Scalar(code) else {
          throw invalid
        }
        decoded.unicodeScalars.append(scalar)
        chars = chars.dropFirst(digits.count)
      case "n": decoded.append("\n")
      case "t": decoded.append("\t")
      case "r": decoded.append("\r")
      case "\\", "\"": decoded.append(escaped)
      default: throw invalid
      }
    }
    return decoded
  }

  // An allowlist avoids silently retaining new credential-bearing fields in future Qt releases.
  private static let archivalSettings: Set<String> = {
    let session = """
      AddExtensionToIncompleteFiles AddTorrentStopped AddTorrentToTopOfQueue AddTrackersEnabled
      AddTrackersFromURLEnabled AlternativeGlobalDLSpeedLimit AlternativeGlobalUPSpeedLimit
      AnnounceIP AnnouncePort AnnounceToAllTiers AnnounceToAllTrackers AnonymousModeEnabled
      AsyncIOThreadsCount BTProtocol BandwidthSchedulerEnabled BlockPeersOnPrivilegedPorts
      CheckingMemUsageSize ChokingAlgorithm CoalesceReadWrite ConnectionSpeed DHTEnabled
      DefaultSavePath DisableAutoTMMByDefault DisableAutoTMMTriggers/CategoryChanged
      DisableAutoTMMTriggers/CategorySavePathChanged
      DisableAutoTMMTriggers/DefaultSavePathChanged DiskCacheSize DiskCacheTTL DiskIOReadMode
      DiskIOType DiskIOWriteMode DiskQueueSize Encryption ExcludeFilesWithoutExtension
      FilePoolSize FinishedTorrentBackupDirectory FinishedTorrentBackupDirectoryEnabled
      GlobalDLSpeedLimit GlobalMaxInactiveSeedingMinutes GlobalMaxRatio GlobalMaxSeedingMinutes
      GlobalUPSpeedLimit HashingThreadsCount HostnameCacheTTL I2P/Address I2P/Enabled
      I2P/InboundLength I2P/InboundLengthVariance I2P/InboundQuantity I2P/MixedMode
      I2P/OutboundLength I2P/OutboundLengthVariance I2P/OutboundQuantity I2P/PeXEnabled I2P/Port
      IDNSupportEnabled IPFilter IPFilteringEnabled IgnoreLimitsOnLAN
      IgnoreSlowTorrentsForQueueing IncludeOverheadInLimits Interface InterfaceAddress
      InterfaceName LSDEnabled MaxActiveCheckingTorrents MaxActiveDownloads MaxActiveTorrents
      MaxActiveUploads MaxConcurrentHTTPAnnounces MaxConnections MaxConnectionsPerTorrent
      MaxOutstandingBlockRequests MaxUploads MaxUploadsPerTorrent MultiConnectionsPerIp
      MultiConnectionsPerPeerID OutgoingPortsMax OutgoingPortsMin PeXEnabled PeerToS
      PeerTurnover PeerTurnoverCutOff PeerTurnoverInterval PerformanceWarning
      PieceExtentAffinity Port Preallocation ProxyPeerConnections QueueingSystemEnabled
      ReannounceWhenAddressChanged RefreshInterval RemoveTorrentFileBackup RequestQueueSize
      ResumeDataStorageType SSL/Enabled SSL/Port SSRFMitigation SaveResumeDataInterval
      SaveStatisticsInterval SeedChokingAlgorithm SeedingOutgoingConnectionsEnabled
      SendBufferLowWatermark SendBufferWatermark SendBufferWatermarkFactor ShareLimitAction
      ShareLimitsMode ShutdownTimeout SlowTorrentsDownloadRate SlowTorrentsInactivityTimer
      SlowTorrentsUploadRate SocketBacklogSize SocketReceiveBufferSize SocketSendBufferSize
      StartPaused StopTrackerTimeout SuggestMode TempPath TempPathEnabled TorrentBackupDirectory
      TorrentBackupEnabled TorrentContentLayout TorrentContentRemoveOption TorrentStopCondition
      TrackerFilteringEnabled UPnPLeaseDuration UseAlternativeGlobalSpeedLimit
      UseCategoryPathsInManualMode UseUnwantedFolder ValidateHTTPSTrackerCertificate
      uTPMixedMode uTPRateLimited
      """
    var keys = Set(session.split(whereSeparator: \.isWhitespace).map { "BitTorrent/Session/" + $0 })
    keys.formUnion([
      "Preferences/General/Locale", "Preferences/Downloads/SavePath",
      "Preferences/Downloads/TempPath", "Preferences/Downloads/TempPathEnabled",
      "BitTorrent/MergeTrackersEnabled", "BitTorrent/ExcludedFileNamesEnabled",
      "BitTorrent/TrackerEnabled",
    ])
    return keys
  }()
}
