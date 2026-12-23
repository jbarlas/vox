import ArgumentParser
import Foundation
import VoxKit

struct ConfigCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "config",
        abstract: "Inspect and edit the config shared by the CLI and the menu bar app.",
        subcommands: [
            Initialize.self, Get.self, Set.self, List.self, Path.self, Vocab.self, Providers.self,
        ]
    )

    struct Initialize: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "init",
            abstract: "Write a starter config. Idempotent unless --force is given."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Model to record in the new config.")
        var model: String?

        @Flag(help: "Overwrite an existing config.")
        var force = false

        func run() throws {
            do {
                let store = configOptions.store
                let created = try store.initializeIfNeeded(force: force, model: model)
                Stderr.write(
                    created
                        ? "Wrote \(store.paths.configFile.path)"
                        : "Config already exists at \(store.paths.configFile.path) (use --force to overwrite)"
                )
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Get: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print one config value.")

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Config key, e.g. model or llm.base_url.")
        var key: String

        func run() throws {
            do {
                Stdout.write(try ConfigKeys.get(key, from: try configOptions.loadConfig()))
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Set: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change one config value.",
            discussion: """
                Two keys delete data, without a prompt (config set is explicit, and scripts use it): \
                output.keep_recordings off (or a shorter period) deletes the kept recordings it no longer covers \
                at once, and output.session_history_limit below the number of entries makes the next dictation \
                delete the oldest transcripts with their recordings. Both say what they deleted or will delete.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        @Argument(help: "Config key, e.g. model or llm.base_url.")
        var key: String

        @Argument(help: "New value. Use auto/off/none to clear an optional field.")
        var value: String

        func run() throws {
            do {
                let store = configOptions.store
                let updated = try store.update { config in
                    try ConfigKeys.set(key, to: value, in: &config)
                }
                if key == "output.keep_recordings" {
                    // Off means off now, not at the next sweep: delete what is
                    // kept (or what a shorter period no longer covers). A
                    // running app re-reads the setting before every save.
                    let swept = RecordingStore(paths: configOptions.paths)
                        .sweep(retention: updated.output.keepRecordings)
                    if swept.expired > 0 {
                        Stderr.write("Deleted \(swept.expired) kept recording\(swept.expired == 1 ? "" : "s").")
                    }
                }
                if key == "output.session_history_limit", let limit = updated.output.sessionHistoryLimit,
                    let entries = try? SessionHistory(paths: configOptions.paths, limit: nil).entries().count, entries > limit
                {
                    Stderr.write("History holds \(entries) entries: the next dictation deletes the oldest \(entries - limit), with their recordings.")
                }
                Stdout.write(try ConfigKeys.get(key, from: updated))
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct List: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print every config key and value.")

        @OptionGroup var configOptions: ConfigOptions

        @Flag(help: "Print the raw config JSON instead of a key/value table.")
        var json = false

        func run() throws {
            do {
                let config = try configOptions.loadConfig()
                if json {
                    Stdout.write(try VoxJSON.string(config, pretty: true))
                    return
                }
                let width = ConfigKeys.all.map(\.count).max() ?? 0
                for key in ConfigKeys.all {
                    let value = try ConfigKeys.get(key, from: config)
                    Stdout.write(key.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + value)
                }
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }
    }

    struct Providers: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List the known OpenAI-compatible LLM endpoints.",
            discussion: """
                `vox config set llm.provider <id>` points every LLM mode at one of these; \
                `vox modes add <name> --provider <id>` points a single mode at it. Either \
                sets the endpoint and the key variable, and leaves the model to you — no \
                two providers share model ids. The key itself is only ever read from the \
                environment, never written to config.json.
                """
        )

        @OptionGroup var configOptions: ConfigOptions

        func run() throws {
            let current = (try? configOptions.loadConfig())?.llm.provider
            let environment = ProcessInfo.processInfo.environment
            for provider in LLMProviderCatalog.all {
                let marker = provider.id == current?.id ? "*" : " "
                Stdout.write(
                    "\(marker) \(provider.id.padding(toLength: 10, withPad: " ", startingAt: 0)) "
                        + provider.baseURL
                )
                if let envVar = provider.apiKeyEnvVar {
                    let state = environment[envVar]?.isEmpty == false ? "set" : "not set"
                    Stdout.write("    key: \(envVar) (\(state) here)")
                }
                Stdout.write("    models: \(provider.exampleModels.joined(separator: ", ")) (examples)")
                if let note = provider.note {
                    Stdout.write("    \(note)")
                }
            }
        }
    }

    struct Path: ParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Print the config file path.")

        @OptionGroup var configOptions: ConfigOptions

        func run() {
            Stdout.write(configOptions.paths.configFile.path)
        }
    }

    struct Vocab: ParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage the custom vocabulary injected as whisper.cpp's initial prompt."
        )

        @OptionGroup var configOptions: ConfigOptions

        @Option(help: "Add these comma-separated terms.")
        var add: String?

        @Option(help: "Remove these comma-separated terms.")
        var remove: String?

        @Flag(help: "Remove every term.")
        var clear = false

        @Flag(help: "Print the initial prompt that will be sent to whisper.cpp.")
        var showPrompt = false

        func run() throws {
            do {
                let store = configOptions.store
                var config = try store.load()
                var mutated = false

                if clear {
                    config.vocabulary = []
                    mutated = true
                }
                if let add {
                    config.vocabulary = VocabInjector.normalize(config.vocabulary + Self.terms(add))
                    mutated = true
                }
                if let remove {
                    // Fully qualified: `Set` resolves to the sibling subcommand
                    // struct inside this scope.
                    let dropped = Swift.Set(Self.terms(remove).map { $0.lowercased() })
                    config.vocabulary = config.vocabulary.filter { !dropped.contains($0.lowercased()) }
                    mutated = true
                }
                if mutated {
                    try store.save(config)
                }
                if showPrompt {
                    // What whisper.cpp actually receives: user terms plus seeded ones.
                    let seeded = CorpusVocabularyStore(paths: configOptions.paths).loadForInference()
                    let entries = VocabularyEntry.merge(user: config.vocabulary, corpus: seeded)
                    Stdout.write(VocabInjector.initialPrompt(entries: entries) ?? "(no prompt)")
                } else {
                    for term in config.vocabulary { Stdout.write(term) }
                }
            } catch {
                voxError(from: error).printToStderr()
                throw voxExitCode(for: error)
            }
        }

        private static func terms(_ raw: String) -> [String] {
            raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        }
    }
}
