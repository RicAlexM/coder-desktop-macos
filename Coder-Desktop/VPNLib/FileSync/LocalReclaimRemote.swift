import Foundation
import Subprocess

extension LocalReclaimInventory {
    static func sshInventory(
        host: String, root: String, paths: [String], workspaceAuthoritativePaths: Set<String>,
        progress: @escaping @Sendable (String, Int, UInt64, Bool) -> Void
    ) async throws -> [String: [String: ReclaimContent]] {
        var result: [String: [String: ReclaimContent]] = [:]
        for start in stride(from: 0, to: paths.count, by: 32) {
            try Task.checkCancellation()
            let batch = Array(paths[start ..< min(start + 32, paths.count)])
            let arguments = batch.flatMap { [workspaceAuthoritativePaths.contains($0) ? "workspace" : "match", $0] }
            let command = (["python3", "-"] + ([root] + arguments).map(shellQuote)).joined(separator: " ")
            let process = Subprocess([
                "/usr/bin/ssh", "-F", AccountTransportPaths.activeSSHConfiguration,
                "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes",
                "-o", "ConnectTimeout=10", "-o", "ServerAliveInterval=10", "-o", "ServerAliveCountMax=3",
                "--", host, command,
            ])
            let data = try await inventoryOutput(process, progress: progress)
            let decoded = try JSONDecoder().decode([String: [String: ReclaimContent]].self, from: data)
            result.merge(decoded) { _, new in new }
        }
        return result
    }

    private struct RemoteProgress: Decodable {
        let path: String
        let entries: Int
        let bytes: UInt64
        let finished: Bool
    }

    private static func inventoryOutput(
        _ process: Subprocess, progress: @escaping @Sendable (String, Int, UInt64, Bool) -> Void
    ) async throws -> Data {
        let input = AsyncStream(UInt8.self) { continuation in
            for byte in remoteScript.utf8 {
                continuation.yield(byte)
            }
            continuation.finish()
        }
        let (stdout, stderr, waitForExit) = try process.run(standardInput: input)
        return try await withTaskCancellationHandler {
            async let output = stdout.data()
            let marker = "CODER_RECLAIM_PROGRESS "
            var errorMessage = ""
            for await line in stderr.lines {
                if line.hasPrefix(marker) {
                    let data = Data(line.dropFirst(marker.count).utf8)
                    if let event = try? JSONDecoder().decode(RemoteProgress.self, from: data) {
                        progress(event.path, event.entries, event.bytes, event.finished)
                    }
                } else {
                    errorMessage = String(line.prefix(512))
                }
            }
            await waitForExit()
            try Task.checkCancellation()
            guard process.exitCode == 0 else {
                throw LocalReclaimError.configuration(
                    "Workspace verification failed." + (errorMessage.isEmpty ? "" : " " + errorMessage)
                )
            }
            return await output
        } onCancel: {
            process.kill()
        }
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The remote process only opens and reads files. Directory descriptors prevent link traversal.
    private static let remoteScript = #"""
    import os, sys, stat, hashlib, json, time

    flags = os.O_RDONLY | os.O_NOFOLLOW
    root = os.open(sys.argv[1], flags | os.O_DIRECTORY)
    device = os.fstat(root).st_dev
    current_path = ""
    workspace_authoritative = False
    pending_entries = 0
    pending_bytes = 0
    last_report = time.monotonic()

    def report(entries=0, size=0, finished=False):
        global pending_entries, pending_bytes, last_report
        pending_entries += entries
        pending_bytes += size
        now = time.monotonic()
        if finished or now - last_report >= 0.25:
            event = {"path": current_path, "entries": pending_entries,
                     "bytes": pending_bytes, "finished": finished}
            print("CODER_RECLAIM_PROGRESS " + json.dumps(event), file=sys.stderr, flush=True)
            pending_entries = pending_bytes = 0
            last_report = now

    def signature(info):
        identity = (info.st_dev, info.st_ino, info.st_mode)
        if workspace_authoritative:
            return identity
        return identity + (info.st_size, info.st_mtime_ns, info.st_ctime_ns)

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
                    child_path = relative + "/" + child if relative else child
                    try:
                        walk(fd, child, child_path, output)
                    except (OSError, ValueError, RecursionError):
                        for key in list(output):
                            if key == child_path or key.startswith(child_path + "/"):
                                del output[key]
                kind, digest = "directory", ""
            finally:
                os.close(fd)
        elif stat.S_ISREG(before.st_mode):
            fd = os.open(name, flags | os.O_NONBLOCK, dir_fd=parent)
            with os.fdopen(fd, "rb") as stream:
                if signature(os.fstat(stream.fileno())) != signature(before):
                    raise ValueError("changed")
                hash = hashlib.sha256()
                if not workspace_authoritative:
                    for chunk in iter(lambda: stream.read(1048576), b""):
                        hash.update(chunk)
                        report(size=len(chunk))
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
        report(entries=1)

    result = {}
    arguments = sys.argv[2:]
    for mode, path in zip(arguments[::2], arguments[1::2]):
        workspace_authoritative = mode == "workspace"
        current_path = path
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
            report(finished=True)
    os.close(root)
    print(json.dumps(result))
    """#
}
