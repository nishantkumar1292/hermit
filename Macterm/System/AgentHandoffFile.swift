import Foundation

/// The receiving agent can need time to sign in. Keep the brief outside
/// the project for one hour. Also remove expired files after a restart.
enum AgentHandoffFile {
    static let folder = FileManager.default.temporaryDirectory.appendingPathComponent("HermitHandoffs")
    static let lifetime: TimeInterval = 3600

    static func write(_ text: String, in folder: URL = folder) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard try manager.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType == .typeDirectory
        else { throw CocoaError(.fileWriteNoPermission) }
        let url = folder.appendingPathComponent(UUID().uuidString + ".txt")
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try file.write(contentsOf: Data(text.utf8))
            try file.close()
        } catch {
            try? manager.removeItem(at: url)
            throw error
        }
        return url
    }

    static func removeExpired(in folder: URL = folder, now: Date = Date()) {
        let manager = FileManager.default
        guard (try? manager.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType) == .typeDirectory,
              let files = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.creationDateKey, .isRegularFileKey])
        else { return }
        for url in files where url.pathExtension == "txt" && UUID(uuidString: url.deletingPathExtension().lastPathComponent) != nil {
            guard let info = try? url.resourceValues(forKeys: [.creationDateKey, .isRegularFileKey]),
                  info.isRegularFile == true, let date = info.creationDate, now.timeIntervalSince(date) >= lifetime
            else { continue }
            _ = unlink(url.path)
        }
    }
}
