import Foundation

/// Writes edited text back to disk.
///
/// The write is in place (truncate + write through the existing path), like VS Code,
/// not an atomic temp-file rename. That keeps the inode, so the file's permissions
/// (a `.env` at 0600 stays 0600), owner, extended attributes, hardlinks and symlinks
/// are all untouched. The trade-off is that a crash mid-write can leave a partial file;
/// files here are capped at `FileLoader.maxBytes`, so that window is tiny.
public enum FileSaver {
    public enum Failure: Error, Equatable {
        /// The text has characters the file's encoding can't represent (e.g. emoji in a Latin-1 file).
        case unencodable
        /// The file changed on disk (or vanished) since it was loaded; saving would clobber that.
        case changedOnDisk
        case writeFailed(String)
    }

    public static func modificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Saves `text` to `path` and returns the file's new modification date.
    /// - Parameter expected: the modification date seen when the file was loaded. When it no
    ///   longer matches, the save is refused with `.changedOnDisk`. Pass nil to overwrite anyway.
    @discardableResult
    public static func save(_ text: String, encoding: String.Encoding, to path: String,
                            ifUnmodifiedSince expected: Date?) throws -> Date? {
        guard let data = text.data(using: encoding, allowLossyConversion: false) else { throw Failure.unencodable }
        if let expected, modificationDate(path) != expected { throw Failure.changedOnDisk }
        // O_CREAT only matters on a forced save of a file deleted meanwhile; an existing
        // file keeps its own mode, since open() ignores the mode argument for it.
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0o644)
        guard fd >= 0 else { throw Failure.writeFailed(String(cString: strerror(errno))) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.close()
        } catch {
            throw Failure.writeFailed(error.localizedDescription)
        }
        return modificationDate(path)
    }
}
