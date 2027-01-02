import Foundation
import Observation
import AgentPulseLib

/// Asks T3 for its threads with `t3 thread list --json`. Each call takes about
/// half a second of processor time, so it asks only about projects that may have
/// changed, and every 30 seconds about those in the list.
@MainActor
@Observable
final class T3ThreadStore {
    private(set) var list = T3ThreadList()
    /// Why some rows may be out of date, by project.
    private(set) var problems: [String: String] = [:]

    /// When T3 was asked for the threads in `list`, by project. Not saved: after
    /// a restart, live rows go by the hook until T3 has answered.
    private var askedAt: [String: TimeInterval] = [:]

    @ObservationIgnored private var isChecking = false
    @ObservationIgnored private var lastSeen: [String: String] = [:]
    /// When to ask about each project next.
    @ObservationIgnored private var nextCheck: [String: Date] = [:]
    /// When T3's list has caught up with each project's last session change.
    @ObservationIgnored private var caughtUpAt: [String: Date] = [:]
    /// When to ask again about a folder that was looked up.
    @ObservationIgnored private var nextLookup: [String: Date] = [:]
    @ObservationIgnored private var mainFolders: [String: String] = [:]

    private static let interval: TimeInterval = 30
    /// For projects with nothing in the list, and folders T3 couldn't place.
    private static let slowInterval: TimeInterval = 300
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
        rowsWithT3Threads(sessions: sessions, list: list, outOfDate: Set(problems.keys), askedAt: askedAt)
    }

    /// Shown on a kept row that may be out of date.
    func problem(forThread id: String) -> String? {
        list.threads.first { $0.threadId == id }.flatMap { problems[$0.projectId] }
    }

    /// `mainCheckout`, remembered because the list redraws every second.
    func mainFolder(of folder: String) -> String {
        if let known = mainFolders[folder] { return known }
        let main = mainCheckout(of: folder)
        mainFolders[folder] = main
        return main
    }

    /// Called every second.
    func tick(sessions: [String: Session]) {
        let seen = Dictionary(sessions.values.compactMap { session in
            session.t3Thread.map { ($0, session.status) }
        }, uniquingKeysWith: { first, _ in first })
        if seen != lastSeen {
            let soon = Date().addingTimeInterval(t3ListDelay)
            for thread in list.threads where seen[thread.threadId] != lastSeen[thread.threadId] {
                caughtUpAt[thread.projectId] = soon
                nextCheck[thread.projectId] = min(nextCheck[thread.projectId] ?? soon, soon)
            }
            lastSeen = seen
        }
        check(sessions: sessions)
    }

    /// Asks T3 now about every project in the list.
    func checkNow(sessions: [String: Session]) {
        for id in list.activeProjects(in: sessions) { nextCheck[id] = nil }
        check(sessions: sessions)
    }

    private func check(sessions: [String: Session]) {
        guard !isChecking else { return }
        let now = Date()
        let projects = list.projects.keys.filter { now >= nextCheck[$0] ?? .distantPast }
        let folders = list.unknownFolders(in: sessions).filter { now >= nextLookup[$0] ?? .distantPast }
        guard !projects.isEmpty || !folders.isEmpty else { return }
        isChecking = true
        // Set before asking, so a change during the wait can bring them forward
        let active = list.activeProjects(in: sessions)
        for id in projects {
            nextCheck[id] = nextT3Check(after: now, caughtUpAt: caughtUpAt[id],
                                        interval: active.contains(id) ? Self.interval : Self.slowInterval)
        }
        for folder in folders { nextLookup[folder] = now.addingTimeInterval(Self.slowInterval) }
        let t3 = Self.t3Paths.first { FileManager.default.isExecutableFile(atPath: $0) }
        Task {
            var new = list
            var problems = self.problems
            var askedAt = self.askedAt
            var isRunning = true
            for id in projects where isRunning {
                let asked = Date().timeIntervalSince1970
                let answer = await Self.ask(t3, project: id)
                if new.update(project: id, with: answer) {
                    problems[id] = nil
                    askedAt[id] = asked
                } else if answer == .notRunning {
                    isRunning = false
                    for id in new.projects.keys { problems[id] = "T3 not running" }
                } else {
                    problems[id] = "T3 not answering"
                }
            }
            for folder in folders where isRunning {
                let asked = Date().timeIntervalSince1970
                switch await Self.ask(t3, project: folder) {
                case .threads(let threads):
                    new.addProject(folder: mainFolder(of: folder), threads: threads)
                    for id in Set(threads.map(\.projectId)) {
                        problems[id] = nil
                        askedAt[id] = asked
                    }
                case .notRunning:
                    isRunning = false
                    nextLookup[folder] = nil
                case .failed: nextLookup[folder] = now.addingTimeInterval(Self.interval)
                case .noSuchProject: break
                }
            }
            if !isRunning {
                // One question is enough to notice T3 is back
                let later = now.addingTimeInterval(Self.interval)
                for id in new.projects.keys { nextCheck[id] = later }
                for folder in folders { nextLookup[folder] = later }
            }
            if self.problems != problems { self.problems = problems }
            if new != list {
                list = new
                save()
            }
            self.askedAt = askedAt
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
