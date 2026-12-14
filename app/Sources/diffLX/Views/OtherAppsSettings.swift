import AppKit
import DiffLXKit
import SwiftUI

/// Settings → Other Apps: lets Claude Code, Codex and Antigravity use diffLX as a tool (MCP), with their own
/// sign-in and model, so no API key is needed. Their images also appear in this window as they render.
struct OtherAppsSettings: View {
    @State private var found: [ExternalAgentTool: Bool] = [:]
    @State private var busy: ExternalAgentTool?
    @State private var results: [ExternalAgentTool: String] = [:]

    private var server: [String]? {
        MCPLauncher.command(
            resources: Bundle.main.resourceURL,
            engineDir: URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("../../../../engine").standardized.path)
    }

    var body: some View {
        Form {
            Section {
                Text("""
                    Claude Code, Codex and Antigravity can make and edit images with diffLX, using their own \
                    sign-in and model: no API key. Ask them in your own words, for example "make a poster for \
                    Saturday's market with diffLX", or "redraw the image I marked in diffLX". Their images also \
                    appear here as they render, so you can compare, mark changes and save. diffLX opens itself when \
                    they need it.
                    """)
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Section("Add diffLX to") {
                ForEach(ExternalAgentTool.allCases) { tool in
                    row(tool)
                }
            }
            if let server {
                Section("Or add it yourself") {
                    Text("Any app that supports MCP servers can run this command (stdio):")
                        .font(.callout).foregroundStyle(.secondary)
                    HStack(alignment: .top) {
                        Text(ExternalAgentTool.shellLine(server))
                            .font(.system(.callout, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Copy") { copy(ExternalAgentTool.shellLine(server)) }
                    }
                }
            }
        }
        .formStyle(.grouped)
        .task { await findTools() }
    }

    @ViewBuilder
    private func row(_ tool: ExternalAgentTool) -> some View {
        LabeledContent {
            HStack(spacing: 8) {
                if busy == tool {
                    ProgressView().controlSize(.small)
                }
                if let server {
                    Button("Copy Command") { copy(ExternalAgentTool.shellLine(tool.addCommand(server: server))) }
                        .help(ExternalAgentTool.shellLine(tool.addCommand(server: server)))
                    Button(found[tool] == true ? "Add" : "Not Found") { _Concurrency.Task { await add(tool, server: server) } }
                        .disabled(found[tool] != true || busy != nil)
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Text(tool.name)
                Text(results[tool] ?? detail(tool))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func detail(_ tool: ExternalAgentTool) -> String {
        if found[tool] == false { return "The \(tool.executable) command isn't installed. Copy the command once it is." }
        switch tool {
        case .claudeCode: return "For every project. Restart Claude Code afterwards."
        case .codex: return "The Codex CLI, IDE extension and desktop app share this setting."
        case .antigravity: return "The Antigravity CLI and IDE share this setting."
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func findTools() async {
        for tool in ExternalAgentTool.allCases {
            let (status, _) = await Shell.run(["command", "-v", tool.executable])
            found[tool] = status == 0
        }
    }

    private func add(_ tool: ExternalAgentTool, server: [String]) async {
        busy = tool
        defer { busy = nil }
        if let remove = tool.removeCommand { _ = await Shell.run(remove) }
        let (status, output) = await Shell.run(tool.addCommand(server: server))
        results[tool] = status == 0
            ? "Added. \(detail(tool))"
            : "Couldn't add it: \(output.split(separator: "\n").last.map(String.init) ?? "exit \(status)")"
    }
}

/// Runs a command in the user's login shell, where `claude`, `codex` and `agy` are on the PATH (an app started
/// from the Dock gets a much shorter PATH).
enum Shell {
    static func run(_ words: [String], timeout: TimeInterval = 60) async -> (Int32, String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHELL"] ?? "/bin/zsh")
                process.arguments = ["-lc", ExternalAgentTool.shellLine(words)]
                let pipe = Pipe()
                process.standardOutput = pipe
                process.standardError = pipe
                process.standardInput = FileHandle.nullDevice
                do { try process.run() } catch {
                    continuation.resume(returning: (-1, error.localizedDescription))
                    return
                }
                let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                timer.cancel()
                continuation.resume(returning: (process.terminationStatus, String(decoding: data, as: UTF8.self)))
            }
        }
    }
}
