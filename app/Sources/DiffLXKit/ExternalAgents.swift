import Foundation

/// A job another agent started through diffLX's MCP server, as the engine announces it (`/v1/activity`).
public struct ExternalJob: Decodable, Hashable, Sendable {
    public var job_id: String
    public var client: String
    public var operation: String
    public var prompt: String
    public var model: String
    public var size: String?
    public var seed: Int?
    public var inputs: [String]
    public var layout: [LayoutBox]?

    enum CodingKeys: String, CodingKey { case job_id, client, operation, prompt, model, size, seed, inputs, layout }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        job_id = try c.decode(String.self, forKey: .job_id)
        client = try c.decodeIfPresent(String.self, forKey: .client) ?? "Another app"
        operation = try c.decodeIfPresent(String.self, forKey: .operation) ?? "image.generate"
        prompt = try c.decodeIfPresent(String.self, forKey: .prompt) ?? ""
        model = try c.decodeIfPresent(String.self, forKey: .model) ?? ""
        size = try c.decodeIfPresent(String.self, forKey: .size)
        seed = try c.decodeIfPresent(Int.self, forKey: .seed)
        inputs = try c.decodeIfPresent([String].self, forKey: .inputs) ?? []
        // Boxes as the other agent wrote them; a malformed list only loses the overlay.
        layout = try? c.decodeIfPresent([LayoutBox].self, forKey: .layout)
    }

    public var task: GenTask { operation == "image.edit" ? .edit : .t2i }
}

/// What the diffLX window shows, for other agents' `get_selection`: the open creation, its images and the
/// version picked of each, what is attached in the message box, and the layout boxes drawn.
public struct WindowState: Encodable, Equatable, Sendable {
    public struct Image: Encodable, Equatable, Sendable {
        public var number: Int
        public var result_id: String?
        public var version: Int
        public var versions: Int
        public var prompt: String
        public var model: String
        public var status: String
        public var made_by: String?

        public init(number: Int, result_id: String?, version: Int, versions: Int, prompt: String, model: String,
                    status: String, made_by: String?) {
            self.number = number; self.result_id = result_id; self.version = version; self.versions = versions
            self.prompt = prompt; self.model = model; self.status = status; self.made_by = made_by
        }
    }

    public struct Attached: Encodable, Equatable, Sendable {
        public var result_id: String
        public var label: String
        public init(result_id: String, label: String) { self.result_id = result_id; self.label = label }
    }

    public struct Editor: Encodable, Equatable, Sendable {
        public var image: Int
        public var layout: [LayoutBox]?
        public init(image: Int, layout: [LayoutBox]?) { self.image = image; self.layout = layout }
    }

    public var creation: String?
    public var images: [Image]
    public var latest_image: Int?
    public var attachments: [Attached]
    public var layout: [LayoutBox]?
    public var editor: Editor?
    /// The model menu: "auto" or a model id for "image.generate" and "image.edit". The engine uses it for
    /// jobs that name no model.
    public var models: [String: String]

    public init(creation: String?, images: [Image], latest_image: Int?, attachments: [Attached], layout: [LayoutBox]?,
                editor: Editor?, models: [String: String]) {
        self.creation = creation; self.images = images; self.latest_image = latest_image
        self.attachments = attachments; self.layout = layout; self.editor = editor; self.models = models
    }
}

/// The agents diffLX can add itself to, and how: each has an `mcp add` command.
public enum ExternalAgentTool: String, CaseIterable, Identifiable, Sendable {
    case claudeCode, codex, antigravity

    public static let serverName = "difflx"

    public var id: String { rawValue }

    public var name: String {
        switch self {
        case .claudeCode: "Claude Code"
        case .codex: "Codex"
        case .antigravity: "Antigravity"
        }
    }

    public var executable: String {
        switch self {
        case .claudeCode: "claude"
        case .codex: "codex"
        case .antigravity: "agy"
        }
    }

    /// The command that adds diffLX for every project ("user" scope where the tool has scopes).
    public func addCommand(server: [String]) -> [String] {
        switch self {
        case .claudeCode: ["claude", "mcp", "add", "--scope", "user", Self.serverName, "--"] + server
        case .codex: ["codex", "mcp", "add", Self.serverName, "--"] + server
        case .antigravity: ["agy", "mcp", "add", Self.serverName] + server
        }
    }

    /// Run before adding, so adding again replaces an older entry. Antigravity's add already replaces.
    public var removeCommand: [String]? {
        switch self {
        case .claudeCode: ["claude", "mcp", "remove", "--scope", "user", Self.serverName]
        case .codex: ["codex", "mcp", "remove", Self.serverName]
        case .antigravity: nil
        }
    }

    /// A command as one line for a terminal, quoted where needed.
    public static func shellLine(_ words: [String]) -> String {
        words.map { word in
            word.allSatisfy({ $0.isLetter || $0.isNumber || "-_./=:@".contains($0) })
                ? word : "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }.joined(separator: " ")
    }
}

/// The command other agents run to start diffLX's MCP server.
public enum MCPLauncher {
    /// The installed app's launcher script (Contents/Resources/difflx-mcp), or, when running from the repo,
    /// the engine through uv. Nil when neither exists.
    public static func command(resources: URL?, engineDir: String?, fileManager: FileManager = .default) -> [String]? {
        if let script = resources?.appendingPathComponent("difflx-mcp"), fileManager.isExecutableFile(atPath: script.path) {
            return [script.path]
        }
        if let engineDir, fileManager.fileExists(atPath: engineDir + "/pyproject.toml") {
            let uv = ["/opt/homebrew/bin/uv", "/usr/local/bin/uv", NSHomeDirectory() + "/.local/bin/uv"]
                .first { fileManager.isExecutableFile(atPath: $0) } ?? "uv"
            return [uv, "run", "--project", engineDir, "difflx", "mcp"]
        }
        return nil
    }
}
