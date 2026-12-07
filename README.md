# Mac Clean

This repository contains two native macOS apps. **Mac Clean** explores disk usage and helps you review cleanup candidates. **Clip History** is a menu-bar clipboard manager with a searchable history and customizable shortcuts.

## Build from source

Use an Apple silicon Mac with macOS 13 or later and Xcode 26 or later. Both apps use Swift Package Manager and macOS system frameworks.

```sh
./scripts/build-app.sh
open '.build/Mac Clean.app'

./scripts/build-clipboard-app.sh
open '.build/Clip History.app'
```

The build scripts sign the apps ad hoc for local use. To make a local Mac Clean installer, run `./scripts/package-app.sh`. It writes a DMG under `.build/releases/`.

## Mac Clean

- **Overview and Folder Explorer** show storage usage, large folders, and individual files. Scans are read-only.
- **Repositories** finds independent Git checkouts with a shared origin.
- **Review Cleanup** shows eligible caches and generated build output before you choose what to move to Trash.
- **Containers** reviews local Docker Desktop, Colima, and Podman storage. Supported prune actions are confirmed before execution.
- **Storage Advisor** flags large or older files and can verify a copy to a mounted network share before you decide whether to move the original to Trash.

## Clip History

Open the Clip History menu from the menu bar, or use these default shortcuts.

| Action | Shortcut |
| --- | --- |
| Open quick History | Control + V |
| Open Pinned | Control + Option + V |
| Open Clipboard Explorer | Control + Option + E |
| Pin or unpin the selected clip | Command + P |

Use the **Explorer** button in quick History to browse the full collection. Search by text, file path, or source app. Source attribution uses the clipboard marker when available and otherwise estimates from the frontmost app. When a source is known, Explorer shows its name and uses its app icon when available.

**Settings** lets you change shortcuts, choose an appearance, enable launch at login, and set how long unused clips are kept. **System** follows macOS light or dark mode. Liquid Glass is available on macOS 26 and later.

Clip History stores clips locally in `~/Library/Application Support/ClipHistory/history.sqlite`. It observes ignored apps and concealed pasteboard items. Automatic pasting requires macOS Accessibility permission.

## Tests

```sh
swift test
```

Some clipboard tests use temporary macOS pasteboards and require access to the pasteboard service. The Docker integration test runs only when it can reach a local Docker engine.

## Optional video bundle inventory

The Python helper inventories project-local video output for archival review. Give it the Git project directory containing the `output` and `output-regen` folders.

```sh
python3 scripts/video-retention.py --root /path/to/video-project
```

## License

Licensed under the [GNU General Public License v3.0 only](LICENSE) (GPL-3.0-only). Copyright © 2026 hrirkslab.
