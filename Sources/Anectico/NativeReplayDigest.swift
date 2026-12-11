import Foundation

#if canImport(CryptoKit)
import CryptoKit
#endif

enum NativeReplayReceiptDigest {
    static func hex(_ bytes: Data) -> String {
        #if canImport(CryptoKit)
        let alphabet = Array("0123456789abcdef".utf8)
        var result: [UInt8] = []
        result.reserveCapacity(64)
        for byte in SHA256.hash(data: bytes) {
            result.append(alphabet[Int(byte >> 4)])
            result.append(alphabet[Int(byte & 15)])
        }
        return String(decoding: result, as: UTF8.self)
        #else
        return ApplicationSHA256.hex(bytes)
        #endif
    }
}
