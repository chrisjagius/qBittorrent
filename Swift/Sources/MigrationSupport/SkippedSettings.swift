/// Count distinct skipped keys. Only exact known names have a migration decision.
/// Never include source strings or values in the report.
struct SkippedSettings {
  private var services = 0
  private var desktop = 0
  private var rss = 0
  private var excluded = 0
  private var obsolete = 0
  private var unknown = 0

  init(_ keys: Set<String>) {
    for key in keys {
      switch key {
      case "Application/FileLogger/Age", "Application/FileLogger/AgeType",
        "Application/FileLogger/Backup", "Application/FileLogger/DeleteOld",
        "Application/FileLogger/Enabled", "Application/FileLogger/MaxSizeBytes",
        "Application/FileLogger/Path", "Application/GUI/Notifications/TorrentAdded",
        "GUI/DownloadTrackerFavicon", "Preferences/Connection/ResolvePeerCountries":
        services += 1
      case "GUI/Log/Enabled", "GUI/StartUpWindowState", "TorrentProperties/Visible":
        desktop += 1
      case "RSS/AutoDownloader/DownloadRepacks", "RSS/AutoDownloader/SmartEpisodeFilter":
        rss += 1
      case "AddNewTorrentDialog/DownloadPathHistory", "AddNewTorrentDialog/SavePathHistory",
        "LegalNotice/Accepted", "Meta/MigrationVersion", "Network/Cookies",
        "Network/Proxy/Password", "Network/Proxy/Username", "WebUI/Password_PBKDF2",
        "Preferences/WebUI/Password_PBKDF2", "Preferences/MailNotification/password",
        "Preferences/DynDNS/Password", "Locking/password_PBKDF2",
        "AutoRun/program", "AutoRun/OnTorrentAdded/Program",
        "BitTorrent/Session/AdditionalTrackers", "BitTorrent/Session/AdditionalTrackersURL":
        excluded += 1
      case "AboutDialog/Size", "AddNewTorrentDialog/DialogSize", "Appearance/Style",
        "GUI/MainWindow/FiltersSidebarWidth", "GUI/Qt6/AddNewTorrentDialog/SplitterState",
        "GUI/Qt6/AddNewTorrentDialog/TreeHeaderState", "GUI/Qt6/TorrentProperties/FilesListState",
        "GUI/Qt6/TorrentProperties/PeerListState", "GUI/Qt6/TorrentProperties/TrackerListState",
        "GUI/Qt6/TransferList/HeaderState", "MainWindow/geometry",
        "OptionsDialog/HorizontalSplitterSizes", "OptionsDialog/LastViewedPage",
        "OptionsDialog/Size", "TorrentOptionsDialog/Size", "TorrentProperties/CurrentTab",
        "TorrentProperties/SplitterSizes":
        obsolete += 1
      default:
        unknown += 1
      }
    }
  }

  var summary: String {
    """
    Deferred  \(services + desktop + rss)    Phase 5  \(services)    Phase 6  \(desktop)    Phase 7  \(rss)
    Intentionally excluded  \(excluded)    Obsolete Qt state  \(obsolete)    Unknown settings  \(unknown)
    """
  }
}
