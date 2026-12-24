import Foundation

extension ProfileConfiguration {
  /// Before categories.json, Session/Categories held a Qt 4 data stream. Read only
  /// a QVariantMap of QString values. Do not deserialize arbitrary Qt objects.
  struct LegacyCategories {
    private var bytes: Data
    private let invalid = ProfileStore.Failure.invalidRecord

    init(_ value: String) throws {
      let prefix = "@Variant("
      guard value.hasPrefix(prefix), value.hasSuffix(")"),
        let data = value.dropFirst(prefix.count).dropLast().data(using: .isoLatin1),
        data.count <= 1024 * 1024
      else { throw invalid }
      bytes = data
    }

    mutating func json() throws -> Data {
      guard try integer() == 8 else { throw invalid }  // QMetaType::QVariantMap
      let count = try integer()
      guard count <= bytes.count / 12 else { throw invalid }
      var categories: [String: [String: String]] = [:]
      for _ in 0..<count {
        let name = try string()
        // QMetaType::QString
        guard categories[name] == nil, try integer() == 10 else { throw invalid }
        categories[name] = ["save_path": try string()]
      }
      guard bytes.isEmpty else { throw invalid }
      return try JSONEncoder().encode(categories)
    }

    private mutating func integer() throws -> Int {
      guard bytes.count >= 4 else { throw invalid }
      defer { bytes.removeFirst(4) }
      return bytes.prefix(4).reduce(0) { ($0 << 8) + Int($1) }
    }

    private mutating func string() throws -> String {
      let size = try integer()
      if size == Int(UInt32.max) { return "" }
      guard size.isMultiple(of: 2), size <= bytes.count,
        let result = String(data: bytes.prefix(size), encoding: .utf16BigEndian)
      else { throw invalid }
      bytes.removeFirst(size)
      return result
    }
  }
}
