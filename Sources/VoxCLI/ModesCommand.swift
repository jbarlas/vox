import AppKit
import ArgumentParser
import Foundation
import VoxKit

struct Modes: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "modes",
        abstract: "List and edit transcript post-processing modes.",
        subcommands: [List.self, Show.self, Add.self, Remove.self, SetDefault.self, App.self, Test.self, Eval.self],
        defaultSubcommand: List.self
    )

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List defined modes.")

        @OptionGroup var configOptions: ConfigOptions

        func run() throws {
            do {
                let config = try configOptions.loadConfig()
                for mode in config.modes {
                    let marker = mode.name == config.defaultMode ? "*" : " "
                    let name = mode.name.padding(toLength: 14, withPad: " ", startingAt: 0)
                    let kind = mode.kind.rawValue.padding(toLength: 8, withPad: " ", startingAt: 0)
                    Stdout.write("\(marker) \(name) \(kind) \(mode.description ?? "")")
                }
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Show: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print one mode as JSON.")

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Mode name.")
        var name: String

        func run() throws {
            do {
                guard let mode = try configOptions.loadConfig().mode(named: name) else {
                    throw VoxError.config("Unknown mode '\(name)'")
                }
                Stdout.write(try VoxJSON.string(mode, pretty: true))
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Add: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Define or replace an LLM mode.",
            discussion: """
                The prompt becomes the system prompt sent to the configured \
                OpenAI-compatible endpoint (LiteLLM by default). Point a mode at a \
                different model with --model, or at a different endpoint entirely \
                with --provider (or --base-url plus --api-key-env) — so one mode can \
                run on a hosted provider while the rest stay on the local endpoint.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Mode name.")
        var name: String

        @Option(help: "System prompt. Use - to read from stdin.")
        var prompt: String

        @Option(help: "Model name passed to the LLM endpoint, overriding llm.model.")
        var model: String?

        @Option(
            name: .customLong("provider"),
            help: ArgumentHelp(
                "Run this mode on a known provider instead of llm.base_url "
                    + "(\(LLMProviderCatalog.all.map(\.id).joined(separator: ", ")))."
            )
        )
        var provider: String?

        @Option(help: "OpenAI-compatible endpoint for this mode only, overriding llm.base_url.")
        var baseURL: String?

        @Option(
            name: .customLong("api-key-env"),
            help: ArgumentHelp(
                "Environment variable holding this mode's API key. Required for a "
                    + "remote --base-url: the global llm.api_key_env_var is not forwarded to it."
            )
        )
        var apiKeyEnv: String?

        @Option(help: "Sampling temperature for this mode.")
        var temperature: Double?

        @Option(help: "Human-readable description shown by `vox modes list`.")
        var description: String?

        @Flag(help: "Turn off the output guard, for a mode meant to rewrite (translate, summarize, expand).")
        var noOutputGuard = false

        @Option(help: "Reject output shorter than this fraction of the transcript's words (default 0.4).")
        var minWordRatio: Double?

        @Option(help: "Reject output longer than this multiple of the transcript's words (default 1.2).")
        var maxWordRatio: Double?

        func run() throws {
            do {
                let promptText: String
                if prompt == "-" {
                    let data = FileHandle.standardInput.readDataToEndOfFile()
                    promptText = String(data: data, encoding: .utf8) ?? ""
                } else {
                    promptText = prompt
                }
                var endpoint: String? = baseURL
                var keyEnvVar: String? = apiKeyEnv
                if let provider {
                    guard let preset = LLMProviderCatalog.provider(id: provider) else {
                        throw VoxError.config(
                            "Unknown provider '\(provider)'",
                            detail: "Known providers: "
                                + LLMProviderCatalog.all.map(\.id).joined(separator: ", ")
                                + ". Use --base-url and --api-key-env for anything else."
                        )
                    }
                    endpoint = baseURL ?? preset.baseURL
                    keyEnvVar = apiKeyEnv ?? preset.apiKeyEnvVar
                }
                let mode = ModeDefinition(
                    name: name,
                    kind: .llm,
                    description: description,
                    prompt: promptText,
                    model: model,
                    baseURL: endpoint,
                    apiKeyEnvVar: keyEnvVar,
                    temperature: temperature,
                    outputGuard: noOutputGuard
                        ? .disabled
                        : (minWordRatio == nil && maxWordRatio == nil
                            ? nil
                            : ModeOutputGuard(minWordRatio: minWordRatio, maxWordRatio: maxWordRatio))
                )
                _ = try configOptions.store.update { config in
                    try config.setMode(mode)
                }
                Stderr.write("Defined mode '\(name)'.")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Remove: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Delete a mode.")

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Mode name.")
        var name: String

        func run() throws {
            do {
                _ = try configOptions.store.update { config in
                    try config.removeMode(named: name)
                }
                Stderr.write("Removed mode '\(name)'.")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    /// Per-app profiles (mode and output), as the Vox window's Apps pane edits them.
    struct App: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List, set or remove per-app modes and outputs.",
            discussion: """
                When a dictation starts in the app (the hotkey, or the menu bar \
                with the app in front), Vox uses the app's mode instead of the \
                default one. `vox record` and `vox transcribe` don't use these: \
                from the CLI the app in front is the terminal, so they keep \
                --mode or default_mode. `vox modes app output` sets what the \
                app does after dictating (paste, copy, none); the CLI's own \
                --output and stdout/json are never changed by it.
                """,
            subcommands: [AppList.self, AppSet.self, AppOutputSet.self, AppRemove.self],
            defaultSubcommand: AppList.self
        )
    }

    struct AppList: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "list", abstract: "List per-app profiles: mode, output and privacy.")
        @OptionGroup var configOptions: ConfigOptions

        func run() throws {
            do {
                let config = try configOptions.loadConfig()
                let width = max(18, config.appProfileList.map { $0.displayName.count }.max() ?? 0)
                for profile in config.appProfileList {
                    let mode = profile.mode ?? "(default)"
                    let missing = profile.mode.map { config.mode(named: $0) == nil } == true
                        ? "  (mode missing: uses \(config.defaultMode))" : ""
                    var extras: [String] = []
                    if let output = profile.output { extras.append("output=\(output.cliName)") }
                    if let restore = profile.restoreClipboard { extras.append("restore-clipboard=\(restore ? "on" : "off")") }
                    if profile.skipSessionHistory { extras.append("no-history") }
                    if profile.excludeFromInsights { extras.append("no-insights") }
                    let tail = extras.isEmpty ? "" : "  " + extras.joined(separator: " ")
                    let name = profile.displayName.padding(toLength: width, withPad: " ", startingAt: 0)
                    Stdout.write("\(name) \(mode.padding(toLength: 14, withPad: " ", startingAt: 0)) \(profile.bundleId)\(missing)\(tail)")
                }
                Stdout.write("Any other app".padding(toLength: width, withPad: " ", startingAt: 0) + " " + config.defaultMode)
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct AppSet: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "set", abstract: "Use a mode for an app.")
        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "The app's bundle id, e.g. com.apple.Terminal.")
        var bundleId: String

        @Argument(help: "Mode name.")
        var mode: String

        @Option(help: "Display name for the app (default: looked up from the bundle id).")
        var name: String?

        func run() throws {
            do {
                let appName = name ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
                    .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
                let updated = try configOptions.store.update { config in
                    try config.setAppMode(bundleId: bundleId, appName: appName, mode: mode)
                }
                let rule = updated.appModeRule(for: bundleId)
                Stderr.write("\(rule?.appName ?? bundleId) now uses '\(rule?.mode ?? mode)'.")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct AppOutputSet: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "output",
            abstract: "Choose what happens after dictating in an app.",
            discussion: "paste, copy (clipboard only), none (keep in History only), or default (follow output.destination)."
        )
        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "The app's bundle id, e.g. com.brave.Browser.")
        var bundleId: String

        @Argument(help: "paste, copy, none or default.")
        var output: String

        @Option(help: "Put the clipboard back after pasting in this app: on, off or default.")
        var restoreClipboard: String?

        @Option(help: "Display name for the app (default: looked up from the bundle id).")
        var name: String?

        func run() throws {
            do {
                let choice: AppOutput?
                if output.lowercased() == "default" {
                    choice = nil
                } else if let parsed = AppOutput(cliName: output) {
                    choice = parsed
                } else {
                    throw VoxError.config("Unknown output '\(output)'", detail: "Use paste, copy, none or default.")
                }
                let restoreChoice: Bool??
                switch restoreClipboard?.lowercased() {
                case nil: restoreChoice = .none
                case "default": restoreChoice = .some(nil)
                case "on", "true", "yes": restoreChoice = .some(true)
                case "off", "false", "no": restoreChoice = .some(false)
                case let other?:
                    throw VoxError.config("Unknown --restore-clipboard '\(other)'", detail: "Use on, off or default.")
                }
                let appName = name ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId)
                    .map { FileManager.default.displayName(atPath: $0.path).replacingOccurrences(of: ".app", with: "") }
                let updated = try configOptions.store.update { config in
                    let existing = config.appOutputRule(for: bundleId)
                    try config.setAppOutput(
                        bundleId: bundleId, appName: appName, output: choice,
                        restoreClipboard: restoreChoice ?? existing?.restoreClipboard
                    )
                }
                let rule = updated.appOutputRule(for: bundleId)
                let what = rule?.output?.title ?? "the default (\(updated.output.destination.rawValue))"
                Stderr.write("\(rule?.appName ?? bundleId): after dictating, \(what).")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct AppRemove: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "remove",
            abstract: "Remove an app's mode and output settings (its privacy rules stay)."
        )
        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "The app's bundle id.")
        var bundleId: String

        func run() throws {
            do {
                var removed = false
                _ = try configOptions.store.update { config in removed = config.removeAppProfile(bundleId: bundleId) }
                guard removed else { throw VoxError.config("No app settings for '\(bundleId)'") }
                Stderr.write("Removed; that app uses the default mode and output again.")
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct SetDefault: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "set-default",
            abstract: "Choose the mode used when none is passed."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Mode name.")
        var name: String

        func run() throws {
            do {
                let updated = try configOptions.store.update { config in
                    try ConfigKeys.set("default_mode", to: name, in: &config)
                }
                Stdout.write(updated.defaultMode)
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Test: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Run a mode against text instead of the microphone.",
            discussion: "The fastest way to check an LLM mode's prompt and LiteLLM routing."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Mode name.")
        var name: String

        @Argument(help: "Text to process. Use - to read from stdin.")
        var text: String

        func run() async throws {
            do {
                let config = try configOptions.loadConfig()
                guard let mode = config.mode(named: name) else {
                    throw VoxError.config("Unknown mode '\(name)'")
                }
                let input: String
                if text == "-" {
                    input = String(data: FileHandle.standardInput.readDataToEndOfFile(), encoding: .utf8) ?? ""
                } else {
                    input = text
                }
                // Same glossary the pipeline sends, so the test reflects a real dictation.
                let vocabulary = VocabularyEntry.merge(
                    user: config.vocabulary,
                    corpus: CorpusVocabularyStore(paths: configOptions.paths).loadForInference()
                )
                let result = try await ModeRunner(llmConfig: config.llm).run(
                    transcript: input,
                    mode: mode,
                    vocabulary: vocabulary,
                    seededToRemote: config.sendsSeededVocabToRemoteLLM
                )
                Stdout.write(result.text)
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }
}
