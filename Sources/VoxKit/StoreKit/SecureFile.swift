import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// Owner-only file writes for private data (TECH-DESIGN §7.3, review S17).
///
/// `Data.write(options: .atomic)` creates its replacement file under the
/// process umask, so every rewrite of a 0600 file quietly turns it back into
/// about 0644. `writeAtomically` instead creates the temporary file itself at
/// 0600 (and `fchmod`s it, whatever the umask), `fsync`s it and `rename`s it
/// into place, so the mode survives every rewrite.
public enum SecureFile {
    public static let filePermissions: mode_t = 0o600
    public static let directoryPermissions: mode_t = 0o700

    public struct Failure: Error, CustomStringConvertible, Equatable {
        public let path: String
        public let operation: String
        public let code: Int32

        public var description: String {
            "\(operation) \(path): \(String(cString: strerror(code)))"
        }
    }

    /// Writes `data` to `url` atomically at 0600. A missing parent directory
    /// is created at 0700; an existing one is left as it is (it may be the
    /// support directory itself, which this doesn't own).
    public static func writeAtomically(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try createDirectory(at: directory)
        }
        let temporary = temporaryURL(for: url)
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, filePermissions)
        guard descriptor >= 0 else { throw Failure(path: temporary.path, operation: "create", code: errno) }
        var closed = false
        defer {
            if !closed { close(descriptor) }
        }
        do {
            guard fchmod(descriptor, filePermissions) == 0 else {
                throw Failure(path: temporary.path, operation: "chmod", code: errno)
            }
            try writeAll(data, to: descriptor, path: temporary.path)
            guard fsync(descriptor) == 0 else { throw Failure(path: temporary.path, operation: "fsync", code: errno) }
            closed = true
            guard close(descriptor) == 0 else { throw Failure(path: temporary.path, operation: "close", code: errno) }
            guard rename(temporary.path, url.path) == 0 else {
                throw Failure(path: url.path, operation: "rename", code: errno)
            }
            syncDirectory(directory)
        } catch {
            unlink(temporary.path)
            throw error
        }
    }

    /// Appends `data` to `url` (created at 0600 if missing; an existing file
    /// is tightened to 0600) and `fsync`s it. The caller holds the file's lock.
    /// Refuses a symbolic link at `url` (`O_NOFOLLOW`): it never writes to, or
    /// chmods, a file outside the store.
    public static func append(_ data: Data, to url: URL) throws {
        let directory = url.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: directory.path) {
            try createDirectory(at: directory)
        }
        let descriptor = open(url.path, O_WRONLY | O_APPEND | O_CREAT | O_CLOEXEC | O_NOFOLLOW, filePermissions)
        guard descriptor >= 0 else { throw Failure(path: url.path, operation: "open", code: errno) }
        defer { close(descriptor) }
        guard fchmod(descriptor, filePermissions) == 0 else {
            throw Failure(path: url.path, operation: "chmod", code: errno)
        }
        try writeAll(data, to: descriptor, path: url.path)
        guard fsync(descriptor) == 0 else { throw Failure(path: url.path, operation: "fsync", code: errno) }
    }

    /// Creates `url` (and any missing parents) at 0700 and tightens it if it
    /// already exists. Refuses a symbolic link in its place: private data
    /// stays inside the support directory.
    public static func createDirectory(at url: URL) throws {
        if isSymlink(url) {
            throw Failure(path: url.path, operation: "refuse symbolic link", code: ELOOP)
        }
        try FileManager.default.createDirectory(
            at: url, withIntermediateDirectories: true,
            attributes: [.posixPermissions: Int(directoryPermissions)]
        )
        try FileManager.default.setAttributes([.posixPermissions: Int(directoryPermissions)], ofItemAtPath: url.path)
    }

    /// Throws if any path component from just below `root` down to `url`
    /// (inclusive) is a symbolic link. `root` (the support directory) is the
    /// trust boundary: it may itself be a link (`VOX_HOME` pointing elsewhere),
    /// but nothing Vox writes or deletes below it goes through one.
    public static func requireNoSymlinks(below root: URL, to url: URL) throws {
        if let link = firstSymlink(below: root, to: url) {
            throw Failure(path: link.path, operation: "refuse symbolic link", code: ELOOP)
        }
    }

    /// The first path component from just below `root` down to `url`
    /// (inclusive) that is a symbolic link, or nil. A `url` outside `root` is
    /// checked component by component from the filesystem root.
    static func firstSymlink(below root: URL, to url: URL) -> URL? {
        let rootParts = root.standardizedFileURL.pathComponents
        let parts = url.standardizedFileURL.pathComponents
        let start = parts.starts(with: rootParts) ? rootParts.count : 1
        guard start < parts.count else { return nil }
        var current = URL(fileURLWithPath: NSString.path(withComponents: Array(parts.prefix(start))))
        for part in parts[start...] {
            current.appendPathComponent(part)
            if isSymlink(current) { return current }
        }
        return nil
    }

    /// Best effort: makes a `rename` into `directory` durable.
    static func syncDirectory(_ directory: URL) {
        let descriptor = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        fsync(descriptor)
        close(descriptor)
    }

    /// Where `writeAtomically` stages a write: `.<name>.<uuid>.tmp` next to
    /// the destination (same volume, so `rename` is atomic).
    static func temporaryURL(for url: URL) -> URL {
        url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString).tmp")
    }

    /// Whether `name` is a staging file `writeAtomically` left for `target`
    /// (a crash between create and rename).
    static func isTemporary(_ name: String, for target: URL) -> Bool {
        name.hasPrefix(".\(target.lastPathComponent).") && name.hasSuffix(".tmp")
    }

    static func isSymlink(_ url: URL) -> Bool {
        (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType == .typeSymbolicLink
    }

    private static func writeAll(_ data: Data, to descriptor: Int32, path: String) throws {
        try data.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) in
            guard var pointer = buffer.baseAddress else { return }
            var remaining = buffer.count
            while remaining > 0 {
                let written = write(descriptor, pointer, remaining)
                if written < 0 {
                    if errno == EINTR { continue }
                    throw Failure(path: path, operation: "write", code: errno)
                }
                remaining -= written
                pointer = pointer.advanced(by: written)
            }
        }
    }
}
