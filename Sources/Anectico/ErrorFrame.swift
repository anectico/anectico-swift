import Foundation

struct ErrorFrame {
    let filename: String
    let function: String
    let lineno: Int
    let colno: Int
    let inApp: Bool
    let obfuscated: Bool?
    let instructionAddr: String?
    let imageUuid: String?
    let imageLoadAddr: String?

    init(
        filename: String,
        function: String,
        lineno: Int,
        colno: Int,
        inApp: Bool,
        obfuscated: Bool? = nil,
        instructionAddr: String? = nil,
        imageUuid: String? = nil,
        imageLoadAddr: String? = nil
    ) {
        self.filename = filename
        self.function = function
        self.lineno = lineno
        self.colno = colno
        self.inApp = inApp
        self.obfuscated = obfuscated
        self.instructionAddr = instructionAddr
        self.imageUuid = imageUuid
        self.imageLoadAddr = imageLoadAddr
    }

    func asJsonObject() -> [String: Any] {
        var object: [String: Any] = [
            "filename": filename,
            "function": function,
            "lineno": lineno,
            "colno": colno,
            "in_app": inApp,
        ]
        if let obfuscated { object["obfuscated"] = obfuscated }
        if let instructionAddr { object["instruction_addr"] = instructionAddr }
        if let imageUuid { object["image_uuid"] = imageUuid }
        if let imageLoadAddr { object["image_load_addr"] = imageLoadAddr }
        return object
    }
}

func serializeFrames(_ frames: [ErrorFrame]) -> String {
    Json.string(frames.map { $0.asJsonObject() }) ?? "[]"
}

func formatStackTrace(_ frames: [ErrorFrame]) -> String {
    frames.map { "\($0.function)\n\t\($0.filename):\($0.lineno):\($0.colno)" }.joined(separator: "\n")
}

struct RawFrames {
    let framesJson: String
    let stackTrace: String
}

func toRawFrames(_ frames: [ErrorFrame]) -> RawFrames? {
    frames.isEmpty ? nil : RawFrames(framesJson: serializeFrames(frames), stackTrace: formatStackTrace(frames))
}

func parseRawFrames(_ framesJson: String) -> RawFrames? {
    guard let array = Json.parse(framesJson) as? [Any], !array.isEmpty else { return nil }
    let frames = array.compactMap { element -> ErrorFrame? in
        guard let object = element as? [String: Any] else { return nil }
        return ErrorFrame(
            filename: object["filename"] as? String ?? "",
            function: object["function"] as? String ?? "",
            lineno: (object["lineno"] as? NSNumber)?.intValue ?? 0,
            colno: (object["colno"] as? NSNumber)?.intValue ?? 0,
            inApp: object["in_app"] as? Bool ?? false
        )
    }
    return RawFrames(framesJson: framesJson, stackTrace: formatStackTrace(frames))
}
