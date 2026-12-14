import XCTest
@testable import DiffLXKit

final class ExternalAgentsTests: XCTestCase {
    func testAddCommands() {
        let server = ["/Applications/diffLX.app/Contents/Resources/difflx-mcp"]
        XCTAssertEqual(ExternalAgentTool.claudeCode.addCommand(server: server),
                       ["claude", "mcp", "add", "--scope", "user", "difflx", "--"] + server)
        XCTAssertEqual(ExternalAgentTool.codex.addCommand(server: server), ["codex", "mcp", "add", "difflx", "--"] + server)
        XCTAssertEqual(ExternalAgentTool.antigravity.addCommand(server: server), ["agy", "mcp", "add", "difflx"] + server)
        XCTAssertNil(ExternalAgentTool.antigravity.removeCommand, "agy mcp add already replaces")
    }

    func testShellLineQuotesOnlyWhatNeedsIt() {
        XCTAssertEqual(ExternalAgentTool.shellLine(["claude", "mcp", "add", "--scope", "user", "difflx"]),
                       "claude mcp add --scope user difflx")
        XCTAssertEqual(ExternalAgentTool.shellLine(["/Users/a b/difflx-mcp", "it's"]), "'/Users/a b/difflx-mcp' 'it'\\''s'")
    }

    func testLauncherPrefersTheInstalledScript() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let resources = root.appendingPathComponent("Resources"), engine = root.appendingPathComponent("engine")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: engine, withIntermediateDirectories: true)
        try Data().write(to: engine.appendingPathComponent("pyproject.toml"))

        let dev = try XCTUnwrap(MCPLauncher.command(resources: resources, engineDir: engine.path))
        XCTAssertEqual(Array(dev.suffix(5)), ["run", "--project", engine.path, "difflx", "mcp"])

        let script = resources.appendingPathComponent("difflx-mcp")
        try Data("#!/bin/sh\n".utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        XCTAssertEqual(MCPLauncher.command(resources: resources, engineDir: engine.path), [script.path])
        XCTAssertNil(MCPLauncher.command(resources: nil, engineDir: nil))
    }

    func testExternalJobDecodesTheEnginesAnnouncement() throws {
        let json = """
            {"job_id": "job_1", "client": "Claude Code", "operation": "image.edit", "prompt": "warmer",
             "model": "z-image", "size": "1024x1024", "seed": 7, "inputs": ["img_a", "img_b"], "layout": null, "created": 1.0}
            """
        let job = try JSONDecoder().decode(ExternalJob.self, from: Data(json.utf8))
        XCTAssertEqual(job.task, .edit)
        XCTAssertEqual(job.inputs, ["img_a", "img_b"])
        XCTAssertNil(job.layout)
        let bad = try JSONDecoder().decode(ExternalJob.self, from: Data(#"{"job_id": "j", "layout": [{"oops": 1}]}"#.utf8))
        XCTAssertNil(bad.layout, "a malformed layout only loses the overlay")
        XCTAssertEqual(bad.task, .t2i)
    }

    func testWindowStateEncodesForTheEngine() throws {
        let state = WindowState(
            creation: "Poster", images: [.init(number: 1, result_id: "img_a", version: 2, versions: 2, prompt: "p",
                                                model: "m", status: "done", made_by: "Codex")],
            latest_image: 1, attachments: [.init(result_id: "img_b", label: "Crop / Draw")], layout: nil, editor: nil,
            models: ["image.generate": "auto"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(state)) as? [String: Any])
        XCTAssertEqual(object["creation"] as? String, "Poster")
        XCTAssertEqual((object["images"] as? [[String: Any]])?.first?["made_by"] as? String, "Codex")
        XCTAssertEqual((object["models"] as? [String: String])?["image.generate"], "auto")
    }

    func testTurnsWithoutViaStillDecode() throws {
        let turn = Turn(sessionId: "s", index: 0, kind: .user, text: "hi")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(turn)) as? [String: Any])
        object.removeValue(forKey: "via")
        let decoded = try JSONDecoder().decode(Turn.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertNil(decoded.via)
    }
}
