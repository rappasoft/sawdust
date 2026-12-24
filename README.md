<p align="center"><img src="docs/icon.png" width="128" height="128" alt="Sawdust icon: a brush sweeping up wood dust"></p>
<h1 align="center">Sawdust</h1>
<p align="center">Sweep up what AI coding tools leave on your Mac.</p>

![The overview: free space, what can be removed, what is locked, and a bar per category](docs/overview.jpg)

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
another copy links to, or files that exist only in that copy.

Every rule is checked twice: once to decide whether you may tick the row, and again right before it is
removed. A check that cannot run locks the row.

![The review before anything is removed: what is deleted for good, what goes to the Trash](docs/review.jpg)

Before anything happens you see every item by name, split into what is deleted for good and what goes to
the Trash. Items deleted for good need a separate tick, and pressing Return cancels.

Everything removed is written to `~/Library/Logs/sawdust.log`, with where it went.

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
cd sawdust && ./build.sh
```

```bash
open Sawdust.app
```

On first launch it asks where your projects are. macOS may also ask whether Sawdust can read some folders;
without that it cannot see what is in them.

Built and tested on one Mac running macOS 27.2 with Xcode 27.3. The app declares macOS 14 as its minimum,
but earlier versions have not been tested.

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

## How it is put together

- `sawdust`: the scanner and every rule, in Python. The app runs this file and talks to it in JSON lines.
- `App.swift`: the window, in SwiftUI.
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
- Sizes can overlap between categories, and the size of local snapshots is unknown until they are removed.
- Deleting simulators, databases and snapshots cannot be undone. The Trash can.

## Contributing

Issues and pull requests are welcome. New rules need a case in `--selftest`, and a rule should lock a row
whenever it cannot be sure.

Sawdust is not affiliated with Anthropic, OpenAI or any other tool named here.

## License

MIT. See [LICENSE](LICENSE).
