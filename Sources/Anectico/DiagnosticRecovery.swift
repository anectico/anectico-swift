import Foundation

struct CrashPaths {
    let directory: URL

    var crashContext: URL { directory.appendingPathComponent("crash-context.json") }
    var binaryImages: URL { directory.appendingPathComponent("binary-images.json") }
    var pendingSignal: URL { directory.appendingPathComponent("pending-signal.bin") }
    var pendingDir: URL { directory.appendingPathComponent("pending") }

    static func bound(
        directory: URL, endpoint: String, apiKey: String, fileManager: FileManager = .default
    ) -> CrashPaths {
        let recipient = ApplicationSHA256.hex(Data((endpoint + "\u{0}" + apiKey).utf8))
        let parent = directory.appendingPathComponent("diagnostics-v1", isDirectory: true)
        let selected = parent.appendingPathComponent(recipient, isDirectory: true)
        do {
            if fileManager.fileExists(atPath: parent.path) {
                for old in try fileManager.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                where old.lastPathComponent != recipient {
                    try fileManager.removeItem(at: old)
                }
            }
            let legacy = CrashPaths(directory: directory)
            for old in [legacy.pendingDir, legacy.pendingSignal, legacy.crashContext, legacy.binaryImages] {
                if fileManager.fileExists(atPath: old.path) { try fileManager.removeItem(at: old) }
            }
        } catch { AnecticoLog.w("could not retire incompatible diagnostic recovery files") }
        return CrashPaths(directory: selected)
    }
}
