import Foundation
import Model
import Storage
import Utility

@MainActor
public struct CommandLineBuilder {
    public static var defaultSettings: @MainActor () -> AppSettings = { AppSettings.default }
    public static var repoService: @MainActor () -> RepoService = { RepoService.shared }

    public static var llamaServerPath: URL {
        let repoSvc = repoService()
        if let repo = repoSvc.reposConfig.repos["llama-cpp"] {
            return repoSvc.repoLocalURL(for: repo)
                .appendingPathComponent("build/bin/llama-server")
        }
        return PathResolver.reposDirectoryURL(for: defaultSettings())
            .appendingPathComponent("llama-cpp/build/bin/llama-server")
    }

    public static var mlxServerPath: URL {
        let path = defaultSettings().mlxVenvPath
        return URL(fileURLWithPath: PathResolver.expandTilde(path))
    }

    public static var uvPath: URL {
        let path = defaultSettings().uvPath
        return URL(fileURLWithPath: PathResolver.expandTilde(path))
    }

    public static var mlxProxyRepoPath: URL {
        let repoSvc = repoService()
        if let repo = repoSvc.reposConfig.repos["claude-code-mlx-proxy"] {
            return repoSvc.repoLocalURL(for: repo)
        }
        return PathResolver.reposDirectoryURL(for: defaultSettings())
            .appendingPathComponent("claude-code-mlx-proxy")
    }

    public static let mlxBackendPort = 8080
    public static let mlxProxyPort = 8888

    public static let sandboxProfile = """
    (version 1)
    (allow default)
    (deny network-outbound (remote ip "*:*"))
    (allow network-outbound (remote ip "localhost:*"))
    """

    public static func serverPath(for model: ModelConfig) -> URL {
        model.isMLX ? mlxServerPath : llamaServerPath
    }

    public static func buildArguments(for model: ModelConfig) -> [String] {
        model.isMLX ? buildMLXArguments(for: model) : buildLlamaArguments(for: model)
    }

    public static func buildMLXArguments(for model: ModelConfig) -> [String] {
        var args: [String] = []

        if let hfRepo = model.hfRepo {
            args += ["--model", hfRepo]
        } else if let modelPath = model.modelPath {
            args += ["--model", expandTilde(modelPath)]
        }

        args += ["--port", String(mlxBackendPort)]

        if model.trustRemoteCode == true {
            args.append("--trust-remote-code")
        }

        if let chatTemplateArgs = model.chatTemplateArgs {
            args += ["--chat-template-args", chatTemplateArgs]
        }

        if let temp = model.temp {
            args += ["--temp", String(temp)]
        }
        if let topP = model.topP {
            args += ["--top-p", String(topP)]
        }
        if let topK = model.topK {
            args += ["--top-k", String(topK)]
        }
        if let minP = model.minP {
            args += ["--min-p", String(minP)]
        }
        if let maxTokens = model.maxTokens {
            args += ["--max-tokens", String(maxTokens)]
        }

        return args
    }

    public static func healthCheckURL(for model: ModelConfig, useMLXProxy: Bool) -> String {
        // The proxy fronts either backend, and is not ready when the backend is.
        if useMLXProxy {
            return "http://localhost:\(mlxProxyPort)/health"
        }
        if model.isMLX {
            return "http://localhost:\(mlxBackendPort)/v1/models"
        }
        return "http://localhost:8080/health"
    }

    public static func buildMLXProxyEnvironment(
        for model: ModelConfig,
        toolMode: String = "slim",
        toolDescLimit: Int = 200,
        toolFullDescNames: String = "Agent",
        verbose: Bool = false
    ) -> [String: String] {
        var env = ProcessInfo.processInfo.environment

        env["PORT"] = String(mlxProxyPort)
        env["HOST"] = "127.0.0.1"
        env["MLX_SERVER_URL"] = "http://localhost:\(mlxBackendPort)/v1"
        env["TOOL_MODE"] = toolMode
        env["VERBOSE"] = verbose ? "true" : "false"
        env["RESPONSE_LANGUAGE"] = "ja"
        env["TOOL_DESC_LIMIT"] = String(toolDescLimit)
        env["TOOL_FULL_DESC_NAMES"] = toolFullDescNames

        if let modelPath = model.modelPath {
            env["MODEL_NAME"] = expandTilde(modelPath)
        }

        return env
    }

    public static func buildLlamaArguments(for model: ModelConfig) -> [String] {
        var args: [String] = []

        if let hfRepo = model.hfRepo {
            args += ["-hf", hfRepo]
        } else if let modelPath = model.modelPath {
            args += ["-m", expandTilde(modelPath)]
        }

        args += ["--port", String(mlxBackendPort)]

        if let chatTemplateFile = model.chatTemplateFile {
            args += ["--chat-template-file", expandTilde(chatTemplateFile)]
        } else {
            args.append("--jinja")
        }

        if let chatTemplateArgs = model.chatTemplateArgs {
            args += ["--chat-template-kwargs", chatTemplateArgs]
        }

        if let alias = model.alias {
            args += ["--alias", alias]
        }

        if model.flashAttn {
            args += ["--flash-attn", "on"]
        }

        args += ["-ngl", String(model.ngl)]

        if let batchSize = model.batchSize {
            args += ["-b", String(batchSize)]
            if let ubatchSize = model.ubatchSize {
                args += ["-ub", String(ubatchSize)]
            } else {
                args += ["-ub", String(batchSize)]
            }
        }

        args += ["-c", String(model.ctxSize)]

        if let numParallel = model.numParallel {
            args += ["-np", String(numParallel)]
        }

        // Prompt cache (checkpoint) RAM budget in MiB. llama-server defaults to
        // 8192; on long sessions the per-checkpoint state (300-575 MiB each)
        // overflows it, evicting restore points and forcing a full re-prefill of
        // the whole context (multi-minute TTFT spikes). Raise it when spare
        // unified memory is available so checkpoints survive and resume hits cache.
        if let cacheRam = model.cacheRam {
            args += ["--cache-ram", String(cacheRam)]
        }

        if model.slots == true {
            args.append("--slots")
        }

        if let ctxCheckpoints = model.ctxCheckpoints {
            args += ["-ctk", model.ctk ?? "q8_0"]
            args += ["-ctv", model.ctv ?? "q8_0"]
            args += ["--ctx-checkpoints", String(ctxCheckpoints)]
        }

        if model.contBatching == true {
            args.append("--cont-batching")
        }

        if let temp = model.temp {
            args += ["--temp", String(temp)]
        }
        if let topP = model.topP {
            args += ["--top-p", String(topP)]
        }
        if let topK = model.topK {
            args += ["--top-k", String(topK)]
        }
        if let minP = model.minP {
            args += ["--min-p", String(minP)]
        }
        if let presencePenalty = model.presencePenalty {
            args += ["--presence-penalty", String(presencePenalty)]
        }
        if let repeatPenalty = model.repeatPenalty {
            args += ["--repeat-penalty", String(repeatPenalty)]
        }

        if let biases = model.logitBias {
            for bias in biases {
                args += ["--logit-bias", bias]
            }
        }

        if let reasoning = model.reasoning {
            args += ["--reasoning", reasoning]
        }

        if let reasoningEffort = model.reasoningEffort {
            args += ["--reasoning-effort", reasoningEffort]
        }

        if model.noReasoningPreserve == true {
            args.append("--no-reasoning-preserve")
        }

        if model.noMmproj == true {
            args.append("--no-mmproj")
        }

        if model.specDefault == true {
            args.append("--spec-default")
        }

        if let modelDraft = model.modelDraft {
            args += ["--model-draft", expandTilde(modelDraft)]
        }

        if let specType = model.specType {
            args += ["--spec-type", specType]
            if let specDraftNMax = model.specDraftNMax {
                args += ["--spec-draft-n-max", String(specDraftNMax)]
            }
        } else if let specDraftNMax = model.specDraftNMax {
            args += ["--spec-type", "draft-mtp", "--spec-draft-n-max", String(specDraftNMax)]
        }

        if let specDraftPMin = model.specDraftPMin {
            args += ["--spec-draft-p-min", String(specDraftPMin)]
        }

        if let specDraftSampling = model.specDraftSampling {
            args += ["--spec-draft-sampling", specDraftSampling]
        }

        let hasNgramMod = model.specNgramModNMatch != nil
            || model.specNgramModNMin != nil
            || model.specNgramModNMax != nil
        if hasNgramMod {
            if model.specType == nil {
                args += ["--spec-type", "ngram-mod"]
            }
            if let v = model.specNgramModNMatch {
                args += ["--spec-ngram-mod-n-match", String(v)]
            }
            if let v = model.specNgramModNMin {
                args += ["--spec-ngram-mod-n-min", String(v)]
            }
            if let v = model.specNgramModNMax {
                args += ["--spec-ngram-mod-n-max", String(v)]
            }
        }

        return args
    }

    public static func buildCommand(for model: ModelConfig, sandboxEnabled: Bool, useMLXProxy: Bool = false) -> String {
        if model.isMLX {
            if useMLXProxy {
                let uvBinary = shellEscape(expandTilde(uvPath.path))
                let repoPath = shellEscape(expandTilde(mlxProxyRepoPath.path))
                let envVars = [
                    "PORT=\(mlxProxyPort)",
                    "MLX_SERVER_URL=http://localhost:\(mlxBackendPort)/v1"
                ]
                let envString = envVars.joined(separator: " \\\n  ")
                return "cd \(repoPath) && \\\n  \(envString) \\\n  \(uvBinary) run main.py"
            }

            let mlxBinary = expandTilde(mlxServerPath.path)
            let mlxArgs = buildMLXArguments(for: model)
            return ([mlxBinary] + mlxArgs).map(shellEscape).joined(separator: " ")
        }

        let binary = expandTilde(serverPath(for: model).path)
        let args = buildArguments(for: model)

        let allArgs: [String]
        if sandboxEnabled {
            allArgs = ["sandbox-exec", "-p", sandboxProfile, binary] + args
        } else {
            allArgs = [binary] + args
        }

        return allArgs.map(shellEscape).joined(separator: " ")
    }

    private static func shellEscape(_ argument: String) -> String {
        if argument.isEmpty { return "''" }
        if argument.range(of: "[^a-zA-Z0-9_./:=-]", options: .regularExpression) == nil {
            return argument
        }
        return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func expandTilde(_ path: String) -> String {
        NSString(string: path).expandingTildeInPath
    }
}
