import ArgumentParser
import Foundation
import VoxKit

/// Progress and diagnostics go to stderr so `--output json` keeps stdout a
/// single parseable document.
enum Stderr {
    /// Where Vox's own messages go: the real stderr, even while
    /// `StderrMute` sends libraries' output (file descriptor 2) nowhere.
    nonisolated(unsafe) static var handle = FileHandle.standardError

    static func write(_ message: String) {
        handle.write(Data((message + "\n").utf8))
    }
}

/// Sends whatever libraries write to file descriptor 2 (FluidAudio's
/// `[Profiling]` lines, which bypass its logger) to /dev/null, while Vox's
/// own `Stderr.write` messages still reach the terminal.
enum StderrMute {
    nonisolated(unsafe) private static var saved: Int32 = -1

    static func begin() {
        guard saved < 0 else { return }
        let null = open("/dev/null", O_WRONLY)
        guard null >= 0 else { return }
        saved = dup(STDERR_FILENO)
        guard saved >= 0 else { close(null); return }
        Stderr.handle = FileHandle(fileDescriptor: saved, closeOnDealloc: false)
        dup2(null, STDERR_FILENO)
        close(null)
    }

    static func end() {
        guard saved >= 0 else { return }
        dup2(saved, STDERR_FILENO)
        close(saved)
        saved = -1
        Stderr.handle = FileHandle.standardError
    }
}

enum Stdout {
    static func write(_ message: String) {
        FileHandle.standardOutput.write(Data((message + "\n").utf8))
    }
}

extension VoxError {
    /// Human-readable failure on stderr for interactive use.
    func printToStderr() {
        Stderr.write("vox: \(message)")
        if let detail, !detail.isEmpty {
            Stderr.write("      \(detail)")
        }
    }
}

/// Converts any thrown error into a `VoxError` and then into an `ExitCode`,
/// which is how the CLI keeps its exit-status contract with agent harnesses.
///
/// Named `voxExitCode` (not `exitCode`) to avoid colliding with
/// `ParsableArguments.exitCode(for:)`, which every command struct inherits
/// as a static member of the same name and signature.
func voxExitCode(for error: Error) -> ExitCode {
    ExitCode(voxError(from: error).exitCode)
}

func voxError(from error: Error) -> VoxError {
    if let error = error as? VoxError { return error }
    if error is CancellationError {
        return VoxError(code: .cancelled, message: "Cancelled")
    }
    return VoxError(
        code: .internalError,
        message: error.localizedDescription,
        detail: String(describing: error)
    )
}

struct ConfigOptions: ParsableArguments {
    @Option(
        name: .customLong("config-dir"),
        help: "Support directory holding config.json and models (overrides $VOX_HOME)."
    )
    var configDirectory: String?

    var paths: VoxPaths {
        if let configDirectory {
            return VoxPaths(
                supportDirectory: URL(fileURLWithPath: (configDirectory as NSString).expandingTildeInPath)
            )
        }
        return VoxPaths()
    }

    var store: ConfigStore { ConfigStore(paths: paths) }

    func loadConfig() throws -> VoxConfig {
        try store.load()
    }
}

func formatSize(megabytes: Int) -> String {
    megabytes >= 1024
        ? String(format: "%.1f GB", Double(megabytes) / 1024)
        : "\(megabytes) MB"
}

func formatSize(bytes: Int64) -> String {
    formatSize(megabytes: Int(bytes / 1_048_576))
}

/// `--yes`, or a typed yes at a terminal, before a permanent delete
/// (`CLIConfirmation`). Throws exit code 1, deleting nothing, otherwise.
func confirmDestructive(_ confirmation: DestructiveConfirmation, yes: Bool) throws {
    let interactive = isatty(FileHandle.standardInput.fileDescriptor) == 1 && isatty(FileHandle.standardError.fileDescriptor) == 1
    switch CLIConfirmation.decide(yes: yes, interactive: interactive, ask: {
        Stderr.write("\(confirmation.title)\n\(confirmation.message)")
        FileHandle.standardError.write(Data(CLIConfirmation.prompt.utf8))
        return readLine()
    }) {
    case .confirmed:
        return
    case .declined:
        Stderr.write("Cancelled. Nothing was deleted.")
        throw ExitCode(1)
    case .needsYes:
        Stderr.write("\(confirmation.message) Run again with --yes to confirm.")
        throw ExitCode(1)
    }
}
