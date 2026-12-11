import Foundation

enum NativeReplayBase64 {
    static func writeChunks(
        _ data: Data, alphabet: [UInt8], consume: (UnsafeBufferPointer<UInt8>) throws -> Void
    ) rethrows {
        try withUnsafeTemporaryAllocation(of: UInt8.self, capacity: 16_384) { output in
            try data.withUnsafeBytes { (input: UnsafeRawBufferPointer) in
                var index = 0, used = 0
                while index + 3 <= input.count {
                    let a = input[index], b = input[index + 1], c = input[index + 2]
                    output[used] = alphabet[Int(a >> 2)]
                    output[used + 1] = alphabet[Int((a & 3) << 4 | b >> 4)]
                    output[used + 2] = alphabet[Int((b & 15) << 2 | c >> 6)]
                    output[used + 3] = alphabet[Int(c & 63)]
                    index += 3; used += 4
                    if used == output.count {
                        try consume(UnsafeBufferPointer(start: output.baseAddress!, count: used)); used = 0
                    }
                }
                if index < input.count {
                    let a = input[index]
                    output[used] = alphabet[Int(a >> 2)]
                    if index + 1 < input.count {
                        let b = input[index + 1]
                        output[used + 1] = alphabet[Int((a & 3) << 4 | b >> 4)]
                        output[used + 2] = alphabet[Int((b & 15) << 2)]
                    } else {
                        output[used + 1] = alphabet[Int((a & 3) << 4)]; output[used + 2] = 61
                    }
                    output[used + 3] = 61; used += 4
                }
                if used > 0 { try consume(UnsafeBufferPointer(start: output.baseAddress!, count: used)) }
            }
        }
    }
}

struct NativeReplayStorageWriter {
    let encoder: NativeReplayCanonicalEncoder
    private let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/".utf8)
    func write(_ item: NativeReplayChunk, to file: URL, maximumBytes: Int, manager: FileManager) throws -> Int {
        let parts = encoder.storageParts(item)
        let middle = Data("\",\"header\":\"".utf8)
        let expected =
            parts.prefix.count + middle.count + parts.suffix.count
            + 4 * ((item.events.count + 2) / 3 + (item.header.count + 2) / 3)
        guard expected <= maximumBytes, !manager.fileExists(atPath: file.path) else {
            throw NativeReplayValidation.limit(.spoolLimit)
        }
        let temporary = file.deletingLastPathComponent().appendingPathComponent(UUID().uuidString + ".pending")
        var attributes: [FileAttributeKey: Any] = [.posixPermissions: 0o600]
        #if !os(Linux)
        attributes[.protectionKey] = FileProtectionType.complete
        #endif
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: attributes) else {
            throw NativeReplayValidation.invalid
        }
        do {
            let handle = try FileHandle(forWritingTo: temporary)
            do {
                try handle.write(contentsOf: parts.prefix)
                try NativeReplayBase64.writeChunks(item.events, alphabet: alphabet) { bytes in
                    try handle.write(contentsOf: Data(bytes))
                }
                try handle.write(contentsOf: middle)
                try NativeReplayBase64.writeChunks(item.header, alphabet: alphabet) { bytes in
                    try handle.write(contentsOf: Data(bytes))
                }
                try handle.write(contentsOf: parts.suffix)
                try handle.synchronize(); try handle.close()
            } catch { try? handle.close(); throw error }
            try manager.moveItem(at: temporary, to: file)
            return expected
        } catch { try? manager.removeItem(at: temporary); throw error }
    }
}
