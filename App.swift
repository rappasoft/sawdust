import SwiftUI
import UserNotifications

let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Sawdust"
let scriptName = "sawdust"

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

/// The script's own totals: each folder counted once, real projects left out. The menu bar shows the same.
struct Summary: Decodable { let found, removable: Double }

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
    let freed: Double?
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
    /// Called when a scan in the window finishes, so the menu bar can show the new numbers.
    var onFinished: (() -> Void)?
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
    func category(_ title: String) -> Category? { categories.first { $0.title == title } }
    var available: [Item] { items.filter(\.deletable) }
    /// Rows the Review and Remove button leaves alone because they carry a warning.
    var warnedUnticked: [Item] { available.filter { !$0.caution.isEmpty && !picked.contains($0.id) } }
    var lockedItems: [Item] { items.filter { !$0.deletable } }
    var pickedItems: [Item] { items.filter { picked.contains($0.id) } }
    var shown: [Category] { categories.filter { category in items.contains { $0.group == category.title } } }
    var deleting: Bool { busy && !scanning }

    func scan() {
        process?.terminate()
        process = nil
        (items, picked, bulk, problems, buffer, result, summary) = ([], [], [], [], Data(), nil, nil)
        (busy, scanning, progress, status, lastMessage) = (true, true, 0, "Starting the scan...", Date())
        guard let script = Bundle.main.path(forResource: scriptName, ofType: nil) else {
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
        (busy, scanning, status) = (false, false, "The scanner stopped. Press Rescan.")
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
                    onFinished?()
                }
            }
        }
    }

    func delete() {
        guard let json = try? JSONEncoder().encode(Array(picked)) else { return }
        (busy, status, result) = (true, "Checking each item again, then removing it...", nil)
        problemsBefore = problems.count
        input?.write(json + Data([10]))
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
        guard !paths.isEmpty, let script = Bundle.main.path(forResource: scriptName, ofType: nil) else {
            return false
        }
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
    private let testing = ProcessInfo.processInfo.environment["SAWDUST_AGENTS"] != nil

    /// The login item: a launchd file that starts the app in the menu bar. It exists exactly while the
    /// switch is on. SAWDUST_AGENTS points it somewhere else for tests.
    private var agentFile: URL {
        let folder = ProcessInfo.processInfo.environment["SAWDUST_AGENTS"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents")
        return folder.appendingPathComponent("\(Bundle.main.bundleIdentifier ?? "local.sawdust").daily.plist")
    }

    init() {
        enabled = FileManager.default.fileExists(atPath: agentFile.path)
    }

    func start() {
        guard enabled else { return }
        writeAgent()  // the app may have moved since the switch was turned on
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
        run(["--summary"], lowPriority: true) { [weak self] status in
            guard let self else { return }
            self.scanning = false
            if let status { self.status = status }
            if let text = status?.notice, !self.testing {
                let content = UNMutableNotificationContent()
                content.title = appName
                content.body = text
                UNUserNotificationCenter.current().add(
                    UNNotificationRequest(identifier: "leftovers", content: content, trigger: nil))
            }
            self.onChange?()
        }
    }

    private func run(_ arguments: [String], lowPriority: Bool = false, then: @escaping (Status?) -> Void) {
        guard let script = Bundle.main.path(forResource: scriptName, ofType: nil) else { return then(nil) }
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
        } catch {
            then(nil)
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
    /// Ticks what can go without a warning and opens the review sheet.
    let review: () -> Void

    var body: some View {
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
                         detail: "\(count(scanner.available.count)) you can tick", color: .green) {
                        Button("Review and Remove...", action: review)
                            .disabled(scanner.bulk.isEmpty || scanner.busy || daily.scanning)
                            .help(scanner.scanning || daily.scanning ? "Available when the scan finishes"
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
                                Text("\(scanner.label(open)) can go").foregroundStyle(.green)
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
                    Text("\(scanner.label(open)) can be removed in \(count(open.count)).")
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
    @Binding var isPresented: Bool
    /// How many rows with a warning the Review and Remove button left unticked. 0 when the user ticked by hand.
    var leftOut = 0
    @State private var understood = false

    var body: some View {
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
                Button("") { isPresented = false }.keyboardShortcut(.cancelAction)
                    .frame(width: 0, height: 0).opacity(0).accessibilityHidden(true)
                Button("Cancel") { isPresented = false }.keyboardShortcut(.defaultAction)
                Button("Remove \(count(scanner.picked.count))", role: .destructive) {
                    isPresented = false
                    scanner.delete()
                }.disabled(!gone.isEmpty && !understood)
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
    @State private var confirming = false
    @State private var leftOut = 0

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
                    OverviewView(scanner: scanner, daily: daily, selection: $selection) {
                        scanner.picked.formUnion(scanner.bulk)
                        leftOut = scanner.warnedUnticked.count
                        confirming = true
                    }
                }
            }
            .toolbar {
                ToolbarItemGroup {
                    // stopping the script in the middle of a removal could leave an item half removed, and two
                    // scans at once would each see the other's open files as "in use"
                    Button("Project Folders...") { scanner.chooseFolders() }
                        .disabled(scanner.busy || daily.scanning)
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
                    .disabled(scanner.busy || daily.scanning)
                    .help(daily.scanning ? "The daily scan is running. Rescan when it finishes." : "Look again")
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
                Button("Remove Selected...", role: .destructive) { (leftOut, confirming) = (0, true) }
                    .disabled(scanner.picked.isEmpty || scanner.busy || daily.scanning)
                    .help(scanner.scanning || daily.scanning ? "Available when the scan finishes"
                          : "Shows everything ticked and asks before removing it")
            }.padding(12)
        }
        .frame(minWidth: 1000, minHeight: 620)
        .sheet(isPresented: $confirming) {
            ConfirmView(scanner: scanner, isPresented: $confirming, leftOut: leftOut)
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
        daily.isBusy = { [weak self] in self?.scanner.busy ?? false }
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
        } else if windowWasClosed && !scanner.busy && !daily.scanning {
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
        if scanner.busy { NSSound.beep() } else { daily.scanNow() }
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
