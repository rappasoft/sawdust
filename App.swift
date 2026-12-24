import SwiftUI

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

struct Message: Decodable {
    let item: Item?
    let groups: [Category]?
    let status, problem, log: String?
    let step, steps, done: Int?
    let disk: Disk?
    let ready, deleted, saved: Bool?
    let folders: [String]?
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
    @Published var status = ""
    @Published var progress = 0.0
    @Published var disk: Disk?
    @Published var result: String?
    @Published var problems: [String] = []
    @Published var folders: [String] = []
    @Published var logPath: String?
    @Published var busy = false
    @Published var scanning = false
    /// True on a first launch, when the project folders are only a guess and nothing is saved yet.
    @Published var askFolders = false
    private var asked = false
    private var process: Process?
    private var input: FileHandle?
    private var buffer = Data()
    private var removedCount = 0
    private var removedBytes = 0.0
    private var problemsBefore = 0

    func items(in title: String) -> [Item] { items.filter { $0.group == title } }
    func size(_ rows: [Item]) -> Double { rows.compactMap(\.size).reduce(0, +) }
    /// Snapshots have no known size, and "Zero KB" would read as nothing to gain.
    func label(_ rows: [Item]) -> String {
        rows.isEmpty || rows.contains { $0.size != nil } ? gb(size(rows)) : "size unknown"
    }
    func category(_ title: String) -> Category? { categories.first { $0.title == title } }
    var available: [Item] { items.filter(\.deletable) }
    var lockedItems: [Item] { items.filter { !$0.deletable } }
    var pickedItems: [Item] { items.filter { picked.contains($0.id) } }
    var shown: [Category] { categories.filter { category in items.contains { $0.group == category.title } } }
    var deleting: Bool { busy && !scanning }

    func scan() {
        process?.terminate()
        process = nil
        (items, picked, problems, buffer, result) = ([], [], [], Data(), nil)
        (busy, scanning, progress, status) = (true, true, 0, "Starting the scan...")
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
            if let item = message.item { items.append(item) }
            if let list = message.groups { categories = list }
            if let found = message.folders { folders = found }
            if message.saved == false && !asked { (asked, askFolders) = (true, true) }
            if let path = message.log { logPath = path }
            if let space = message.disk { disk = space }
            if let text = message.status { status = text }
            if let text = message.problem { problems.append(text) }
            if let step = message.step, let steps = message.steps { progress = Double(step - 1) / Double(steps) }
            if let id = message.done {
                if let item = items.first(where: { $0.id == id }) {
                    removedCount += 1
                    removedBytes += item.size ?? 0
                }
                items.removeAll { $0.id == id }
                picked.remove(id)
            }
            if message.ready == true {
                (busy, scanning, progress) = (false, false, 1)
                if message.deleted == true {
                    let skipped = problems.count - problemsBefore
                    result = "Removed \(count(removedCount)) (\(gb(removedBytes)))."
                        + (skipped > 0 ? " Skipped \(count(skipped)): see Problems." : "")
                        + " Free space may not rise until you empty the Trash and remove the local snapshots."
                    status = "Done."
                    picked = []
                } else {
                    status = "Scan finished. Nothing is removed until you confirm."
                }
            }
        }
    }

    func delete() {
        guard let json = try? JSONEncoder().encode(Array(picked)) else { return }
        (busy, status, result) = (true, "Checking each item again, then removing it...", nil)
        (removedCount, removedBytes, problemsBefore) = (0, 0, problems.count)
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

struct Tile: View {
    let title, value, detail: String
    let color: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title.bold()).monospacedDigit().foregroundStyle(color)
            Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .frame(maxWidth: .infinity, minHeight: 78, alignment: .topLeading)
        .padding(12)
        .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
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

struct OverviewView: View {
    @ObservedObject var scanner: Scanner
    @Binding var selection: String?

    var body: some View {
        let canGo = scanner.size(scanner.available)
        let locked = scanner.size(scanner.lockedItems)
        let largest = max(1, scanner.shown.map { scanner.size(scanner.items(in: $0.title)) }.max() ?? 1)
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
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
                         detail: "\(count(scanner.available.count)) you can tick", color: .green)
                    Tile(title: "Locked right now", value: gb(locked),
                         detail: "In use, holding unsaved work, or needed by something else. Each row says why.",
                         color: .orange)
                    Tile(title: "Selected", value: gb(scanner.size(scanner.pickedItems)),
                         detail: "\(count(scanner.picked.count)) ticked", color: .accentColor)
                }
                if scanner.scanning {
                    Text("Still scanning. These numbers grow as each step finishes.").foregroundStyle(.secondary)
                }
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
                Text("Sizes can overlap between categories, and snapshot size is unknown until they are removed.")
                    .font(.caption).foregroundStyle(.secondary)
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
                Text("\(scanner.label(open)) can be removed in \(count(open.count)).")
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
    @State private var understood = false

    var body: some View {
        let gone = scanner.pickedItems.filter(\.forGood)
        let trash = scanner.pickedItems.filter { !$0.forGood }
        VStack(alignment: .leading, spacing: 12) {
            Text("Remove \(count(scanner.picked.count))?").font(.title2.bold())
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
            if gone.contains(where: { $0.group == "Time Machine local snapshots" }) {
                Label("Local snapshots are this Mac's local Time Machine history, and the only way to get back "
                      + "anything deleted for good. They are removed last.",
                      systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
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
    @StateObject private var scanner = Scanner()
    @State private var selection: String? = "Overview"
    @State private var confirming = false

    var body: some View {
        VStack(spacing: 0) {
            NavigationSplitView {
                List(selection: $selection) {
                    Label("Overview", systemImage: "chart.bar.fill").tag("Overview" as String?)
                    Section("What was found") {
                        ForEach(scanner.shown) { category in
                            HStack {
                                Text(category.title).lineLimit(1)
                                Spacer()
                                Text(scanner.label(scanner.items(in: category.title)))
                                    .foregroundStyle(.secondary).monospacedDigit()
                            }.tag(category.title as String?)
                        }
                    }
                    if !scanner.problems.isEmpty {
                        Label("Problems (\(scanner.problems.count))", systemImage: "exclamationmark.triangle.fill")
                            .tag("Problems" as String?)
                    }
                }
                .navigationSplitViewColumnWidth(min: 260, ideal: 300)
            } detail: {
                if selection == "Problems" {
                    List(scanner.problems, id: \.self) { Text($0).textSelection(.enabled) }
                } else if let title = selection, let category = scanner.category(title) {
                    CategoryView(scanner: scanner, category: category).id(title)
                } else {
                    OverviewView(scanner: scanner, selection: $selection)
                }
            }
            .toolbar {
                ToolbarItemGroup {
                    // stopping the script in the middle of a delete could leave an item half removed
                    Button("Project Folders...") { scanner.chooseFolders() }.disabled(scanner.deleting)
                    Button("Rescan") { scanner.scan() }.disabled(scanner.deleting)
                }
            }
            Divider()
            HStack(spacing: 12) {
                if scanner.busy {
                    ProgressView(value: scanner.scanning ? scanner.progress : nil).frame(width: 120)
                }
                Text(scanner.status).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                Text("\(scanner.picked.count) selected, \(scanner.label(scanner.pickedItems))")
                Button("Clear") { scanner.picked = [] }.disabled(scanner.picked.isEmpty || scanner.deleting)
                Button("Remove Selected...", role: .destructive) { confirming = true }
                    .disabled(scanner.picked.isEmpty || scanner.busy)
                    .help(scanner.scanning ? "Available when the scan finishes" : "Shows everything ticked and asks before removing it")
            }.padding(12)
        }
        .frame(minWidth: 1000, minHeight: 620)
        .onAppear { scanner.scan() }
        .sheet(isPresented: $confirming) { ConfirmView(scanner: scanner, isPresented: $confirming) }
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

@main struct SawdustApp: App {
    var body: some Scene {
        Window(appName, id: "main") { ContentView() }
    }
}
