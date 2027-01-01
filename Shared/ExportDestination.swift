import Foundation
import Darwin

/// A single approved path. Keep the security grant and its parent directory
/// until the verified copy has been installed, even across worker dispatch.
/// The Mac prototypes require a searchable local folder. No listing is needed.
final class ExportDestination: Sendable {
    enum Failure: LocalizedError {
        case changed, occupied, unavailable
        var errorDescription: String? {
            switch self {
            case .changed: return "The save folder moved or changed. Choose the folder again."
            case .occupied: return "That name is in use. Choose another filename."
            case .unavailable: return "Couldn’t finish saving here. Choose a writable local folder."
            }
        }
    }

    let url: URL
    private let parent: URL
    private let name: String
    private let fd: Int32
    private let scoped: Bool

    init(_ url: URL) throws {
        let name = url.lastPathComponent
        guard url.isFileURL, !url.hasDirectoryPath, ["", "localhost"].contains(url.host?.lowercased() ?? ""),
              url.user == nil, url.password == nil, url.port == nil,
              url.query == nil, url.fragment == nil, !url.path.hasPrefix("//"),
              url.path.hasPrefix("/"), !url.path.utf8.contains(0),
              !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
            throw Failure.unavailable
        }
        self.url = url
        self.name = name
        parent = url.deletingLastPathComponent()
        scoped = url.startAccessingSecurityScopedResource()
        fd = Darwin.open(parent.path, O_SEARCH | O_CLOEXEC)
        guard fd >= 0 else { throw Failure.unavailable }
        try check()
    }

    deinit {
        if fd >= 0 { Darwin.close(fd) }
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    func check() throws {
        var held = stat(), current = stat()
        guard fstat(fd, &held) == 0, held.st_mode & S_IFMT == S_IFDIR,
              fstatat(AT_FDCWD, parent.path, &current, 0) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else {
            throw Failure.changed
        }
    }

    /// Bind the rename to the original folder. If a move races the final
    /// check, it cannot redirect the file to an unrelated replacement folder.
    func publish(_ staged: URL) throws {
        try publish(from:AT_FDCWD, path:staged.path)
    }

    func publish(from source: Int32, path: String) throws {
        try check()
        try Task.checkCancellation()
        guard renameatx_np(source, path, fd, name, UInt32(RENAME_EXCL)) == 0 else {
            throw errno == EEXIST ? Failure.occupied : Failure.unavailable
        }
    }

    private func checkFile(_ file: Int32) throws {
        try check()
        var held = stat(), current = stat()
        guard fstat(file, &held) == 0, held.st_mode & S_IFMT == S_IFREG, held.st_nlink == 1,
              fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else {
            throw Failure.changed
        }
    }

    /// The document writer checks the bytes while holding the original
    /// files locked. Keep both directory descriptors through the rename.
    func publishDocument(_ staged: ExportDestination, verified: Int32, replacing file: Int32? = nil) throws {
        try staged.checkFile(verified)
        guard let file else { return try publish(from:staged.fd, path:staged.name) }
        try checkFile(file)
        try Task.checkCancellation()
        guard renameat(staged.fd, staged.name, fd, name) == 0 else { throw Failure.unavailable }
    }
}
