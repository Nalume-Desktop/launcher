# Launcher

Standalone fullscreen Wayland application launcher. It owns its process, overlay layer surface, UI/controller, worker and configuration; no shell process or zushell dependency is required.

Build with the workspace Zig 0.17 toolchain and native graphics development libraries:

```sh
zig build
zig build test
zig build run -- --help
zig-out/bin/launcher
```

`--help` and `-h` exit without connecting to a compositor. The GUI requires a Wayland compositor supporting layer-shell. Escape dismisses the launcher; successful application launches close it. Search, sidebar, application actions, pinned tiles, tile sizes, drag/drop, folders, groups and layout persistence retain the existing behavior.

Layout is stored at `$XDG_CONFIG_HOME/nalume/launcher/launcher.json`, falling back to `$HOME/.config/nalume/launcher/launcher.json`. Relative or empty XDG paths are ignored. On upgrade, the launcher imports its layout and font preferences once from the former `launcher/` directory. It keeps the original files and gives existing files in `nalume/launcher/` priority. Layout writes remain bounded, locked, atomic and protected against stale-source conflicts.

Sibling packages: `dvui`, `views`, `nalume-ui`, `system-icons`, `system-fonts`, `desktop-entry`, and `desktop-launch`. Native and testing dependencies use identical backend/native-types options throughout the graph. Tests include the original launcher model, catalog, storage, worker and DVUI interaction regressions, plus standalone XDG path tests.

The launcher uses `nalume_ui.fonts.Fonts` for asynchronous system-font discovery, immutable generations, and cluster fallback, backed by the GUI-free system-fonts service. Hooks attach before the layer is created; the loop polls font work, and each frame applies the shared body/mono aliases and type scale after theme installation. The Manager destroys its views before the font runtime is destroyed. Font preferences live in `fonts.json` alongside the layout. Shared font runtime regressions live in nalume-ui (`zig build test -Dbackend=testing -Dnative-types=true`).
