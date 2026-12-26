<p align="center"><img src="docs/icon.png" width="128" height="128" alt="Sawdust icon: a brush sweeping up wood dust"></p>
<h1 align="center">Sawdust</h1>
<p align="center">Sweep up what AI coding tools leave on your Mac.</p>

![The overview: free space, what can be removed with a button to review it, what is locked, the daily scan switch, and a bar per category](docs/overview.jpg)

AI coding tools build things for you and leave a lot behind: copies of your projects, simulators, dependency
folders, test databases, caches and chat files. It adds up to tens or hundreds of gigabytes, spread over
places you rarely look.

Sawdust finds those leftovers, shows how much space each one takes, and removes only what you tick. It is
a small Mac app with a command line version. Before it removes anything, it checks whether the item holds
unsaved work or whether something else still depends on it.

Screenshots here show made-up data.

## What it finds

| Leftover | Where | How it is removed |
|---|---|---|
| Caches and logs of Claude, Codex and build tools (Gradle, npm, CocoaPods, Yarn, Xcode) | `~/Library/Caches`, `~/.gradle`, `~/.npm` and others | Deleted for good |
| Codex chat folders, generated files, old chat transcripts | `~/Documents/Codex`, `~/.codex`, `~/.claude` | Trash |
| Temporary project copies | `/private/tmp`, `~/.codex/tmp` | Trash |
| `node_modules`, `vendor`, `Pods` and build folders | your project folders | Trash |
| The same project cloned in several places | your project folders, chat folders, temp folders | Trash |
| Extra git worktrees | anywhere your projects point | Trash |
| iOS simulators | Xcode | Deleted for good |
| Android emulators | `~/.android/avd` | Trash |
| MySQL databases whose names look like test copies | local MySQL on port 3306 | Deleted for good |
| Time Machine local snapshots | this Mac | Deleted for good |

It also lists things it never removes, such as recent transcripts and simulator runtimes, so you can see
where the space is.

## What keeps it from breaking things

![A category page: rows that can be ticked, locked rows with their reason, and a warning](docs/category.jpg)

Nothing is removed until you tick it and confirm. A row is **locked**, with the reason shown, when:

- a program has files open in it, or it changed in the last two hours
- it holds git work that exists nowhere else: uncommitted changes, unpushed commits, stashes, or commits
  on no branch
- it holds signing keys, databases or uploads that git ignores and no other copy of the project has
- another checkout is built on it, or it would be deleted for good while a project still links into it

A row gets a **warning** when removing it affects something else, for example a `node_modules` folder that
another copy links to, or files that exist only in that copy. Folders of other AI tools, databases that only
their name marks as test copies, and local snapshots always carry one.

Every rule is checked twice: once to decide whether you may tick the row, and again right before it is
removed. A check that cannot run locks the row.

**Review and Remove** on the overview ticks every leftover that has no warning and opens the review. Rows
with a warning and copies of your own projects are left for you to tick.

![The review before anything is removed: what is deleted for good, what goes to the Trash](docs/review.jpg)

Before anything happens you see the total and every item by name, split into what is deleted for good and
what goes to the Trash. Items deleted for good need a separate tick, and pressing Return cancels.

Everything removed is written to `~/Library/Logs/sawdust.log`, with where it went.

## Daily scan

Turn on **Scan every day** in the window and Sawdust stays in the menu bar, with a login item so it is there
after you log in. Once a day it looks again and shows how much it found. It speaks up when leftovers have
piled up since you last saw the number, or when the disk is nearly full. A nearly full disk is mentioned at
most once a week.

The daily scan only looks. It removes nothing: you still open the window, tick and confirm. It is off until
you turn it on, and turning it off removes the login item.

The number it shows counts each folder once and leaves out your real projects and anything Sawdust never
removes. The window shows the same number at the top.

This part is new. The scan, the history and the wording are covered by `--selftest`. Starting in the
background from a login item, reopening the window and one full daily scan were run on a test build. On
the Mac this was built on, a menu bar manager was running, and macOS only gave the item a place in the menu
bar once Sawdust ran from `/Applications`. The item's menu, a real login and the notification are still
untested.

## Install

You build it yourself. There is no signed download yet.

You need Xcode or its command line tools, for the `python3` and `swiftc` it uses:

```bash
xcode-select --install
```

```bash
git clone https://github.com/rappasoft/sawdust.git
```

```bash
cd sawdust && OUT=/Applications ./build.sh
```

```bash
open /Applications/Sawdust.app
```

`OUT=/Applications` builds the app into your Applications folder; plain `./build.sh` builds it next to the
script. Run it from Applications if you use the daily scan: see Limits.

On first launch it asks where your projects are. macOS may also ask whether Sawdust can read some folders;
without that it cannot see what is in them. A scan waits a minute for your answer, then goes on without
that folder, lists it under Problems and treats its totals as incomplete. Scan again once you have answered.

Built and tested on one Mac running macOS 27.2 with Xcode 27.3. It is compiled for macOS 14 and later, but
has not been run on anything earlier than that Mac's version.

## Command line

The scanner is one Python file with no dependencies.

```bash
./sawdust --list
```

```bash
./sawdust
```

```bash
./sawdust --set-folders ~/code ~/work
```

`--list` only looks. Without it, Sawdust lists what it found and asks which numbers to remove; you type
`delete` to go ahead.

A scan ends when the terminal or app that started it goes away, so one started in the background does not
outlive its shell.

```bash
./sawdust --summary
```

`--summary` is what the daily scan runs: one scan, printed as numbers in JSON, with nothing removed.
`--status` prints the last numbers without scanning.

## How it is put together

- `sawdust`: the scanner and every rule, in Python. The app runs this file and talks to it in JSON lines.
- `App.swift`: the window and the menu bar item, in SwiftUI and AppKit.
- `icon.swift` and `make-icon.sh`: draw the icon in code.
- `build.sh`: builds `Sawdust.app`.

Run the rules against throwaway folders and git projects in a temporary directory:

```bash
./sawdust --selftest
```

## Limits

- It knows the tools listed above. Leftovers of other tools are not found.
- It only sees links inside the folders it looks at, so tell it where all your projects are. Folders it
  could not read are listed under Problems.
- Category sizes can overlap; the totals at the top count each folder once. "Selected" adds up the rows
  you ticked as listed, so a folder ticked together with something inside it counts twice. The line shown
  after a removal counts each folder once. The size of local snapshots is unknown until they are removed.
- The daily scan runs while Sawdust is in the menu bar. If you quit it there, it starts again at the next
  login.
- A menu bar manager can hide the menu bar item when Sawdust runs from a folder other than `/Applications`.
  This was seen with one manager: the same app got its place in the menu bar once it ran from there.
- Deleting simulators, databases and snapshots cannot be undone. The Trash can.

## Contributing

Issues and pull requests are welcome. New rules need a case in `--selftest`, and a rule should lock a row
whenever it cannot be sure.

Sawdust is not affiliated with Anthropic, OpenAI or any other tool named here.

## License

MIT. See [LICENSE](LICENSE).
