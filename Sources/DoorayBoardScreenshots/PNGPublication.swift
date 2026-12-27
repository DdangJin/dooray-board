import Darwin
import Foundation

struct RenderFailure: Error, CustomStringConvertible {
    let path: String
    let reason: String

    var description: String { "\(path): \(reason)" }
}

private func filesystemFailure(at url: URL, action: String, code: Int32) -> RenderFailure {
    let error = NSError(domain: NSPOSIXErrorDomain, code: Int(code))
    return RenderFailure(path: url.path, reason: "\(action): \(error.localizedDescription)")
}

fileprivate struct PathSnapshot: Equatable {
    let entry: stat

    var type: mode_t { entry.st_mode & S_IFMT }

    var recoveryToken: String { "\(entry.st_dev).\(entry.st_ino).\(entry.st_birthtimespec.tv_sec)" }

    func isSameEntry(as other: Self) -> Bool {
        type == other.type && entry.st_dev == other.entry.st_dev && entry.st_ino == other.entry.st_ino
            && entry.st_birthtimespec.tv_sec == other.entry.st_birthtimespec.tv_sec
            && entry.st_birthtimespec.tv_nsec == other.entry.st_birthtimespec.tv_nsec
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isSameEntry(as: rhs) && lhs.entry.st_size == rhs.entry.st_size
            && lhs.entry.st_mtimespec.tv_sec == rhs.entry.st_mtimespec.tv_sec
            && lhs.entry.st_mtimespec.tv_nsec == rhs.entry.st_mtimespec.tv_nsec
    }

    init(entry: stat) { self.entry = entry }

    init(descriptor: Int32, at url: URL) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else {
            throw filesystemFailure(at: url, action: "could not inspect open entry", code: errno)
        }
        self.init(entry: info)
    }
}

fileprivate final class PNGDirectory {
    let url: URL
    let descriptor: Int32
    let identity: PathSnapshot

    init(_ url: URL, parent: PNGDirectory? = nil) throws {
        self.url = url
        let flags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        let fd = parent.map { openat($0.descriptor, url.lastPathComponent, flags) } ?? open(url.path, flags)
        guard fd >= 0 else {
            throw filesystemFailure(at: url, action: "could not create directory: expected a real directory", code: errno)
        }
        do {
            identity = try PathSnapshot(descriptor: fd, at: url)
        } catch {
            close(fd)
            throw error
        }
        descriptor = fd
    }

    deinit { close(descriptor) }

    func url(for name: String) -> URL { url.appendingPathComponent(name, isDirectory: false) }

    func snapshot(_ name: String) throws -> PathSnapshot? {
        try Self.snapshot(name, in: descriptor, at: url(for: name))
    }

    static func snapshot(_ name: String, in descriptor: Int32, at url: URL) throws -> PathSnapshot? {
        var info = stat()
        if fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 { return PathSnapshot(entry: info) }
        let code = errno
        if code == ENOENT { return nil }
        throw filesystemFailure(at: url, action: "could not inspect path", code: code)
    }

    func rename(_ name: String, to target: PNGDirectory, as newName: String, flags: Int32,
                reporting path: URL, action: String) throws {
        guard renameatx_np(descriptor, name, target.descriptor, newName, UInt32(flags)) == 0 else {
            throw filesystemFailure(at: path, action: action, code: errno)
        }
    }

    // Capture into a fresh private name before checking what would be deleted.
    // If another entry was captured, put it back without replacing any arrival.
    func removeOwned(_ name: String, matching expected: PathSnapshot) {
        let retired = expected.type == S_IFDIR ? ".doorayboard-pngs.retired-\(UUID().uuidString)" : ".retired-\(UUID().uuidString)"
        let exclusive = UInt32(RENAME_EXCL)
        guard renameatx_np(descriptor, name, descriptor, retired, exclusive) == 0 else { return }
        if let captured = try? snapshot(retired), captured.isSameEntry(as: expected),
           expected.type == S_IFDIR || captured == expected,
           unlinkat(descriptor, retired, expected.type == S_IFDIR ? AT_REMOVEDIR : 0) == 0 {
            return
        }
        _ = renameatx_np(descriptor, retired, descriptor, name, exclusive)
    }
}

final class PNGStaging {
    fileprivate let output: PNGDirectory
    fileprivate let directory: PNGDirectory
    fileprivate var owned: [String: PathSnapshot] = [:]

    var url: URL { directory.url }

    fileprivate init(in output: PNGDirectory) throws {
        self.output = output
        // mkdtemp makes a mode-0700 directory on the destination filesystem.
        var template = output.url(for: ".doorayboard-pngs.XXXXXX").path.utf8CString
        let path = template.withUnsafeMutableBufferPointer { buffer in
            mkdtemp(buffer.baseAddress!).map { String(cString: $0) }
        }
        guard let path else {
            throw filesystemFailure(at: output.url, action: "could not create private staging directory", code: errno)
        }
        directory = try PNGDirectory(URL(fileURLWithPath: path, isDirectory: true), parent: output)
    }

    fileprivate var isAttached: Bool {
        guard let root = try? PNGDirectory.snapshot(output.url.path, in: AT_FDCWD, at: output.url),
              root.isSameEntry(as: output.identity),
              let stage = try? output.snapshot(url.lastPathComponent) else { return false }
        return stage.isSameEntry(as: directory.identity)
    }

    func file(_ name: String) -> File { File(staging: self, name: name) }

    struct File {
        fileprivate let staging: PNGStaging
        fileprivate let name: String

        var path: String { staging.directory.url(for: name).path }

        func write(_ data: Data) throws {
            let directory = staging.directory
            let url = directory.url(for: name)
            let fd = openat(directory.descriptor, name, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o666)
            guard fd >= 0 else { throw filesystemFailure(at: url, action: "could not write PNG", code: errno) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer {
                withExtendedLifetime(file) {
                    staging.owned[name] = try? PathSnapshot(descriptor: fd, at: url)
                }
            }
            do {
                try file.write(contentsOf: data)
            } catch {
                throw RenderFailure(path: path, reason: "could not write PNG: \(error.localizedDescription)")
            }
        }
    }

    fileprivate func clean() {
        // Don't clean the moved workspace, or recurse into its replacement.
        guard isAttached else { return }
        for (name, identity) in owned {
            guard (try? directory.snapshot(name)) == identity else { continue }
            directory.removeOwned(name, matching: identity)
        }
        if isAttached, (try? FileManager.default.contentsOfDirectory(atPath: url.path).isEmpty) == true {
            output.removeOwned(url.lastPathComponent, matching: directory.identity)
        }
    }
}

struct PNGPublication {
    enum RenamePoint { case prepared, published }

    private let name: String
    private let staging: PNGStaging
    private let original: PathSnapshot?
    private var published: PathSnapshot?
    private var displaced: PathSnapshot?

    private func backupName(for original: PathSnapshot) -> String { ".previous-\(name).\(original.recoveryToken)" }
    private var destination: URL { staging.output.url(for: name) }

    private init(name: String, staging: PNGStaging) throws {
        self.name = name
        self.staging = staging
        original = try staging.output.snapshot(name)
        if let original, original.type != S_IFREG {
            throw RenderFailure(path: destination.path, reason: "expected a regular PNG destination, not a link or special file")
        }
    }

    private mutating func publish(afterRename: (String, RenamePoint) throws -> Void) throws {
        let action = "could not publish PNG"
        let stage = staging.directory
        let output = staging.output
        let conflict = RenderFailure(path: destination.path, reason: "\(action): destination or staging changed while rendering")
        guard staging.isAttached else { throw conflict }
        guard let rendered = staging.owned[name], try stage.snapshot(name) == rendered else {
            throw RenderFailure(path: destination.path, reason: "\(action): staged file is missing or not the rendered PNG")
        }
        if let original {
            let backup = backupName(for: original)
            guard try output.snapshot(name) == original else { throw conflict }
            // Put the new PNG at the recovery name first. The exchange then
            // installs it and preserves the displaced entry in one operation.
            try stage.rename(name, to: stage, as: backup, flags: RENAME_EXCL, reporting: destination, action: action)
            staging.owned[name] = nil
            staging.owned[backup] = rendered
            try afterRename(name, .prepared)
            guard try stage.snapshot(backup) == rendered, staging.isAttached else { throw conflict }
            try stage.rename(backup, to: output, as: name, flags: RENAME_SWAP, reporting: destination, action: action)
            published = rendered
            staging.owned[backup] = nil
            displaced = try stage.snapshot(backup)
            if displaced == original { staging.owned[backup] = original }
            guard displaced == original, try output.snapshot(name) == rendered else { throw conflict }
        } else {
            try stage.rename(name, to: output, as: name, flags: RENAME_EXCL, reporting: destination, action: action)
            published = rendered
            staging.owned[name] = nil
            guard try output.snapshot(name) == rendered else { throw conflict }
        }
        try afterRename(name, .published)
        guard staging.isAttached else { throw conflict }
    }

    private func rollBack() throws {
        guard let published else { return }
        let action = "could not roll back PNG"
        let stage = staging.directory
        let output = staging.output
        let current = try output.snapshot(name)
        let conflict = RenderFailure(path: destination.path, reason: "\(action): destination or recovery entry changed")
        if let original {
            let backup = backupName(for: original)
            guard let displaced, try stage.snapshot(backup) == displaced else { throw conflict }
            if current == nil {
                try stage.rename(backup, to: output, as: name, flags: RENAME_EXCL, reporting: destination, action: action)
                staging.owned[backup] = nil
            } else {
                guard current == published else { throw conflict }
                try stage.rename(backup, to: output, as: name, flags: RENAME_SWAP, reporting: destination, action: action)
                staging.owned[backup] = nil
                guard try stage.snapshot(backup) == published else { throw conflict }
                staging.owned[backup] = published
            }
            guard try output.snapshot(name) == displaced else { throw conflict }
        } else if current == published {
            try output.rename(name, to: stage, as: name, flags: RENAME_EXCL, reporting: destination, action: action)
            if try stage.snapshot(name) == published {
                staging.owned[name] = published
            } else {
                try stage.rename(name, to: output, as: name, flags: RENAME_EXCL, reporting: destination, action: action)
                throw conflict
            }
        }
    }

    static func publishPNGs(named filenames: [String], to outputDir: String,
                            afterRename: (String, RenamePoint) throws -> Void = { _, _ in },
                            render: (PNGStaging) throws -> Void) throws {
        let directory = URL(fileURLWithPath: outputDir, isDirectory: true).standardizedFileURL
        if try PNGDirectory.snapshot(directory.path, in: AT_FDCWD, at: directory) == nil {
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            } catch {
                throw RenderFailure(path: directory.path, reason: "could not create directory: \(error.localizedDescription)")
            }
        }
        let staging = try PNGStaging(in: PNGDirectory(directory))
        var keepStaging = false
        defer { if !keepStaging { staging.clean() } }

        var files = try filenames.map { try PNGPublication(name: $0, staging: staging) }
        try render(staging)

        var attempted = 0
        do {
            for index in files.indices {
                attempted += 1
                try files[index].publish(afterRename: afterRename)
            }
        } catch {
            var unrestored: [String] = []
            for file in files.prefix(attempted).reversed() {
                do {
                    try file.rollBack()
                } catch {
                    unrestored.append(file.name)
                }
            }
            if !unrestored.isEmpty {
                keepStaging = true
                throw RenderFailure(
                    path: staging.url.path,
                    reason: "\(error); could not roll back \(unrestored.joined(separator: ", ")); staging retained"
                )
            }
            throw error
        }
    }
}
