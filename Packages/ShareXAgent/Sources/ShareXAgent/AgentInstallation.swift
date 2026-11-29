import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

public enum AgentInstallation {
    private static let marker = "# ShareX managed CLI v1"

    public static func shellQuote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\"'\"'") + "'" }

    public static func registrationCommand(client: String, executable: URL) -> String {
        let command = shellQuote(executable.resolvingSymlinksInPath().path) + " --agent mcp"
        return client == "claude" ? "claude mcp add --transport stdio --scope user sharex -- " + command : "codex mcp add sharex -- " + command
    }

    public static func wrapper(executable: URL) -> String {
        "#!/bin/sh\n\(marker)\nexec \(shellQuote(executable.resolvingSymlinksInPath().path)) --agent \"$@\"\n"
    }

    @discardableResult
    public static func install(executable: URL, home: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> URL {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw AgentFailure(.storageFailed, "The ShareX app executable is unavailable. Move ShareX to Applications and reopen it.")
        }
        guard home.isFileURL, home.path.hasPrefix("/"), !home.path.utf8.contains(0) else {
            throw AgentFailure(.storageFailed, "Installation paths must be absolute local paths.")
        }
        var dirFD = open(home.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard dirFD >= 0 else {
            throw AgentFailure(.storageFailed, "CLI folders must be real directories owned by this user and not writable by other users: \(home.path)")
        }
        defer { close(dirFD) }
        var homeInfo = stat()
        guard fstat(dirFD, &homeInfo) == 0, InstallationPaths.isPrivateUserDirectory(homeInfo) else {
            throw AgentFailure(.storageFailed, "CLI folders must be real directories owned by this user and not writable by other users: \(home.path)")
        }
        var currentPath = home
        for name in [".local", "bin"] {
            currentPath = currentPath.appendingPathComponent(name, isDirectory: true)
            if mkdirat(dirFD, name, 0o755) != 0, errno != EEXIST {
                throw AgentFailure(.storageFailed, "Cannot create \(currentPath.path).")
            }
            let next = openat(dirFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard next >= 0 else {
                throw AgentFailure(.storageFailed, "CLI folders must be real directories owned by this user and not writable by other users: \(currentPath.path)")
            }
            close(dirFD); dirFD = next
            var info = stat()
            guard fstat(dirFD, &info) == 0, InstallationPaths.isPrivateUserDirectory(info) else {
                throw AgentFailure(.storageFailed, "CLI folders must be real directories owned by this user and not writable by other users: \(currentPath.path)")
            }
        }
        let destination = currentPath.appendingPathComponent("sharex")
        var original = stat()
        let exists = fstatat(dirFD, "sharex", &original, AT_SYMLINK_NOFOLLOW) == 0
        if !exists, errno != ENOENT { throw AgentFailure(.storageFailed, "Cannot inspect \(destination.path).") }
        if exists {
            guard InstallationPaths.isSafeCommandFile(original) else {
                throw AgentFailure(.storageFailed, "A different file exists at \(destination.path). Move it before installing ShareX CLI.")
            }
            let descriptor = openat(dirFD, "sharex", O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { throw AgentFailure(.storageFailed, "Cannot inspect existing CLI.") }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            var opened = stat()
            guard fstat(descriptor, &opened) == 0, opened.st_ino == original.st_ino, opened.st_dev == original.st_dev else {
                throw AgentFailure(.storageFailed, "The existing command changed during setup. Run setup again.")
            }
            guard let data = try handle.read(upToCount: 16_385), String(decoding: data, as: UTF8.self).hasPrefix("#!/bin/sh\n\(marker)\n") else {
                throw AgentFailure(.storageFailed, "A different command exists at \(destination.path). Move it before installing ShareX CLI.")
            }
            try handle.close()
        }
        let temporaryName = ".sharex-\(UUID().uuidString)"
        let descriptor = openat(dirFD, temporaryName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o755)
        guard descriptor >= 0 else { throw AgentFailure(.storageFailed, "Cannot write the CLI wrapper.") }
        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        var linkedTemp = true
        defer { if linkedTemp { _ = unlinkat(dirFD, temporaryName, 0) } }
        try handle.write(contentsOf: Data(wrapper(executable: executable).utf8))
        guard fchmod(descriptor, 0o755) == 0, fsync(descriptor) == 0 else { throw AgentFailure(.storageFailed, "Cannot save the CLI wrapper.") }
        try handle.close()
        if exists {
            var current = stat()
            guard fstatat(dirFD, "sharex", &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_ino == original.st_ino, current.st_dev == original.st_dev else {
                throw AgentFailure(.storageFailed, "The existing command changed during setup. Run setup again.")
            }
            guard renameat(dirFD, temporaryName, dirFD, "sharex") == 0 else { throw AgentFailure(.storageFailed, "Cannot update the CLI wrapper.") }
            linkedTemp = false
        } else {
            guard linkat(dirFD, temporaryName, dirFD, "sharex", 0) == 0 else {
                throw AgentFailure(.storageFailed, "A command already exists at \(destination.path). No file was replaced.")
            }
            _ = unlinkat(dirFD, temporaryName, 0)
            linkedTemp = false
        }
        guard fsync(dirFD) == 0 else { throw AgentFailure(.storageFailed, "Cannot synchronize the CLI folder.") }
        return destination
    }
}
