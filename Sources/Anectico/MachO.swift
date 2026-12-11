import Foundation
import MachO

struct BinaryImage {
    let uuid: String
    let loadAddr: UInt64
    let size: UInt64
    let name: String
    let path: String
    let arch: String

    var loadAddrHex: String { hexAddr(loadAddr) }

    func asJsonObject() -> [String: Any] {
        ["uuid": uuid, "load_addr": loadAddrHex, "size": Int(size), "name": name, "arch": arch]
    }

    func asSidecarJsonObject() -> [String: Any] {
        var object = asJsonObject()
        object["path"] = path
        return object
    }
}

func hexAddr(_ value: UInt64) -> String {
    String(format: "0x%016llx", value)
}

enum MachO {
    static let maxBinaryImagesAttributeBytes = 32768

    static func currentImages() -> [BinaryImage] {
        var images: [BinaryImage] = []
        let count = _dyld_image_count()
        for index in 0..<count {
            guard let header = _dyld_get_image_header(index),
                let namePtr = _dyld_get_image_name(index)
            else {
                continue
            }
            let path = String(cString: namePtr)
            if let image = parseImage(header: header, path: path) {
                images.append(image)
            }
        }
        return images
    }

    static func binaryImagesJson(_ images: [BinaryImage]) -> String {
        Json.string(images.map { $0.asJsonObject() }) ?? "[]"
    }

    static func referencedBinaryImagesJson(
        _ images: [BinaryImage],
        frames: [ErrorFrame],
        maxBytes: Int = MachO.maxBinaryImagesAttributeBytes
    ) -> String? {
        let referenced = Set(frames.compactMap(\.imageUuid).map { $0.lowercased() })
        guard !referenced.isEmpty, maxBytes >= 2 else { return nil }

        var selected: [BinaryImage] = []
        var seen = Set<String>()
        var serialized = "[]"
        for image in images {
            let uuid = image.uuid.lowercased()
            guard referenced.contains(uuid), seen.insert(uuid).inserted else { continue }
            let candidate = binaryImagesJson(selected + [image])
            guard candidate.utf8.count <= maxBytes else { continue }
            selected.append(image)
            serialized = candidate
        }
        return selected.isEmpty ? nil : serialized
    }

    static func binaryImagesSidecarJson(_ images: [BinaryImage]) -> String {
        Json.string(images.map { $0.asSidecarJsonObject() }) ?? "[]"
    }

    static func framesFromReturnAddresses(_ addresses: [NSNumber], maxFrames: Int) -> [ErrorFrame] {
        let images = currentImages()
        var frames: [ErrorFrame] = []
        for number in addresses {
            if frames.count >= maxFrames { break }
            frames.append(resolveLiveFrame(pc: number.uint64Value, images: images))
        }
        return frames
    }

    static func framesFromPCs(_ pcs: [UInt64], images: [BinaryImage]) -> [ErrorFrame] {
        pcs.map { pc in
            let image = images.first { pc >= $0.loadAddr && pc < $0.loadAddr &+ max($0.size, 1) }
            return ErrorFrame(
                filename: "",
                function: "",
                lineno: 0,
                colno: 0,
                inApp: image.map { isInApp(path: $0.path) } ?? false,
                obfuscated: nil,
                instructionAddr: hexAddr(pc),
                imageUuid: image?.uuid,
                imageLoadAddr: image?.loadAddrHex
            )
        }
    }

    private static func resolveLiveFrame(pc: UInt64, images: [BinaryImage]) -> ErrorFrame {
        var info = Dl_info()
        var function = ""
        var imageBase: UInt64 = 0
        var imagePath = ""
        if let ptr = UnsafeRawPointer(bitPattern: UInt(pc)), dladdr(ptr, &info) != 0 {
            if let sname = info.dli_sname { function = String(cString: sname) }
            imageBase = UInt64(UInt(bitPattern: info.dli_fbase))
            if let fname = info.dli_fname { imagePath = String(cString: fname) }
        }
        let image = images.first { $0.loadAddr == imageBase } ?? images.first { $0.path == imagePath }
        let loadHex: String?
        if let image {
            loadHex = image.loadAddrHex
        } else if imageBase != 0 {
            loadHex = hexAddr(imageBase)
        } else {
            loadHex = nil
        }
        return ErrorFrame(
            filename: "",
            function: function,
            lineno: 0,
            colno: 0,
            inApp: isInApp(path: imagePath),
            obfuscated: nil,
            instructionAddr: hexAddr(pc),
            imageUuid: image?.uuid,
            imageLoadAddr: loadHex
        )
    }

    private static func isInApp(path: String) -> Bool {
        guard !path.isEmpty else { return false }
        let bundlePath = Bundle.main.bundlePath
        return !bundlePath.isEmpty && path.hasPrefix(bundlePath)
    }

    private static func parseImage(header: UnsafePointer<mach_header>, path: String) -> BinaryImage? {
        let raw = UnsafeRawPointer(header)
        let machHeader = raw.assumingMemoryBound(to: mach_header_64.self).pointee
        guard machHeader.magic == MH_MAGIC_64 else { return nil }

        let base = UInt64(UInt(bitPattern: header))
        let arch = archName(machHeader.cputype)
        var uuidString = ""
        var textSize: UInt64 = 0

        var cursor = raw.advanced(by: MemoryLayout<mach_header_64>.size)
        for _ in 0..<machHeader.ncmds {
            let command = cursor.assumingMemoryBound(to: load_command.self).pointee
            if command.cmd == UInt32(LC_UUID) {
                let uuidCommand = cursor.assumingMemoryBound(to: uuid_command.self).pointee
                uuidString = UUID(uuid: uuidCommand.uuid).uuidString.lowercased()
            } else if command.cmd == UInt32(LC_SEGMENT_64) {
                var segment = cursor.assumingMemoryBound(to: segment_command_64.self).pointee
                if segmentName(&segment.segname) == "__TEXT" {
                    textSize = segment.vmsize
                }
            }
            cursor = cursor.advanced(by: Int(command.cmdsize))
        }

        let name = (path as NSString).lastPathComponent
        return BinaryImage(uuid: uuidString, loadAddr: base, size: textSize, name: name, path: path, arch: arch)
    }

    private static func archName(_ cputype: cpu_type_t) -> String {
        switch cputype {
        case CPU_TYPE_ARM64: return "arm64"
        case CPU_TYPE_X86_64: return "x86_64"
        case CPU_TYPE_ARM: return "arm"
        default: return "unknown"
        }
    }

    private static func segmentName(
        _ field:
            inout (
                CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar,
                CChar, CChar, CChar, CChar, CChar, CChar, CChar, CChar
            )
    ) -> String {
        withUnsafeBytes(of: &field) { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var scalars = ""
            for byte in bytes {
                if byte == 0 { break }
                scalars.append(Character(Unicode.Scalar(byte)))
            }
            return scalars
        }
    }
}
