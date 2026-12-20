import Foundation
import Subprocess

extension LocalReclaimInventory {
    static func sshInventory(
        host: String, root: String, paths: [String]
    ) async throws -> [String: [String: ReclaimContent]] {
        var result: [String: [String: ReclaimContent]] = [:]
        for start in stride(from: 0, to: paths.count, by: 32) {
            try Task.checkCancellation()
            let batch = Array(paths[start ..< min(start + 32, paths.count)])
            let command = (["python3", "-"] + ([root] + batch).map(shellQuote)).joined(separator: " ")
            let data = try await Subprocess.data(
                for: ["/usr/bin/ssh", "-F", "none", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                      "-o", "ConnectTimeout=10", "--", host, command],
                standardInput: remoteScript
            )
            let decoded = try JSONDecoder().decode([String: [String: ReclaimContent]].self, from: data)
            result.merge(decoded) { _, new in new }
        }
        return result
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The remote process only opens and reads files. Directory descriptors prevent link traversal.
    private static let remoteScript = #"""
    import os, sys, stat, hashlib, json

    flags = os.O_RDONLY | os.O_NOFOLLOW
    root = os.open(sys.argv[1], flags | os.O_DIRECTORY)
    device = os.fstat(root).st_dev

    def signature(info):
        return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
                info.st_mtime_ns, info.st_ctime_ns)

    def walk(parent, name, relative, output):
        before = os.stat(name, dir_fd=parent, follow_symlinks=False)
        if before.st_dev != device:
            raise ValueError("mount")
        if stat.S_ISDIR(before.st_mode):
            fd = os.open(name, flags | os.O_DIRECTORY, dir_fd=parent)
            try:
                if signature(os.fstat(fd)) != signature(before):
                    raise ValueError("changed")
                for child in os.listdir(fd):
                    walk(fd, child, relative + "/" + child if relative else child, output)
                kind, digest = "directory", ""
            finally:
                os.close(fd)
        elif stat.S_ISREG(before.st_mode):
            fd = os.open(name, flags | os.O_NONBLOCK, dir_fd=parent)
            with os.fdopen(fd, "rb") as stream:
                if signature(os.fstat(stream.fileno())) != signature(before):
                    raise ValueError("changed")
                hash = hashlib.sha256()
                for chunk in iter(lambda: stream.read(1048576), b""):
                    hash.update(chunk)
                if signature(os.fstat(stream.fileno())) != signature(before):
                    raise ValueError("changed")
            kind, digest = "file", hash.hexdigest()
        elif stat.S_ISLNK(before.st_mode):
            kind = "link"
            digest = hashlib.sha256(os.fsencode(os.readlink(name, dir_fd=parent))).hexdigest()
        else:
            raise ValueError("unsupported file")
        if signature(os.stat(name, dir_fd=parent, follow_symlinks=False)) != signature(before):
            raise ValueError("changed")
        output[relative] = {"kind": kind, "digest": digest}

    result = {}
    for path in sys.argv[2:]:
        fd = os.dup(root)
        try:
            parts = path.split("/")
            if any(p in ("", ".", "..") for p in parts):
                raise ValueError("invalid path")
            for part in parts[:-1]:
                child = os.open(part, flags | os.O_DIRECTORY, dir_fd=fd)
                os.close(fd)
                fd = child
                if os.fstat(fd).st_dev != device:
                    raise ValueError("mount")
            output = {}
            walk(fd, parts[-1], "", output)
            result[path] = output
        except (OSError, ValueError, RecursionError):
            pass
        finally:
            os.close(fd)
    os.close(root)
    print(json.dumps(result))
    """#
}
