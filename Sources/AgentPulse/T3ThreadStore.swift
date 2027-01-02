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

    /// Which threads are new to the user.
    private var labels = ThreadLabels(since: Date().timeIntervalSince1970)

    /// What the user chose for each thread. Nil until the file could be read.
    private(set) var choices: ThreadChoices?

    @ObservationIgnored private var isReadingActivity = false
    @ObservationIgnored private var nextActivityRead = Date.distantPast
    /// When T3's database could last be read.
    @ObservationIgnored private(set) var databaseReadAt: TimeInterval = 0
    @ObservationIgnored private var lastActivity: [String: T3Activity] = [:]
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
    private static let labelsFile = "\(Constants.claudeDir)/agentpulse-t3-labels.json"
    private static let choicesFile = ThreadChoicesFile(path: "\(Constants.claudeDir)/agentpulse-t3-choices.json")
    private static let t3Paths: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.t3/bin/t3", "\(home)/.local/bin/t3"]
    }()

    init() {
        if let data = FileManager.default.contents(atPath: Self.file),
           let saved = try? JSONDecoder().decode(T3ThreadList.self, from: data) {
            list = saved
        }
        if let data = FileManager.default.contents(atPath: Self.labelsFile),
           let saved = try? JSONDecoder().decode(ThreadLabels.self, from: data) {
            labels = saved
        } else {
            save(labels, to: Self.labelsFile)  // so `since` is kept
        }
        choices = Self.choicesFile.load()
    }

    func rows(with sessions: [String: Session]) -> [String: Session] {
        rowsAsChosen(
            rowsWithT3Threads(sessions: sessions, list: list, outOfDate: Set(problems.keys), askedAt: askedAt),
            list: list, choices: choices ?? ThreadChoices(), now: Date().timeIntervalSince1970)
    }

    // MARK: - Choices

    /// Changes and saves the user's choices. False if that failed: then
    /// nothing changes.
    @discardableResult
    func changeChoices(_ change: (inout ThreadChoices) -> Void) -> Bool {
        guard var new = choices else { return false }
        change(&new)
        guard new != choices else { return true }
        guard Self.choicesFile.save(new) else { return false }
        choices = new
        return true
    }

    /// A thread as T3 last described it, if its list has it.
    func listed(_ thread: String) -> T3Thread? { list.threads.first { $0.threadId == thread } }

    func isHidden(_ thread: String, status: String) -> Bool {
        AgentPulseLib.isHidden(thread, status: status, list: list, choices: choices ?? ThreadChoices(),
                               now: Date().timeIntervalSince1970)
    }

    // MARK: - Labels

    /// The label of each row that has one, by row key.
    func labels(of rows: [String: Session]) -> [String: ThreadLabel] {
        rowLabels(rows, labels: labels, now: Date().timeIntervalSince1970)
    }

    /// Threads that finished since the user last looked at the list.
    func justFinished(in rows: [String: Session]) -> Set<String> {
        justFinishedThreads(rows, labels: labels, now: Date().timeIntervalSince1970)
    }

    /// Call when the user has looked at the list.
    func markSeen(_ rows: [String: Session]) {
        changeLabels { $0.see(justFinishedThreads(rows, labels: $0, now: $1), now: $1) }
    }

    func rowsAwaitingLabel(_ rows: [String: Session]) -> Set<String> {
        AgentPulseLib.rowsAwaitingLabel(rows, labels: labels, now: Date().timeIntervalSince1970)
    }

    func canMark(_ thread: String) -> Bool { labels.canMark(thread) }

    func markAsNew(_ thread: String, failed: Bool) {
        changeLabels { $0.mark(thread, as: failed ? .failed : .new, now: $1) }
    }

    /// Call when the user opens a thread from AgentPulse, or clears its label.
    func markOpened(_ thread: String) {
        changeLabels { $0.open(thread, now: $1) }
    }

    private func changeLabels(_ change: (inout ThreadLabels, TimeInterval) -> Void) {
        var new = labels
        change(&new, Date().timeIntervalSince1970)
        guard new != labels else { return }
        labels = new
        save(new, to: Self.labelsFile)
    }

    /// Every 3 seconds, sees what has finished and what the user has opened.
    private func readActivity() {
        guard !isReadingActivity, Date() >= nextActivityRead, !list.threads.isEmpty else { return }
        isReadingActivity = true
        let threads = list.threads.filter { !$0.settled }.map(\.threadId)
        let asked = Date().timeIntervalSince1970
        Task {
            let answer = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(returning: readT3Activity(path: Constants.t3DatabaseFile, threads: threads))
                }
            }
            if answer != nil { databaseReadAt = asked }
            let activity = answer ?? [:]
            // The rows' statuses come from T3's list, so have that catch up
            let soon = Date().addingTimeInterval(t3ListDelay)
            for thread in list.threads {
                guard let new = activity[thread.threadId], let old = lastActivity[thread.threadId],
                      new.finished != old.finished || new.isActive != old.isActive else { continue }
                askSoon(about: thread.projectId, at: soon)
            }
            lastActivity.merge(activity) { $1 }
            let distrusted = projectsToDistrust(list.projects.keys, problems: Set(problems.keys),
                                                askedAt: askedAt, databaseReadAt: databaseReadAt)
            changeLabels { $0.update(list.threads, activity: activity, outOfDate: distrusted, now: $1) }
            changeChoices { $0.update(list.threads, activity: activity, outOfDate: distrusted) }
            nextActivityRead = Date().addingTimeInterval(3)
            isReadingActivity = false
        }
    }

    // MARK: - List

    private func askSoon(about project: String, at soon: Date) {
        caughtUpAt[project] = soon
        nextCheck[project] = min(nextCheck[project] ?? soon, soon)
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
        if choices == nil { choices = Self.choicesFile.load() }
        let seen = Dictionary(sessions.values.compactMap { session in
            session.t3Thread.map { ($0, session.status) }
        }, uniquingKeysWith: { first, _ in first })
        if seen != lastSeen {
            let soon = Date().addingTimeInterval(t3ListDelay)
            for thread in list.threads where seen[thread.threadId] != lastSeen[thread.threadId] {
                askSoon(about: thread.projectId, at: soon)
            }
            lastSeen = seen
        }
        check(sessions: sessions)
        readActivity()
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
                save(new, to: Self.file)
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
    private func save(_ value: some Encodable, to file: String) {
        guard let data = try? JSONEncoder().encode(value),
              (try? data.write(to: URL(fileURLWithPath: file), options: .atomic)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file)
    }
}
