import CryptoKit
import Foundation

/// A single-file torrent with no discovery endpoints.
package struct Fixture: Sendable {
  package let payload: Data
  package let metadata: Data

  package init(pieceCount: Int = 64, isPrivate: Bool = true) {
    let size = 16 * 1024
    var content = Data()
    var hashes = Data()
    for index in 0..<pieceCount {
      let piece = Data(repeating: UInt8(truncatingIfNeeded: index + 1), count: size)
      content += piece
      // SHA-1 is the required v1 piece format.
      hashes += Data(Insecure.SHA1.hash(data: piece))
    }
    payload = content
    let header =
      "d4:infod6:lengthi\(content.count)e4:name11:payload.bin12:piece lengthi\(size)e6:pieces\(hashes.count):"
    metadata = Data(header.utf8) + hashes + Data((isPrivate ? "7:privatei1eee" : "ee").utf8)
  }
}
