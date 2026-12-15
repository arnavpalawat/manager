# Manager

A native, ultra-light macOS terminal workspace: a file explorer on the left, tiled
terminals and a git status tile on the right, and a live summary of what each
terminal is doing.

Built with Swift + AppKit (no WebView) to keep CPU, GPU and memory use minimal.

## Build & run

```sh
make test     # unit tests (ManagerKit)
make run      # release build, bundle build/Manager.app, open it
```

Requires macOS 14+ and Xcode (Swift 6 toolchain).

## Layout

- `Sources/ManagerKit` — pure logic (layout tree, parsers, summary rules, stores); unit-tested.
- `Sources/Manager` — AppKit app shell.
