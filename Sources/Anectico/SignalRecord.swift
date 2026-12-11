import Foundation

#if !ANECTICO_CRASH_IN_MODULE
import AnecticoCrash
#endif

struct SignalRecord {
    let signo: Int32
    let pcs: [UInt64]
    let occurredAtUnixNanos: Int64

    init(signo: Int32, pcs: [UInt64], occurredAtUnixNanos: Int64 = nowMillis() * 1_000_000) {
        self.signo = signo
        self.pcs = pcs
        self.occurredAtUnixNanos = occurredAtUnixNanos
    }

    var recoveryIDs: (error: String, trace: String, span: String) {
        var seed = Data("anectico-signal-recovery-v2\u{0}".utf8)
        seed.append(encode())
        let digest = ApplicationSHA256.hex(seed)
        var error = Array(digest.prefix(32))
        error[12] = "4"
        error[16] = "8"
        func nonzero(_ value: String) -> String {
            value == String(repeating: "0", count: value.count)
                ? String(value.dropLast()) + "1" : value
        }
        return (String(error), nonzero(String(digest.prefix(32))), nonzero(String(digest.suffix(16))))
    }

    var signalName: String {
        switch signo {
        case SIGSEGV: return "SIGSEGV"
        case SIGBUS: return "SIGBUS"
        case SIGABRT: return "SIGABRT"
        case SIGILL: return "SIGILL"
        case SIGFPE: return "SIGFPE"
        case SIGTRAP: return "SIGTRAP"
        default: return "SIG\(signo)"
        }
    }

    func encode() -> Data {
        var data = Data()
        appendUInt32(&data, ANECTICO_CRASH_MAGIC)
        appendUInt32(&data, ANECTICO_CRASH_VERSION)
        appendUInt32(&data, UInt32(bitPattern: signo))
        appendUInt32(&data, UInt32(pcs.count))
        appendUInt64(&data, UInt64(occurredAtUnixNanos))
        for pc in pcs {
            appendUInt64(&data, pc)
        }
        return data
    }

    static func decode(_ data: Data) -> SignalRecord? {
        let headerSize = 24
        guard data.count >= headerSize else { return nil }
        let magic = readUInt32(data, 0)
        let version = readUInt32(data, 4)
        guard magic == ANECTICO_CRASH_MAGIC, version == ANECTICO_CRASH_VERSION else { return nil }
        let signo = Int32(bitPattern: readUInt32(data, 8))
        let count = Int(readUInt32(data, 12))
        guard count >= 0, count <= ANECTICO_CRASH_MAX_FRAMES else { return nil }
        guard data.count == headerSize + count * 8 else { return nil }
        let occurredAtUnixNanos = readUInt64(data, 16)
        guard occurredAtUnixNanos > 0, occurredAtUnixNanos <= UInt64(Int64.max) else { return nil }
        var pcs: [UInt64] = []
        pcs.reserveCapacity(count)
        for index in 0..<count {
            pcs.append(readUInt64(data, headerSize + index * 8))
        }
        return SignalRecord(signo: signo, pcs: pcs, occurredAtUnixNanos: Int64(occurredAtUnixNanos))
    }
}

private func appendUInt32(_ data: inout Data, _ value: UInt32) {
    var copy = value
    withUnsafeBytes(of: &copy) { data.append(contentsOf: $0) }
}

private func appendUInt64(_ data: inout Data, _ value: UInt64) {
    var copy = value
    withUnsafeBytes(of: &copy) { data.append(contentsOf: $0) }
}

private func readUInt32(_ data: Data, _ offset: Int) -> UInt32 {
    var value: UInt32 = 0
    _ = withUnsafeMutableBytes(of: &value) { dest in
        data.copyBytes(to: dest, from: (data.startIndex + offset)..<(data.startIndex + offset + 4))
    }
    return value
}

private func readUInt64(_ data: Data, _ offset: Int) -> UInt64 {
    var value: UInt64 = 0
    _ = withUnsafeMutableBytes(of: &value) { dest in
        data.copyBytes(to: dest, from: (data.startIndex + offset)..<(data.startIndex + offset + 8))
    }
    return value
}
