import ArgumentParser
import Foundation
import VoxCore
import VoxKit

struct Permissions: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "permissions",
        abstract: "Check (and optionally request) the permissions Vox needs.",
        discussion: """
            Microphone access is required. Accessibility is only needed for the \
            autoPaste output destination — the JSON/agent path needs neither a \
            GUI nor Accessibility.
            """
    )

    @Flag(help: "Trigger the system prompts, and open System Settings, for anything not yet granted.")
    var request = false

    func run() async throws {
        var allGranted = true

        let microphone = request
            ? await AudioCapture.requestPermission()
            : AudioCapture.hasPermission
        Stdout.write("microphone     \(microphone ? "granted" : "denied")")
        if !microphone && request && AudioCapture.isDenied {
            // macOS never prompts again once access was refused.
            AudioCapture.openMicrophoneSettings()
            Stderr.write("Opened Microphone settings; switch Vox on, then re-run.")
        }
        allGranted = allGranted && microphone

        let accessibility = OutputRouter.hasAccessibilityPermission
        Stdout.write("accessibility  \(accessibility ? "granted" : "not granted (only needed for autoPaste)")")
        if !accessibility && request {
            OutputRouter.promptForAccessibilityPermission()
            Stderr.write(
                "Opened Accessibility settings; switch Vox on, then re-run. "
                    + PermissionSettingsPane.accessibility.alreadyListedHint)
        }

        guard allGranted else {
            throw ExitCode(VoxErrorCode.permission.exitCode)
        }
    }
}
