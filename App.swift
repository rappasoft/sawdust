import SwiftUI
import UserNotifications

let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Sawdust"
let scriptName = "sawdust"
/// Where the bundled script is. The app's own self-test points this at a stand-in.
var scriptPath = Bundle.main.path(forResource: scriptName, ofType: nil)

struct Item: Decodable, Identifiable {
    let id: Int
    let group, name, text, note, caution, reason, fix, how: String
    let path: String?
    let size: Double?
    let safe: Bool
    /// The script sets `how` where it builds the delete step: "trash", "gone", or "" when the row is locked.
    var deletable: Bool { !how.isEmpty }
    var forGood: Bool { how == "gone" }
}

struct Category: Decodable, Identifiable {
    let title, blurb: String
    var id: String { title }
}

struct Disk: Decodable { let free, total: Double }

/// The script's own totals: each folder counted once, real projects left out. `rows` is how many rows can be
/// ticked, and `partial` says the scan could not read every folder.
struct Summary: Decodable {
    let found, removable: Double
    let rows: Int
    let partial: Bool
}

/// What the menu bar shows. The script decides the wording, whether a scan is due and whether to speak up.
struct Status: Decodable {
    let title: String
    let lines: [String]
    let due: Bool
    let notice: String?
}

struct Message: Decodable {
    let item: Item?
    let groups: [Category]?
    let status, problem, log: String?
    let step, steps, done, removed: Int?
    let freed, fresh: Double?
    let disk: Disk?
    let summary: Summary?
    let ready, deleted, saved: Bool?
    let folders: [String]?
    let bulk: [Int]?
}

/// "1 item", "3 items"
func count(_ number: Int, _ noun: String = "item") -> String {
    "\(number) \(noun)\(number == 1 ? "" : "s")"
}

func gb(_ bytes: Double) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

/// Runs the bundled script, which holds every scan and delete rule.
@MainActor final class Scanner: ObservableObject {
    @Published var items: [Item] = []
    @Published var categories: [Category] = []
    @Published var picked: Set<Int> = []
    /// What the Review and Remove button ticks. The script decides: leftovers that carry no warning.
    @Published var bulk: Set<Int> = []
    @Published var status = ""
    @Published var progress = 0.0
    @Published var disk: Disk?
    @Published var summary: Summary?
    @Published var result: String?
    @Published var problems: [String] = []
    @Published var folders: [String] = []
    @Published var logPath: String?
    @Published var busy = false
    @Published var scanning = false
    /// True on a first launch, when the project folders are only a guess and nothing is saved yet.
    @Published var askFolders = false
    private var asked = false
    /// The review sheet is up. `leftOut` is how many rows with a warning Review and Remove left unticked.
    @Published var confirming = false
    @Published var leftOut = 0
    /// The list is too old to act on, and the window asks for a new scan instead.
    @Published var askRescan = false
    /// What was ticked before Review and Remove added its rows; nil when the user ticked by hand.
    private var tickedBefore: Set<Int>?
    /// When the list on screen was made, and for how long the script says it may be acted on.
    var scannedAt: Date?
    private var goodFor: TimeInterval = 7200
    /// Called when a scan or a removal in the window finishes, so the menu bar can show the new numbers.
    var onFinished: (() -> Void)?
    /// Called before a scan starts in the window. It takes over from a daily scan that is running.
    var onScanStart: (() -> Void)?
    /// When the script last said anything. A long silence usually means macOS is asking for folder access.
    private(set) var lastMessage = Date()
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var problemsBefore = 0

    func items(in title: String) -> [Item] { items.filter { $0.group == title } }
    func size(_ rows: [Item]) -> Double { rows.compactMap(\.size).reduce(0, +) }
    /// Snapshots have no known size, and "Zero KB" would read as nothing to gain.
    func label(_ rows: [Item]) -> String {
        rows.isEmpty || rows.contains { $0.size != nil } ? gb(size(rows)) : "size unknown"
    }
    /// "12 GB can go". Where no size is known it leads with what can be done: "can go, size unknown".
    func canGo(_ rows: [Item]) -> String {
        let size = label(rows)
        return size == "size unknown" ? "can go, \(size)" : "\(size) can go"
    }
    func category(_ title: String) -> Category? { categories.first { $0.title == title } }
    var available: [Item] { items.filter(\.deletable) }
    /// Rows the Review and Remove button leaves alone because they carry a warning.
    var warnedUnticked: [Item] { available.filter { !$0.caution.isEmpty && !picked.contains($0.id) } }
    var lockedItems: [Item] { items.filter { !$0.deletable } }
    var pickedItems: [Item] { items.filter { picked.contains($0.id) } }
    var shown: [Category] { categories.filter { category in items.contains { $0.group == category.title } } }
    var deleting: Bool { busy && !scanning }
    /// Scanning, removing, or about to: a daily scan must not start now.
    var occupied: Bool { busy || confirming }
    /// A window left open for days would otherwise act on folders as they were back then.
    var stale: Bool { scannedAt.map { Date().timeIntervalSince($0) > goodFor } ?? false }

    func scan() {
        onScanStart?()
        process?.terminate()
        process = nil
        (items, picked, bulk, problems, buffer, result, summary) = ([], [], [], [], Data(), nil, nil)
        (confirming, askRescan, tickedBefore, scannedAt) = (false, false, nil, nil)
        (busy, scanning, progress, status, lastMessage) = (true, true, 0, "Starting the scan...", Date())
        guard let script = scriptPath else {
            (busy, scanning, status) = (false, false, "Script missing from the app. Rebuild it.")
            return
        }
        let task = Process(), out = Pipe(), stdin = Pipe()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [script, "--app"]
        task.standardOutput = out
        task.standardInput = stdin
        do {
            try task.run()
        } catch {
            (busy, scanning, status) = (false, false, "Could not start: \(error.localizedDescription)")
            return
        }
        (process, input) = (task, stdin.fileHandleForWriting)
        Thread.detachNewThread { [weak self] in
            while true {
                let data = out.fileHandleForReading.availableData
                if data.isEmpty { break }
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.receive(data, from: task) } }
            }
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.ended(task) } }
        }
    }

    private func ended(_ task: Process) {
        guard task === process else { return }
        // the rows' delete steps lived in that script, so nothing on screen can be removed any more
        (items, picked, bulk, summary, process, input) = ([], [], [], nil, nil, nil)
        (confirming, tickedBefore, scannedAt) = (false, nil, nil)
        (busy, scanning, status) = (false, false, "The scanner stopped, so the list was cleared. Press Rescan.")
    }

    private func receive(_ data: Data, from task: Process) {
        guard task === process else { return }
        buffer.append(data)
        while let end = buffer.firstIndex(of: 10) {
            let line = Data(buffer[buffer.startIndex..<end])
            buffer = Data(buffer[buffer.index(after: end)...])
            guard let message = try? JSONDecoder().decode(Message.self, from: line) else { continue }
            lastMessage = Date()
            if let item = message.item { items.append(item) }
            if let list = message.groups { categories = list }
            if let found = message.folders { folders = found }
            if message.saved == false && !asked { (asked, askFolders) = (true, true) }
            if let path = message.log { logPath = path }
            if let space = message.disk { disk = space }
            if let numbers = message.summary { summary = numbers }
            if let ids = message.bulk { bulk = Set(ids) }
            if let seconds = message.fresh { goodFor = seconds }
            if let text = message.status { status = text }
            if let text = message.problem { problems.append(text) }
            if let step = message.step, let steps = message.steps { progress = Double(step - 1) / Double(steps) }
            if let id = message.done {  // also sent for a row that went away with its folder
                items.removeAll { $0.id == id }
                picked.remove(id)
            }
            if message.ready == true {
                (busy, scanning, progress) = (false, false, 1)
                if message.deleted == true {
                    let skipped = problems.count - problemsBefore
                    // the script's own count and size, with no folder counted twice
                    result = "Removed \(count(message.removed ?? 0)) (\(gb(message.freed ?? 0)))."
                        + (skipped > 0 ? " Skipped \(count(skipped)): see Problems." : "")
                        + " Free space may not rise until you empty the Trash and remove the local snapshots."
                    status = "Done."
                    picked = []
                } else {
                    status = "Scan finished. Nothing is removed until you confirm."
                    scannedAt = Date()
                }
                onFinished?()  // after a removal too: the script has written down the new numbers
            }
        }
    }

    /// The Review and Remove button: ticks what the script says can go without a warning, then asks.
    func review() {
        guard !stale else { return askRescan = true }
        tickedBefore = picked
        picked.formUnion(bulk)
        (leftOut, confirming) = (warnedUnticked.count, true)
    }

    /// Remove Selected: asks about what the user ticked by hand.
    func reviewTicked() {
        guard !stale else { return askRescan = true }
        (tickedBefore, leftOut, confirming) = (nil, 0, true)
    }

    /// Cancel in the review sheet. Rows the button ticked are unticked again.
    func cancelReview() {
        if let before = tickedBefore { picked = before }
        (tickedBefore, confirming) = (nil, false)
    }

    func delete() {
        (tickedBefore, confirming) = (nil, false)
        guard process?.isRunning == true, let input, let json = try? JSONEncoder().encode(Array(picked)) else {
            return
        }
        (busy, status, result) = (true, "Checking each item again, then removing it...", nil)
        problemsBefore = problems.count
        do {
            try input.write(contentsOf: json + Data([10]))
        } catch {  // the script went away between the check and the write
            (busy, status) = (false, "The scanner stopped. Press Rescan.")
        }
    }

    func chooseFolders() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.message = "Choose every folder where your projects live"
        panel.directoryURL = folders.first.map { URL(fileURLWithPath: $0) }
        guard panel.runModal() == .OK, !panel.urls.isEmpty else { return }
        if saveFolders(panel.urls.map(\.path)) { scan() }
    }

    /// Saves where the projects are, so the next launch does not have to guess.
    @discardableResult func saveFolders(_ paths: [String]) -> Bool {
        guard !paths.isEmpty, let script = scriptPath else { return false }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        task.arguments = [script, "--set-folders"] + paths
        do {
            try task.run()
            task.waitUntilExit()
            guard task.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
            return true
        } catch {
            problems.append("Could not save the folders: \(error.localizedDescription)")
            return false
        }
    }
}

/// The daily scan: a menu bar item, an hourly check whether a scan is due, and a notice when leftovers
/// pile up. It only ever runs the script's numbers-only modes, which remove nothing.
@MainActor final class DailyScan: ObservableObject {
    @Published var enabled = false
    @Published var status: Status?
    @Published var scanning = false
    @Published var problem: String?
    var onChange: (() -> Void)?
    /// True while the window is scanning or removing, so two scans never run at once.
    var isBusy: () -> Bool = { false }
    private var timer: Timer?
    /// The daily scan that is running, if any.
    private var running: Process?
    /// Seconds a daily scan may take. One that stands still must not keep the window's buttons off for good.
    static var limit: TimeInterval = 2 * 3600
    /// Where the login item is written instead of ~/Library/LaunchAgents. Set for tests, which also show
    /// no notifications.
    private let agents: URL?
    private var testing: Bool { agents != nil }

    /// The login item: a launchd file that starts the app in the menu bar. It exists exactly while the
    /// switch is on.
    private var agentFile: URL {
        (agents ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents"))
            .appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "local.sawdust").daily.plist")
    }

    init(agents: URL? = ProcessInfo.processInfo.environment["SAWDUST_AGENTS"].map { URL(fileURLWithPath: $0) }) {
        self.agents = agents
        enabled = FileManager.default.fileExists(atPath: agentFile.path)
    }

    /// Points the login item at this copy of the app, but only when the copy it names is gone, for example
    /// because the app was moved. Starting another copy must not take the login item over.
    func repairAgent() {
        let job = (try? Data(contentsOf: agentFile)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        let program = (job?["ProgramArguments"] as? [String])?.first
        if program.map({ !FileManager.default.isExecutableFile(atPath: $0) }) ?? true { writeAgent() }
    }

    func start() {
        guard enabled else { return }
        repairAgent()
        refresh()
        timer?.invalidate()
        // hourly, because sleep breaks a 24 hour timer; the script says whether a scan is due
        timer = Timer.scheduledTimer(withTimeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { [weak self] in self?.check() }
    }

    func setEnabled(_ on: Bool) {
        problem = nil
        if on {
            guard writeAgent() else { return }
            if !testing { UNUserNotificationCenter.current().requestAuthorization(options: [.alert]) { _, _ in } }
            enabled = true
            start()
        } else {
            try? FileManager.default.removeItem(at: agentFile)
            enabled = false
            timer?.invalidate()
            timer = nil
        }
        onChange?()
    }

    @discardableResult private func writeAgent() -> Bool {
        guard let program = Bundle.main.executablePath else { return false }
        let label = agentFile.deletingPathExtension().lastPathComponent
        let job: [String: Any] = ["Label": label, "ProgramArguments": [program, "--background"], "RunAtLoad": true,
                                  "ProcessType": "Interactive", "LimitLoadToSessionType": "Aqua",
                                  "AssociatedBundleIdentifiers": [Bundle.main.bundleIdentifier ?? label]]
        do {
            try FileManager.default.createDirectory(at: agentFile.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
                .write(to: agentFile, options: .atomic)
            return true
        } catch {
            problem = "Could not turn on the daily scan: \(error.localizedDescription)"
            return false
        }
    }

    /// Reads the last numbers without scanning.
    func refresh() {
        run(["--status"]) { [weak self] status in
            self?.status = status
            self?.onChange?()
        }
    }

    private func check() {
        guard enabled, !scanning else { return }
        run(["--status"]) { [weak self] status in
            guard let self else { return }
            self.status = status
            self.onChange?()
            if status?.due == true && !self.isBusy() { self.scanNow() }
        }
    }

    func scanNow() {
        guard !scanning else { return }
        scanning = true
        onChange?()
        guard !testing else { return summarize(mayNotify: false) }
        UNUserNotificationCenter.current().getNotificationSettings { [weak self] settings in
            let allowed = [.authorized, .provisional].contains(settings.authorizationStatus)
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.summarize(mayNotify: allowed) } }
        }
    }

    /// When no notice can be shown, the script is told, so it does not write the number down as seen.
    static func summaryArguments(mayNotify: Bool) -> [String] { ["--summary"] + (mayNotify ? [] : ["--no-notice"]) }

    private func summarize(mayNotify: Bool) {
        var started: Process?
        started = run(Self.summaryArguments(mayNotify: mayNotify), lowPriority: true) { [weak self] status in
            guard let self, self.running === started else { return }  // stopped: cancel() has tidied up
            (self.running, self.scanning) = (nil, false)
            if let status { self.status = status }
            if let text = status?.notice, mayNotify {
                let content = UNMutableNotificationContent()
                content.title = appName
                content.body = text
                UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: "leftovers", content: content, trigger: nil))
            }
            self.onChange?()
        }
        running = started
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.limit) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, let started, self.running === started else { return }
                self.cancel()
                self.problem = "The daily scan did not finish in time and was stopped. Press Rescan to look now."
                self.onChange?()
            }
        }
    }

    /// Stops a daily scan that is running. It only looks, so it can end at any point.
    func cancel() {
        guard let task = running else { return }
        running = nil
        task.terminate()
        task.waitUntilExit()  // a moment: told to stop, the script stops at once and takes its command along
        scanning = false
        onChange?()
    }

    @discardableResult
    private func run(_ arguments: [String], lowPriority: Bool = false, then: @escaping (Status?) -> Void) -> Process? {
        guard let script = scriptPath else {
            then(nil)
            return nil
        }
        let task = Process(), out = Pipe()
        // a scan is minutes of disk work, so the daily one runs in the background band
        task.executableURL = URL(fileURLWithPath: lowPriority ? "/usr/sbin/taskpolicy" : "/usr/bin/python3")
        task.arguments = (lowPriority ? ["-b", "/usr/bin/python3"] : []) + [script] + arguments
        task.standardOutput = out
        task.standardInput = FileHandle.nullDevice
        task.terminationHandler = { _ in
            let status = try? JSONDecoder().decode(Status.self, from: out.fileHandleForReading.readDataToEndOfFile())
            DispatchQueue.main.async { then(status) }
        }
        do {
            try task.run()
            return task
        } catch {
            then(nil)
            return nil
        }
    }
}

struct SegmentBar: View {
    let parts: [(fraction: Double, color: Color)]

    var body: some View {
        GeometryReader { geometry in
            HStack(spacing: 0) {
                ForEach(parts.indices, id: \.self) { index in
                    Rectangle().fill(parts[index].color)
                        .frame(width: max(0, geometry.size.width * min(1, parts[index].fraction)))
                }
                Spacer(minLength: 0)
            }
        }
        .frame(height: 12)
        .background(Color.secondary.opacity(0.15))
        .clipShape(RoundedRectangle(cornerRadius: 4))
    }
}

struct Tile<Extra: View>: View {
    let title, value, detail: String
    let color: Color
    /// Shown under the text, for a tile that can act on its number.
    @ViewBuilder let extra: () -> Extra

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title.bold()).monospacedDigit().foregroundStyle(color)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            extra()
        }
        .frame(maxWidth: .infinity, minHeight: 78, maxHeight: .infinity, alignment: .topLeading)
        .padding(12)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

extension Tile where Extra == EmptyView {
    init(title: String, value: String, detail: String, color: Color) {
        self.init(title: title, value: value, detail: detail, color: color) { EmptyView() }
    }
}

struct Legend: View {
    let color: Color
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// How a row is removed. Shown on every row, so "Trash" and "for good" are never guessed from the category.
struct MethodTag: View {
    let item: Item

    var body: some View {
        Text(item.forGood ? "For good" : "Trash").font(.caption)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background((item.forGood ? Color.red : Color.blue).opacity(0.2), in: Capsule())
            .help(item.forGood ? "Deleted for good. It cannot be put back." : "Moved to the Trash. You can put it back.")
    }
}

struct Caution: View {
    let text: String

    var body: some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .font(.caption).foregroundStyle(.yellow).lineLimit(3).help(text)
    }
}

struct DailyCard: View {
    @ObservedObject var daily: DailyScan

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle("Scan every day", isOn: Binding(get: { daily.enabled }, set: { daily.setEnabled($0) }))
                .toggleStyle(.switch)
            Text("Keeps Sawdust in the menu bar and starts it when you log in. It looks once a day and tells you "
                 + "when leftovers pile up. It only looks: nothing is removed without you.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if daily.enabled, let lines = daily.status?.lines {
                Text("In the menu bar: " + (daily.scanning ? "scanning..." : lines.joined(separator: " · ")))
                    .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            if let problem = daily.problem { Text(problem).font(.caption).foregroundStyle(.red) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// Shown on every page while a scan runs, so it is obvious that something is happening.
struct ScanBanner: View {
    @ObservedObject var scanner: Scanner

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { moment in
            HStack(alignment: .top, spacing: 12) {
                ProgressView()
                VStack(alignment: .leading, spacing: 6) {
                    Text("Scanning your Mac").font(.headline)
                    Text(scanner.status).foregroundStyle(.secondary)
                    ProgressView(value: scanner.progress)
                    Text(moment.date.timeIntervalSince(scanner.lastMessage) > 20
                         ? "Still on this step. Big folders take a while. If macOS is asking whether Sawdust may "
                           + "read a folder, the scan waits a minute for your answer, then goes on without it."
                         : "Results appear as each step finishes. A full scan takes a few minutes.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12).frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
        }
    }
}

struct OverviewView: View {
    @ObservedObject var scanner: Scanner
    @ObservedObject var daily: DailyScan
    @Binding var selection: String?

    var body: some View {
        let partial = scanner.summary?.partial == true
        // the script's totals count each folder once and leave out real projects; the menu bar shows the same
        let canGo = scanner.summary?.removable ?? 0
        let locked = scanner.summary.map { max(0, $0.found - $0.removable) } ?? 0
        let largest = max(1, scanner.shown.map { scanner.size(scanner.items(in: $0.title)) }.max() ?? 1)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if scanner.scanning { ScanBanner(scanner: scanner) }
                if let result = scanner.result {
                    HStack {
                        Label(result, systemImage: "checkmark.circle.fill")
                        Spacer()
                        if let log = scanner.logPath {
                            Button("Open Log") { NSWorkspace.shared.open(URL(fileURLWithPath: log)) }
                                .help("Lists everything this app removed, and where it went")
                        }
                    }
                    .padding(10)
                    .background(Color.green.opacity(0.15), in: RoundedRectangle(cornerRadius: 8))
                }
                if partial && !scanner.scanning {
                    Label("This scan could not read every folder, so the totals may be low and Review and Remove "
                          + "ticks nothing. See Problems, then press Rescan.",
                          systemImage: "exclamationmark.triangle.fill")
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.yellow.opacity(0.18), in: RoundedRectangle(cornerRadius: 8))
                }
                if let disk = scanner.disk {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("\(gb(disk.free)) free of \(gb(disk.total))").font(.title2.bold())
                        SegmentBar(parts: [
                            (max(0, disk.total - disk.free - canGo - locked) / disk.total, Color.secondary.opacity(0.5)),
                            (locked / disk.total, .orange),
                            (canGo / disk.total, .green),
                        ])
                        HStack(spacing: 14) {
                            Legend(color: Color.secondary.opacity(0.5), text: "Everything else")
                            Legend(color: .orange, text: "AI leftovers, locked: \(gb(locked))")
                            Legend(color: .green, text: "AI leftovers you can remove: \(gb(canGo))")
                            Legend(color: Color.secondary.opacity(0.15), text: "Free")
                        }
                    }
                }
                HStack(spacing: 12) {
                    Tile(title: "Can remove now", value: gb(canGo),
                         detail: "\(count(scanner.summary?.rows ?? 0)) you can tick", color: .green) {
                        Button("Review and Remove...") { scanner.review() }
                            .disabled(scanner.bulk.isEmpty || scanner.busy || daily.scanning)
                            .help(scanner.scanning ? "Available when the scan finishes"
                                  : daily.scanning ? "Available when the daily scan finishes. Rescan scans here now."
                                  : partial ? "The scan could not read every folder, so nothing is ticked for you. "
                                              + "See Problems, then press Rescan."
                                  : scanner.bulk.isEmpty
                                  ? "Everything left has a warning or is one of your own projects. Tick those yourself."
                                  : "Ticks everything that can go without a warning, then shows the list. "
                                    + "Nothing is removed until you confirm.")
                            .padding(.top, 4)
                    }
                    Tile(title: "Locked right now", value: gb(locked),
                         detail: "Leftovers in use, holding unsaved work, or needed by something else.",
                         color: .orange)
                    Tile(title: "Selected", value: gb(scanner.size(scanner.pickedItems)),
                         detail: "\(count(scanner.picked.count)) ticked", color: .accentColor)
                }.fixedSize(horizontal: false, vertical: true)  // the three tiles stay the same height
                DailyCard(daily: daily)
                HStack {
                    Text("Where it is").font(.headline)
                    Spacer()
                    Button("Select Everything Marked Safe") {
                        scanner.picked.formUnion(scanner.available.filter(\.safe).map(\.id))
                    }
                    .disabled(scanner.deleting)
                    .help("Ticks caches and test databases that come back by themselves. You still confirm before anything is removed.")
                }
                ForEach(scanner.shown) { category in
                    let rows = scanner.items(in: category.title)
                    let open = rows.filter(\.deletable)
                    let shut = scanner.size(rows.filter { !$0.deletable })
                    Button { selection = category.title } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(category.title)
                                Spacer()
                                Text(scanner.canGo(open)).foregroundStyle(.green)
                                if shut > 0 { Text("\(gb(shut)) locked").foregroundStyle(.orange) }
                                Image(systemName: "chevron.right").foregroundStyle(.secondary)
                            }
                            SegmentBar(parts: [(scanner.size(open) / largest, .green), (shut / largest, .orange)])
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                Text("Project folders: \(scanner.folders.isEmpty ? "none chosen yet" : scanner.folders.joined(separator: ", "))")
                    .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                Text("The totals at the top count each folder once and leave out your real projects, so they can be "
                     + "lower than the categories added up. Snapshot size is unknown until they are removed.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }.padding(20)
        }
    }
}

struct Row: View {
    @ObservedObject var scanner: Scanner
    let item: Item
    @State private var showingWhy = false

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if item.deletable {
                    Toggle("", isOn: Binding(
                        get: { scanner.picked.contains(item.id) },
                        set: { on in
                            if on { scanner.picked.insert(item.id) } else { scanner.picked.remove(item.id) }
                        }
                    )).toggleStyle(.checkbox).labelsHidden().disabled(scanner.deleting)
                } else {
                    Button { showingWhy = true } label: {
                        Image(systemName: "lock.fill").foregroundStyle(.orange)
                    }
                    .buttonStyle(.plain).help("Why is this locked?")
                    .popover(isPresented: $showingWhy, arrowEdge: .trailing) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Locked: \(item.reason)").font(.headline)
                            if !item.fix.isEmpty { Text(item.fix) }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .padding().frame(width: 360, alignment: .leading)
                    }
                }
            }.frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                    .foregroundStyle(item.deletable ? HierarchicalShapeStyle.primary : .secondary)
                if !item.deletable {
                    Text("Locked: \(item.reason)").font(.caption).foregroundStyle(.orange).lineLimit(2)
                        .help(item.reason)
                } else if !item.note.isEmpty {
                    Text(item.note).font(.caption).foregroundStyle(.secondary).lineLimit(1).help(item.note)
                }
                if !item.caution.isEmpty { Caution(text: item.caution) }
            }
            Spacer()
            if item.safe {
                Text("Safe").font(.caption).padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.green.opacity(0.2), in: Capsule())
                    .help("Comes back by itself when needed")
            }
            if item.deletable { MethodTag(item: item) }
            Text(item.text).monospacedDigit().frame(width: 76, alignment: .trailing)
            Button {
                if let path = item.path {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            } label: { Image(systemName: "folder") }
                .buttonStyle(.borderless).help("Show in Finder")
                .opacity(item.path == nil ? 0 : 1).disabled(item.path == nil)
        }.padding(.vertical, 2)
    }
}

struct CategoryView: View {
    @ObservedObject var scanner: Scanner
    let category: Category
    @State private var filter = "All"

    var body: some View {
        let all = scanner.items(in: category.title)
        let open = all.filter(\.deletable)
        let locked = all.filter { !$0.deletable }
        let rows = all.filter { filter == "All" || (filter == "Can remove") == $0.deletable }
        let hows = Set(open.map(\.how))
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text(category.title).font(.title2.bold())
                    if hows == ["trash"] {
                        Text("Goes to Trash").font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.blue.opacity(0.2), in: Capsule())
                    } else if hows == ["gone"] {
                        Text("Deleted for good").font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.red.opacity(0.2), in: Capsule())
                    }
                    Spacer()
                    Text(scanner.label(all)).font(.title2).monospacedDigit()
                }
                Text(category.blurb).foregroundStyle(.secondary)
                if scanner.scanning {
                    // one line here; the tall banner on this page pushed the content under the title bar
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Scanning. \(scanner.status). " + (all.isEmpty ? "Nothing here yet." : "More may appear."))
                            .foregroundStyle(.secondary).lineLimit(1)
                    }
                } else {
                    Text(scanner.label(open) == "size unknown"
                         ? "\(count(open.count)) can be removed. The size is not known until it is gone."
                         : "\(scanner.label(open)) can be removed in \(count(open.count)).")
                }
                if !locked.isEmpty {
                    Label("\(locked.count) locked (\(gb(scanner.size(locked)))). The reason is under each one. "
                          + "Click a lock for what to do.", systemImage: "lock.fill")
                        .foregroundStyle(.orange)
                }
                if open.contains(where: { !$0.caution.isEmpty }) {
                    Label("Rows with a yellow warning affect something else. Read it before you tick them.",
                          systemImage: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
                HStack {
                    Picker("Show", selection: $filter) {
                        ForEach(["All", "Can remove", "Locked"], id: \.self) { Text($0) }
                    }.pickerStyle(.segmented).labelsHidden().frame(width: 280)
                    Spacer()
                    Button("Select All Available") { scanner.picked.formUnion(open.map(\.id)) }
                    Button("Select None") { scanner.picked.subtract(all.map(\.id)) }
                }.disabled(scanner.deleting)
            }.padding(16)
            Divider()
            List(rows) { Row(scanner: scanner, item: $0) }
        }
    }
}

/// The one destructive step. It lists every item by name, says which cannot be undone, and Return cancels.
struct ConfirmView: View {
    @ObservedObject var scanner: Scanner
    @ObservedObject var daily: DailyScan
    @State private var understood = false

    var body: some View {
        let leftOut = scanner.leftOut  // rows with a warning that Review and Remove left unticked
        let gone = scanner.pickedItems.filter(\.forGood)
        let trash = scanner.pickedItems.filter { !$0.forGood }
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove \(count(scanner.picked.count)), \(scanner.label(scanner.pickedItems))?").font(.title2.bold())
            if !gone.isEmpty && !trash.isEmpty {
                // the two parts are sections of one long list, and only the first is in view without scrolling
                Text("\(scanner.label(gone)) is deleted for good and \(scanner.label(trash)) goes to the Trash. "
                     + "Scroll the list for the second part.")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            List {
                if !gone.isEmpty {
                    Section {
                        ForEach(gone) { line($0) }
                    } header: {
                        Label("Deleted for good, cannot be undone: \(count(gone.count)), \(scanner.label(gone))",
                              systemImage: "xmark.bin.fill").foregroundStyle(.red)
                    }
                }
                if !trash.isEmpty {
                    Section {
                        ForEach(trash) { line($0) }
                    } header: {
                        Label("Moved to the Trash, can be put back: \(count(trash.count)), \(scanner.label(trash))",
                              systemImage: "trash")
                    }
                }
            }
            if leftOut > 0 {
                Label("Left unticked: \(count(leftOut)) with a warning. Read the warning on each one's page and "
                      + "tick it yourself if you want it gone.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
            }
            if scanner.summary?.partial == true {
                Label("This scan could not read every folder, so a warning about what is in them may be missing. "
                      + "See Problems.", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.yellow).fixedSize(horizontal: false, vertical: true)
            }
            Text("Each item is checked again right before it is removed. Anything in use, holding unsaved work, "
                 + "or needed by something else is skipped and listed under Problems.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !gone.isEmpty {
                Toggle("I understand that \(count(gone.count)) cannot be recovered", isOn: $understood)
                    .toggleStyle(.checkbox)
            }
            HStack {
                Spacer()
                // Esc and Return both cancel, so a stray key press never removes anything
                Button("") { scanner.cancelReview() }.keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                Button("Cancel") { scanner.cancelReview() }.keyboardShortcut(.defaultAction)
                // a daily scan cannot start while this sheet is up; should one run anyway, nothing is removed
                Button("Remove \(count(scanner.picked.count))", role: .destructive) { scanner.delete() }
                    .disabled((!gone.isEmpty && !understood) || daily.scanning)
            }
        }
        .padding(20)
        .frame(width: 720, height: 600)
    }

    private func line(_ item: Item) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(item.name).lineLimit(1).truncationMode(.middle).help(item.name)
                Spacer()
                Text(item.text).monospacedDigit().foregroundStyle(.secondary)
            }
            Text(item.group).font(.caption).foregroundStyle(.secondary)
            if !item.caution.isEmpty { Caution(text: item.caution) }
        }
    }
}

struct ContentView: View {
    @ObservedObject var scanner: Scanner
    @ObservedObject var daily: DailyScan
    @State private var selection: String? = "Overview"

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                List(selection: $selection) {
                    // plain String tags: a row tagged with an optional can be shown but never clicked
                    Label("Overview", systemImage: "chart.bar.fill").tag("Overview")
                    Section("What was found") {
                        ForEach(scanner.shown) { category in
                            HStack {
                                Text(category.title).lineLimit(1)
                                Spacer()
                                Text(scanner.label(scanner.items(in: category.title)))
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }.tag(category.title)
                        }
                    }
                    if !scanner.problems.isEmpty {
                        Label("Problems (\(scanner.problems.count))", systemImage: "exclamationmark.triangle.fill")
                            .tag("Problems")
                    }
                }
                .navigationSplitViewColumnWidth(min: 260, ideal: 300)
            } detail: {
                if selection == "Problems" {
                    List(scanner.problems, id: \.self) { Text($0).textSelection(.enabled) }
                } else if let title = selection, let category = scanner.category(title) {
                    CategoryView(scanner: scanner, category: category).id(title)
                } else {
                    OverviewView(scanner: scanner, daily: daily, selection: $selection)
                }
            }
            .toolbar {
                ToolbarItemGroup {
                    // stopping the script in the middle of a removal could leave an item half removed. A scan
                    // started here stops a daily scan first: two at once would each see the other's open
                    // files as "in use"
                    Button("Project Folders...") { scanner.chooseFolders() }
                        .disabled(scanner.busy)
                    Button { scanner.scan() } label: {
                        if scanner.scanning {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Scanning...")
                            }
                        } else {
                            Text("Rescan")
                        }
                    }
                    .disabled(scanner.busy)
                    .help(daily.scanning ? "Scans here now. The daily scan that is running stops." : "Look again")
                }
            }
            Divider()
            HStack(spacing: 12) {
                if scanner.busy || daily.scanning { ProgressView().controlSize(.small) }
                if scanner.scanning { ProgressView(value: scanner.progress).frame(width: 120) }
                Text(daily.scanning && !scanner.busy ? "The daily scan is running in the background..." : scanner.status)
                    .foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("\(scanner.picked.count) selected, \(scanner.label(scanner.pickedItems))")
                Button("Clear") { scanner.picked = [] }.disabled(scanner.picked.isEmpty || scanner.deleting)
                Button("Remove Selected...", role: .destructive) { scanner.reviewTicked() }
                    .disabled(scanner.picked.isEmpty || scanner.busy || daily.scanning)
                    .help(scanner.scanning ? "Available when the scan finishes"
                          : daily.scanning ? "Available when the daily scan finishes. Rescan scans here now."
                          : "Shows everything ticked and asks before removing it")
            }.padding(12)
        }
        .frame(minWidth: 1000, minHeight: 620)
        .sheet(isPresented: $scanner.confirming) {
            ConfirmView(scanner: scanner, daily: daily)
        }
        .alert("This list is too old to remove from", isPresented: $scanner.askRescan) {
            Button("Scan Again") { scanner.scan() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("It was made \(scanner.scannedAt?.formatted(.relative(presentation: .named)) ?? "a while ago"), "
                 + "and folders may have changed since. Scan again, then pick what to remove.")
        }
        .alert("Where are your projects?", isPresented: $scanner.askFolders) {
            Button("Choose Folders...") { scanner.chooseFolders() }
            if !scanner.folders.isEmpty {
                Button("Use These") { scanner.saveFolders(scanner.folders) }
            }
        } message: {
            Text("Sawdust looks inside your project folders for dependency folders, project copies and worktrees. "
                 + (scanner.folders.isEmpty
                    ? "It found none of the usual folders, so choose where your projects are."
                    : "It found: \(scanner.folders.joined(separator: ", ")). Use these, or choose your own. "
                      + "You can change this later with Project Folders."))
        }
    }
}

/// The app shell. With the daily scan on it lives in the menu bar: started at login without a window,
/// and closing the window leaves it running. With it off it is an ordinary app that quits with its window.
@main @MainActor final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate,
                                          UNUserNotificationCenterDelegate {
    static func main() {
        signal(SIGPIPE, SIG_IGN)  // writing to a script that is gone must fail as an error, not end the app
        if CommandLine.arguments.contains("--selftest") { exit(selfTest() ? 0 : 1) }
        let delegate = AppDelegate()
        NSApplication.shared.delegate = delegate
        NSApplication.shared.run()
    }

    private let scanner = Scanner()
    private let daily = DailyScan()
    private var window: NSWindow?
    private var windowWasClosed = false
    private var statusItem: NSStatusItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMainMenu()
        UNUserNotificationCenter.current().delegate = self
        scanner.onFinished = { [weak self] in self?.daily.refresh() }
        scanner.onScanStart = { [weak self] in self?.daily.cancel() }
        daily.isBusy = { [weak self] in self?.scanner.occupied ?? false }
        daily.onChange = { [weak self] in self?.showStatusItem() }
        showStatusItem()
        daily.start()
        if CommandLine.arguments.contains("--background") {
            // started at login: the menu bar item only, with no window and no full scan
            guard daily.enabled else { return NSApp.terminate(nil) }
            NSApp.setActivationPolicy(.accessory)
        } else {
            showWindow()
        }
    }

    private func showWindow() {
        NSApp.setActivationPolicy(.regular)
        if window == nil {
            let host = NSHostingController(rootView: ContentView(scanner: scanner, daily: daily))
            host.sceneBridgingOptions = [.toolbars]
            let made = NSWindow(contentViewController: host)
            made.title = appName
            made.styleMask.insert([.resizable, .miniaturizable, .closable, .fullSizeContentView])
            made.toolbarStyle = .unified
            made.setContentSize(NSSize(width: 1100, height: 720))
            made.center()
            made.isReleasedWhenClosed = false
            made.delegate = self
            made.setFrameAutosaveName("main")
            window = made
            scanner.scan()
        } else if windowWasClosed && !scanner.busy {
            scanner.scan()  // with the daily scan on the app runs for days, so the old list would be stale
        }
        windowWasClosed = false
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        windowWasClosed = true
        if daily.enabled { NSApp.setActivationPolicy(.accessory) }  // stay in the menu bar, leave the Dock
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { !daily.enabled }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        showWindow()
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // quitting in the middle of a removal could leave an item half removed
        guard scanner.deleting else { return .terminateNow }
        NSSound.beep()
        showWindow()
        return .terminateCancel
    }

    private func showStatusItem() {
        guard daily.enabled else {
            if let item = statusItem { NSStatusBar.system.removeStatusItem(item) }
            statusItem = nil
            return
        }
        let item = statusItem ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem = item
        let title = daily.scanning ? "..." : daily.status?.title ?? ""
        item.button?.image = NSImage(systemSymbolName: "paintbrush.fill", accessibilityDescription: appName)
        item.button?.imagePosition = .imageLeading
        item.button?.title = title.isEmpty ? "" : " " + title
        let menu = NSMenu()
        menu.autoenablesItems = false
        for line in daily.scanning ? ["Scanning..."] : daily.status?.lines ?? ["No scan yet"] {
            menu.addItem(withTitle: line, action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Scan Now", action: #selector(scanNow), keyEquivalent: "").isEnabled = !daily.scanning
        menu.addItem(withTitle: "Open \(appName)...", action: #selector(openMain), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Turn Off Daily Scan", action: #selector(turnOff), keyEquivalent: "")
        menu.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
            .target = NSApp
        for entry in menu.items where entry.action != nil && entry.target == nil { entry.target = self }
        item.menu = menu
        if ProcessInfo.processInfo.environment["SAWDUST_AGENTS"] != nil {  // tests read this to see the item
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let window = item.button?.window
                let drawn = window?.occlusionState.contains(.visible) ?? false
                FileHandle.standardError.write(Data(
                    "menu bar item: title '\(title)' visible \(item.isVisible) drawn \(drawn) at \(window?.frame ?? .zero) on screen \(window?.screen?.frame ?? .zero)\n".utf8))
            }
        }
    }

    @objc private func scanNow() {
        // the menu is not rebuilt when the window starts scanning, so ask at the moment of the click
        if scanner.occupied { NSSound.beep() } else { daily.scanNow() }
    }
    @objc private func openMain() { showWindow() }
    @objc private func turnOff() {
        daily.setEnabled(false)
        if window?.isVisible != true { NSApp.terminate(nil) }  // nothing left to show
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse,
                                            withCompletionHandler done: @escaping () -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { self.showWindow() }
            done()
        }
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification,
        withCompletionHandler done: @escaping (UNNotificationPresentationOptions) -> Void) {
        done([.banner])
    }

    /// A plain AppKit app has no menus until it builds them.
    private func buildMainMenu() {
        let main = NSMenu()
        let app = NSMenu()
        app.addItem(withTitle: "About \(appName)", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                    keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "Hide \(appName)", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "Quit \(appName)", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let windows = NSMenu(title: "Window")
        windows.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        for menu in [app, edit, windows] {
            let holder = NSMenuItem()
            holder.submenu = menu
            main.addItem(holder)
        }
        NSApp.mainMenu = main
        NSApp.windowsMenu = windows
    }
}

/// `Sawdust --selftest`: the window's own logic against a stand-in for the script. It opens no window, shows
/// no notification, and writes only inside a temporary folder.
@MainActor func selfTest() -> Bool {
    let files = FileManager.default
    let folder = files.temporaryDirectory.appendingPathComponent("sawdust-selftest-\(getpid())")
    try? files.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: folder) }
    // lists three rows, removes what it is sent, and goes away when sent nothing. --summary never ends
    let standIn = """
    import json, os, sys, time
    here = os.path.dirname(os.path.abspath(__file__))
    open(os.path.join(here, "calls"), "a").write(" ".join(sys.argv[1:]) + "\\n")
    def send(**message): print(json.dumps(message), flush=True)
    def numbers(rows): return dict(found=30, removable=10 * rows, rows=rows, partial=False)
    if "--status" in sys.argv:
        send(title="1.0 GB", lines=["one line"], due=False)
    elif "--summary" in sys.argv:
        open(os.path.join(here, "pid"), "w").write(str(os.getpid()) + "\\n")
        time.sleep(600)
    else:
        send(folders=[], saved=True, disk=dict(free=1, total=2), log="", fresh=7200,
             groups=[dict(title="Caches and logs", blurb="")])
        for number, caution in enumerate(["", "", "read this first"]):
            send(item=dict(id=number, group="Caches and logs", name=f"/row/{number}", path=None, size=10,
                           text="10 bytes", note="", caution=caution, reason="", fix="", safe=False, how="trash"))
        send(ready=True, disk=dict(free=1, total=2), summary=numbers(3), bulk=[0, 1])
        for line in sys.stdin:
            picks = json.loads(line)
            if not picks: sys.exit(3)
            for pick in picks: send(done=pick)
            send(ready=True, deleted=True, removed=len(picks), freed=10 * len(picks), disk=dict(free=1, total=2),
                 summary=numbers(3 - len(picks)), bulk=[])
    """
    let script = folder.appendingPathComponent("stand-in")
    try? standIn.write(to: script, atomically: true, encoding: .utf8)
    scriptPath = script.path

    var failed: [String] = []
    func expect(_ holds: Bool, _ what: String) { if !holds { failed.append(what) } }
    func wait(_ seconds: Double = 20, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return done()
    }

    // a scan: its rows and numbers arrive, and a daily scan is told to make way
    let scanner = Scanner()
    var finished = 0, madeWay = 0
    scanner.onFinished = { finished += 1 }
    scanner.onScanStart = { madeWay += 1 }
    scanner.scan()
    expect(wait { !scanner.busy && scanner.items.count == 3 }, "a scan lists its rows")
    expect(madeWay == 1 && finished == 1, "a scan makes a daily scan stop first, and reports when it is done")
    expect(scanner.summary?.rows == 3 && scanner.summary?.partial == false && scanner.bulk == [0, 1],
           "the script's numbers and its rows for the button are taken over")

    // a row with no known size says what can be done first, so it does not read "size unknown can go"
    let unsized = try? JSONDecoder().decode(Item.self, from: Data("""
        {"id": 9, "group": "g", "name": "n", "text": "?", "note": "", "caution": "", "reason": "", "fix": "",
         "how": "gone", "path": null, "size": null, "safe": false}
        """.utf8))
    expect(unsized.map { scanner.canGo([$0]) } == "can go, size unknown" && scanner.canGo(scanner.items).hasSuffix(" can go"),
           "a row of unknown size reads 'can go, size unknown'")

    // Review and Remove ticks the script's rows; Cancel unticks them again and keeps what was ticked by hand
    scanner.review()
    expect(scanner.confirming && scanner.occupied && scanner.picked == [0, 1] && scanner.leftOut == 1,
           "the button ticks the rows without a warning and counts the one it left")
    scanner.cancelReview()
    expect(!scanner.confirming && scanner.picked.isEmpty, "cancelling the review unticks what the button ticked")
    scanner.picked = [2]
    scanner.review()
    scanner.cancelReview()
    expect(scanner.picked == [2], "cancelling keeps a row that was ticked by hand")
    scanner.reviewTicked()
    scanner.cancelReview()
    expect(scanner.picked == [2], "cancelling a review of hand-ticked rows changes nothing")

    // a list older than the script allows is not acted on
    scanner.scannedAt = Date(timeIntervalSinceNow: -7201)
    scanner.review()
    expect(scanner.askRescan && !scanner.confirming && scanner.picked == [2], "an old list asks for a new scan")
    scanner.askRescan = false
    scanner.reviewTicked()
    expect(scanner.askRescan && !scanner.confirming, "an old list asks for a new scan before hand-ticked rows too")
    (scanner.askRescan, scanner.scannedAt, scanner.picked) = (false, Date(), [])

    // a removal: the rows go, the result is the script's, and the menu bar is told
    scanner.review()
    scanner.delete()
    expect(!scanner.confirming && wait { !scanner.busy && scanner.items.count == 1 }, "a removal takes its rows away")
    expect(scanner.result?.hasPrefix("Removed 2 items") == true && scanner.picked.isEmpty && scanner.summary?.rows == 1,
           "a removal shows the script's count")
    expect(finished == 2, "the menu bar is told after a removal too")

    // the script goes away: nothing stays on screen to remove, and Remove does nothing
    scanner.delete()  // nothing ticked, which makes the stand-in exit
    expect(wait { scanner.status.contains("stopped") }, "a script that goes away is noticed")
    expect(scanner.items.isEmpty && scanner.bulk.isEmpty && !scanner.busy, "its rows are cleared")
    scanner.picked = [2]
    scanner.delete()
    expect(!scanner.busy, "Remove does nothing once the script is gone")

    // the login item is only repaired when the app it names is gone
    let agents = folder.appendingPathComponent("agents")
    let agent = agents.appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "local.sawdust").daily.plist")
    func name(_ program: String) {
        try? files.createDirectory(at: agents, withIntermediateDirectories: true)
        try? PropertyListSerialization.data(fromPropertyList: ["ProgramArguments": [program, "--background"]],
                                            format: .xml, options: 0).write(to: agent)
    }
    func named() -> String? {
        let job = (try? Data(contentsOf: agent)).flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }
        return (job?["ProgramArguments"] as? [String])?.first
    }
    name("/usr/bin/true")
    let daily = DailyScan(agents: agents)
    daily.repairAgent()
    expect(daily.enabled && named() == "/usr/bin/true", "another copy of the app leaves the login item alone")
    name("/no/such/Sawdust")
    daily.repairAgent()
    expect(named() != nil && named() == Bundle.main.executablePath, "a login item naming a missing app is repaired")

    // a daily scan can be stopped, is stopped when it takes too long, and says when no notice can be shown
    let pidFile = folder.appendingPathComponent("pid")
    func pid() -> Int32? {
        (try? String(contentsOf: pidFile, encoding: .utf8)).flatMap { $0.hasSuffix("\n") ? Int32($0.dropLast()) : nil }
    }
    daily.scanNow()
    expect(wait { pid() != nil } && daily.scanning, "a daily scan starts")
    let first = pid() ?? 0
    daily.cancel()
    expect(!daily.scanning && first > 0 && wait(5) { kill(first, 0) != 0 }, "a daily scan that is cancelled stops")
    let calls = (try? String(contentsOf: folder.appendingPathComponent("calls"), encoding: .utf8)) ?? ""
    expect(calls.contains("--summary --no-notice"), "a scan that can show no notice says so to the script")
    expect(DailyScan.summaryArguments(mayNotify: true) == ["--summary"], "one that can show a notice does not")
    try? files.removeItem(at: pidFile)
    DailyScan.limit = 1
    daily.scanNow()
    expect(wait { pid() != nil }, "a second daily scan starts")
    let second = pid() ?? 0
    expect(wait(10) { !daily.scanning } && daily.problem != nil && second > 0 && wait(5) { kill(second, 0) != 0 },
           "a daily scan that takes too long is stopped and says so")

    failed.forEach { print("FAILED: \($0)") }
    if failed.isEmpty { print("app selftest ok") }
    return failed.isEmpty
}
