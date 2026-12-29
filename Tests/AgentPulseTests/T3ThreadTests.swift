/// Tests for T3 threads: they open in T3 and are never resumed in Terminal.

import Foundation
import Testing
@testable import AgentPulseLib

struct T3ThreadTests {
    private func session(thread: String?, tty: String? = nil) -> Session {
        var session = Session(directory: "/p", name: "p", status: "done", updatedAt: 1000, pid: 999_999, tty: tty)
        session.t3Thread = thread
        return session
    }

    @Test("Link is encoded the way T3 writes its own")
    func link() {
        #expect(t3ThreadLink(environment: "env-1\n", thread: "mcp:launch:b9")?.absoluteString
            == "t3code://threads/env-1/mcp%3Alaunch%3Ab9")
        #expect(t3ThreadLink(environment: "env-1", thread: "a/../b?c#d")?.absoluteString
            == "t3code://threads/env-1/a%2F%2E%2E%2Fb%3Fc%23d")
    }

    @Test("No link without both IDs", arguments: [("", "t"), ("\n", "t"), ("a/b", "t"), ("env", "")])
    func noLink(environment: String, thread: String) {
        #expect(t3ThreadLink(environment: environment, thread: thread) == nil)
    }

    @Test("Clicking opens the thread; other sessions are unchanged")
    func click() {
        #expect(resolveAttachAction(session: session(thread: "t"), sessionKey: "s") == .openT3Thread(id: "t"))
        #expect(resolveAttachAction(session: session(thread: nil), sessionKey: "s") == .openTerminal(directory: "/p"))
    }

    @Test("An ended thread gets no resume command")
    func neverResumed() {
        #expect(reopenCommand(session: session(thread: nil), sessionKey: "s").contains("--resume"))
        #expect(!reopenCommand(session: session(thread: "t"), sessionKey: "s").contains("--resume"))
    }

    @Test("The hook's mark survives the app rewriting the status file")
    func statusFile() throws {
        let json = #"{"sessions":{"s":{"name":"p","status":"done","updated_at":1,"t3_thread":"t"}}}"#
        let file = try JSONDecoder().decode(StatusFile.self, from: Data(json.utf8))
        let again = try JSONDecoder().decode(StatusFile.self, from: JSONEncoder().encode(file))
        #expect(again.sessions["s"]?.t3Thread == "t")
    }

    @Test("History keeps the mark when a later entry lacks it")
    func history() {
        func entry(_ thread: String?) -> HistoryEntry {
            HistoryEntry(symbol: "◆", directory: "/p", summary: "Work", sessionId: "s",
                         startedAt: 1, endedAt: 2, t3Thread: thread)
        }
        #expect(applyHistoryEntry(entry(nil), to: [entry("t")]).map(\.t3Thread) == ["t"])
    }
}
