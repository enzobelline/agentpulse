import Foundation
import Observation
import AgentPulseLib

/// Asks T3 for its threads with `t3 thread list --json`. Each call takes about
/// half a second of processor time, so it runs only when something may have
/// changed, and every 30 seconds otherwise.
@MainActor
@Observable
final class T3ThreadStore {
    private(set) var list = T3ThreadList()
    /// Why some rows may be out of date, by project.
    private(set) var problems: [String: String] = [:]

    @ObservationIgnored private var nextCheck = Date.distantPast
    @ObservationIgnored private var isChecking = false
    @ObservationIgnored private var lastSeen: [String: String] = [:]
    /// Folders T3 had no answer for, and when to ask again.
    @ObservationIgnored private var retryFolder: [String: Date] = [:]
    @ObservationIgnored private var repositories: [String: String] = [:]

    private static let interval: TimeInterval = 30
    private static let file = "\(Constants.claudeDir)/agentpulse-t3-threads.json"
    private static let t3Paths: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.t3/bin/t3", "\(home)/.local/bin/t3"]
    }()

    init() {
        if let data = FileManager.default.contents(atPath: Self.file),
           let saved = try? JSONDecoder().decode(T3ThreadList.self, from: data) {
            list = saved
        }
    }

    func rows(with sessions: [String: Session]) -> [String: Session] {
        rowsWithT3Threads(sessions: sessions, list: list, outOfDate: Set(problems.keys))
    }

    /// Shown on a kept row that may be out of date.
    func problem(forThread id: String) -> String? {
        list.threads.first { $0.threadId == id }.flatMap { problems[$0.projectId] }
    }

    /// `mainRepository`, remembered because the list redraws every second.
    func repository(of folder: String) -> String {
        if let known = repositories[folder] { return known }
        let repository = mainRepository(of: folder)
        repositories[folder] = repository
        return repository
    }

    /// Called every second.
    func tick(sessions: [String: Session]) {
        let seen = sessions.filter { $0.value.t3Thread != nil }.mapValues(\.status)
        if seen != lastSeen {
            lastSeen = seen
            // T3 updates its own list a moment after Claude's hook runs.
            nextCheck = min(nextCheck, Date().addingTimeInterval(2))
        }
        if Date() >= nextCheck { check(sessions: sessions) }
    }

    /// Asks T3 now, unless it is already being asked.
    func check(sessions: [String: Session]) {
        let hasThreads = sessions.values.contains { $0.t3Thread != nil }
        guard !isChecking, hasThreads || !list.projects.isEmpty else { return }
        isChecking = true
        nextCheck = Date().addingTimeInterval(Self.interval)
        let t3 = Self.t3Paths.first { FileManager.default.isExecutableFile(atPath: $0) }
        Task {
            var new = list
            var problems: [String: String] = [:]
            for id in new.projects.keys {
                let answer = await Self.ask(t3, project: id)
                if !new.update(project: id, with: answer) {
                    problems[id] = answer == .notRunning ? "T3 not running" : "T3 not answering"
                }
            }
            for folder in new.unknownFolders(in: sessions) where Date() >= retryFolder[folder] ?? .distantPast {
                if case .threads(let threads) = await Self.ask(t3, project: folder) {
                    new.addProject(folder: repository(of: folder), threads: threads)
                }
                // Also after success: the thread itself may be missing.
                retryFolder[folder] = Date().addingTimeInterval(Self.interval)
            }
            if self.problems != problems { self.problems = problems }
            if new != list {
                list = new
                save()
            }
            isChecking = false
        }
    }

    private static func ask(_ t3: String?, project: String) async -> T3Answer {
        guard let t3 else { return .failed }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let result = CommandRunner.run(t3, ["thread", "list", "--project", project, "--json"], timeout: 10)
                continuation.resume(returning: result.map {
                    parseT3Answer(exitStatus: $0.status, output: $0.output, errors: $0.errors)
                } ?? .failed)
            }
        }
    }

    /// Only the user may read it: thread titles can be private.
    private func save() {
        guard let data = try? JSONEncoder().encode(list),
              (try? data.write(to: URL(fileURLWithPath: Self.file), options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file)
    }
}
