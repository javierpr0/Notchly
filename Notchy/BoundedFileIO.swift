import Foundation
import Darwin

nonisolated enum BoundedFileIO {
    enum Failure: Error { case invalidFile, tooLarge, writeFailed }

    static func read(at url: URL, maxBytes: Int, tail: Bool = false, discardLeadingLine: Bool = false, privateFile: Bool = false, allowPrefix: Bool = false,
                     checkCancellation: () throws -> Void = {}) throws -> Data {
        try checkCancellation()
        if privateFile { try prepareDirectory(url.deletingLastPathComponent()) }
        let descriptor = open(url.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
        guard descriptor >= 0 else { throw posixError(at: url) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw posixError(at: url) }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_size >= 0 else { throw Failure.invalidFile }
        if privateFile {
            guard info.st_uid == getuid() else { throw Failure.invalidFile }
            guard fchmod(descriptor, 0o600) == 0 else { throw posixError(at: url) }
        }
        if !tail && !allowPrefix && info.st_size > maxBytes { throw Failure.tooLarge }
        if tail && info.st_size > maxBytes {
            try handle.seek(toOffset: UInt64(info.st_size - off_t(maxBytes)))
        }
        var result = Data()
        while result.count < maxBytes {
            try checkCancellation()
            let chunk = try handle.read(upToCount: min(64 * 1024, maxBytes - result.count)) ?? Data()
            if chunk.isEmpty { break }
            result.append(chunk)
        }
        try checkCancellation()
        if !tail && !allowPrefix && result.count == maxBytes, !(try handle.read(upToCount: 1) ?? Data()).isEmpty {
            throw Failure.tooLarge
        }
        if tail && discardLeadingLine && info.st_size > maxBytes {
            guard let newline = result.firstIndex(of: 10) else { return Data() }
            return Data(result.suffix(from: result.index(after: newline)))
        }
        return result
    }

    static func posixError(at url: URL, code: Int32 = errno) -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSFilePathErrorKey: url.path])
    }

    static func cleanTail(_ data: Data, maxBytes: Int) -> Data {
        guard data.count > maxBytes else { return data }
        let tail = data.suffix(maxBytes)
        if let newline = tail.firstIndex(of: 10) { return Data(tail.suffix(from: tail.index(after: newline))) }
        return Data(tail)
    }

    static func prepareDirectory(_ url: URL) throws {
        var info = stat()
        if lstat(url.path, &info) != 0 {
            guard errno == ENOENT else { throw posixError(at: url) }
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        guard lstat(url.path, &info) == 0 else { throw posixError(at: url) }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == getuid() else { throw Failure.invalidFile }
        guard chmod(url.path, 0o700) == 0 else { throw posixError(at: url) }
    }

    static func writePrivate(_ data: Data, to url: URL) throws {
        try prepareDirectory(url.deletingLastPathComponent())
        let temporary = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        let descriptor = open(temporary.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw posixError(at: temporary) }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer {
            try? handle.close()
            try? FileManager.default.removeItem(at: temporary)
        }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temporary.path, url.path) == 0 else { throw posixError(at: url) }
    }
}
