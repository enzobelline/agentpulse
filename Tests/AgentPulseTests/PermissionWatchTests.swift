/// Tests for turning `claude agents --json` reports into status changes.

import Foundation
import Testing
@testable import AgentPulseLib

struct PermissionWatchTests {

    private func session(_ status: String, at updatedAt: TimeInterval = 100, pending: Bool = true) -> Session {
        var s = Session(name: "p", status: status, updatedAt: updatedAt)
        if pending { s.pendingPermissions = [ToolCall(id: "t1", tool: "Bash", at: 100)] }
        return s
    }

    private func check(_ watch: inout PermissionWatch, _ s: Session, _ state: String?) -> String? {
        let sessions = ["a": s]
        let checked = watch.sessionsToCheck(sessions)
        return watch.changes(sessions: sessions, checked: checked, states: state.map { ["a": $0] } ?? [:])["a"]
    }

    @Test("Approval: waiting, then busy → running")
    func approved() {
        var watch = PermissionWatch()
        #expect(check(&watch, session("waiting"), "waiting") == nil)
        #expect(check(&watch, session("waiting"), "busy") == "running")
    }

    @Test("Esc at the prompt: waiting, then idle → done")
    func dismissed() {
        var watch = PermissionWatch()
        #expect(check(&watch, session("waiting"), "waiting") == nil)
        #expect(check(&watch, session("waiting"), "idle") == "done")
    }

    @Test("After a failed turn, idle → failed")
    func idleAfterFailure() {
        var watch = PermissionWatch()
        var failed = session("waiting")
        failed.turnFailed = true
        _ = check(&watch, failed, "waiting")
        #expect(check(&watch, failed, "idle") == "failed")
    }

    @Test("Busy or idle proves nothing until Claude has reported the prompt")
    func unconfirmed() {
        var watch = PermissionWatch()
        #expect(check(&watch, session("waiting"), "busy") == nil)
        #expect(check(&watch, session("waiting"), "idle") == nil)
        #expect(check(&watch, session("waiting"), nil) == nil)
    }

    @Test("A second queued prompt brings waiting back")
    func queuedPrompt() {
        var watch = PermissionWatch()
        #expect(check(&watch, session("running"), "waiting") == "waiting")
    }

    @Test("Confirmation from one prompt doesn't carry over to a later one")
    func confirmationExpires() {
        var watch = PermissionWatch()
        _ = check(&watch, session("waiting"), "waiting")
        _ = watch.changes(sessions: ["a": session("running", pending: false)], checked: [:], states: [:])
        #expect(check(&watch, session("waiting", at: 200), "busy") == nil)
    }

    @Test("An answer that predates a newer hook event is ignored")
    func staleAnswer() {
        var watch = PermissionWatch()
        _ = check(&watch, session("waiting"), "waiting")
        let checked = watch.sessionsToCheck(["a": session("waiting")])
        let changes = watch.changes(sessions: ["a": session("waiting", at: 101)], checked: checked, states: ["a": "busy"])
        #expect(changes.isEmpty)
    }

    @Test("Claude is only asked about sessions with a prompt outstanding")
    func onlyRelevantSessions() {
        let sessions = [
            "waiting": session("waiting", pending: false), "approved": session("running"),
            "running": session("running", pending: false), "done": session("done", pending: false),
        ]
        #expect(Set(PermissionWatch().sessionsToCheck(sessions).keys) == ["waiting", "approved"])
    }

    @Test("Parses the command's output, skipping entries without a status")
    func parse() {
        let json = """
        [{"pid":1,"cwd":"/p","kind":"interactive","startedAt":1,"sessionId":"a","name":"x","status":"waiting","waitingFor":"permission prompt"},
         {"sessionId":"b","kind":"background","state":"done"}]
        """
        #expect(parseClaudeAgents(Data(json.utf8)) == ["a": "waiting"])
        #expect(parseClaudeAgents(Data("[]".utf8)) == [:])
        #expect(parseClaudeAgents(Data("error: unknown option".utf8)) == nil)
    }

    @Test("Swift keeps the hook's tracking fields when it rewrites the file")
    func roundTrip() throws {
        let json = """
        {"name":"p","status":"waiting","updated_at":1,
         "open_tools":[{"id":"t1","agent":"","tool":"Bash","input":"abc","at":1.5}],
         "pending_permissions":[{"id":"t1","agent":"","tool":"Bash","input":"abc","at":1.5}]}
        """
        let decoded = try JSONDecoder().decode(Session.self, from: Data(json.utf8))
        let again = try JSONDecoder().decode(Session.self, from: JSONEncoder().encode(decoded))
        #expect(again.pendingPermissions == [ToolCall(id: "t1", tool: "Bash", input: "abc", at: 1.5)])
        #expect(again.openTools == decoded.openTools)
    }
}
