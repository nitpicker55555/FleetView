import FleetViewFiles
import Foundation

final class CodexRolloutTests: FileTestCase {
    func testSources() {
        XCTAssertTrue(CodexRollout.isTUI([:]))
        XCTAssertTrue(CodexRollout.isTUI(["source": "cli"]))
        XCTAssertTrue(CodexRollout.isTUI(["source": "vscode", "originator": "codex-tui"]))
        XCTAssertFalse(CodexRollout.isTUI(["source": "vscode", "originator": "editor"]))
        XCTAssertFalse(CodexRollout.isTUI(["source": "exec", "originator": "codex-tui"]))
        XCTAssertFalse(CodexRollout.isTUI(["source": "cli", "thread_source": "subagent"]))
        XCTAssertFalse(CodexRollout.isTUI(["source": ["subagent": "other"]]))
        let side = ["source": "cli", "thread_source": "tui_side_chat", "forked_from_id": "main"]
        XCTAssertTrue(CodexRollout.isSideChat(side))
        XCTAssertFalse(CodexRollout.isTUI(side))
        XCTAssertFalse(CodexRollout.isSideChat(["source": "cli", "forked_from_id": "main"]))
        XCTAssertFalse(CodexRollout.isSideChat(["thread_source": "subagent", "forked_from_id": "main"]))
        XCTAssertTrue(CodexRollout.isSideBoundary("Side conversation boundary.\n\nEverything before this boundary is inherited history from the parent thread."))
        XCTAssertFalse(CodexRollout.isSideBoundary("Side conversation boundary. What does that mean?"))
    }

    private func append(_ data: Data, to path: String) throws {
        let handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    func testLivePrompt() throws {
        let path = write("rollout.jsonl", """
        {"type":"event_msg","payload":{"type":"task_started"}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"第一个问题"}]}}
        {"type":"response_item","payload":{"type":"message","role":"assistant","content":[{"text":"task_complete"}]}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"<environment_context>test"}]}}
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"<turn_aborted>"}]}}
        {"type":"response_item","payload":{"type":"custom_tool_call_output","output":"\(String(repeating: "长", count: 250_000))"}}

        """)
        var state = CodexRollout.Snapshot()
        try state.update(path: path)
        XCTAssertEqual(state.working, true)
        XCTAssertEqual(state.prompt, "第一个问题")
        let row = Data("""
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"text":"新的"},{"text":"提问"}]}}

        """.utf8)
        let split = try XCTUnwrap(row.firstIndex(of: 0xe6)) + 1
        try append(row.prefix(split), to: path)
        try state.update(path: path)
        XCTAssertEqual(state.prompt, "第一个问题")
        try append(row.suffix(from: split), to: path)
        try state.update(path: path)
        XCTAssertEqual(state.prompt, "新的 提问")
        try append(Data(#"{"type":"event_msg","payload":{"type":"task_complete"}}"#.utf8), to: path)
        try state.update(path: path)
        XCTAssertEqual(state.working, false)
        XCTAssertEqual(state.prompt, "新的 提问")
        try state.update(path: path)
        XCTAssertEqual(state.working, false)
    }

    func testLegacyAndReplacement() throws {
        let path = write("rollout.jsonl", """
        {"type":"event_msg","payload":{"type":"user_message","message":"earlier"}}
        {"type":"event_msg","payload":{"type":"user_message","message":"injected"}}
        {"type":"event_msg","payload":{"type":"turn_aborted"}}

        """)
        var state = CodexRollout.Snapshot()
        try state.update(path: path) { $0 == "injected" ? nil : $0 }
        XCTAssertEqual(state.working, false)
        XCTAssertEqual(state.prompt, "earlier")
        try Data(#"{"type":"event_msg","payload":{"type":"task_started"}}"#.utf8)
            .write(to: URL(fileURLWithPath: path), options: .atomic)
        try state.update(path: path)
        XCTAssertNil(state.prompt)
        XCTAssertEqual(state.working, true)
    }

    func testScreenshotPrompt() throws {
        let path = write("image.jsonl", """
        {"type":"response_item","payload":{"type":"message","role":"user","content":[{"type":"input_text","text":"<image name=[Image #1] path=/tmp/image.png>"},{"type":"input_image"},{"type":"input_text","text":"</image>"},{"type":"input_text","text":"[Image #1] 调整窗口"}]}}

        """)
        var state = CodexRollout.Snapshot()
        try state.update(path: path)
        XCTAssertEqual(state.prompt, "调整窗口")
    }

    func testIdentity() {
        let id = UUID().uuidString.lowercased()
        XCTAssertEqual(CodexRollout.resumedID("cd 'my folder' && sp-codex resume \(id)"), id)
        XCTAssertEqual(CodexRollout.resumedID("/usr/local/bin/codex resume '\(id)'"), id)
        XCTAssertNil(CodexRollout.resumedID("codex fork \(id)"))
        XCTAssertNil(CodexRollout.resumedID("codex resume --last"))
        XCTAssertEqual(CodexRollout.threadName("⠦ 排查问题 | repo"), "排查问题")
        XCTAssertEqual(CodexRollout.threadName("name | detail | repo"), "name | detail")
        XCTAssertNil(CodexRollout.threadName("repo"))
    }

    func testRecovery() {
        let now = Date()
        let starts = ["a": now, "b": now.addingTimeInterval(22)]
        XCTAssertEqual(CodexRollout.unambiguousMatches(launches: ["1": now, "2": now.addingTimeInterval(20)], starts: starts),
                       ["1": "a", "2": "b"])
        XCTAssertTrue(CodexRollout.unambiguousMatches(launches: ["1": now, "2": now], starts: starts).isEmpty)
        XCTAssertTrue(CodexRollout.unambiguousMatches(launches: ["1": now], starts: ["a": now, "b": now]).isEmpty)
        XCTAssertTrue(CodexRollout.unambiguousMatches(launches: ["1": now], starts: ["a": now.addingTimeInterval(-100)]).isEmpty)
    }

    func testApproval() {
        XCTAssertTrue(CodexRollout.approvalVisible("1. Yes, proceed (y)\n2. No, and tell Codex what to do differently\nPress enter to confirm"))
        XCTAssertFalse(CodexRollout.approvalVisible("Yes, proceed"))
    }
}
