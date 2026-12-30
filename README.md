# snapper

Screenshot tool for the Aqueous desktop: direct capture through
ext-image-copy-capture and `aqueous_capture_color_v1`, presentation through
[libpearl](../libpearl).

Implemented today:

- **Direct capture** of an output or a foreign toplevel on snapper's own
  Wayland connection, with per-format color-session info and 10-bit
  BT.2020/PQ selection when HDR export is requested.
- **Color pipeline**: PQ → linear → `1/sdr_white` scaling → BT.2020→sRGB →
  knee/tanh highlight roll-off → sRGB; gamma22→sRGB LUT; 16-bit PNG export
  with cICP(9,16,0), mDCV and cLLI chunks. Clipboard is always SDR.
- **Region selector** in logical compositor coordinates across outputs:
  layer-shell overlays with frozen frames, dimming, pointer handles,
  crosshair/loupe, keyboard move/resize/nudge/Tab/Enter/Esc, accessible live
  readout announcements, remember-last-region and cross-output stitching.
- **Window modes**: `-a` active window; `-u` window under cursor using
  logical pointer coordinates from `aqueousctl cursor --json` (Aqueous
  window-info v12).
- **Preview window** (libpearl): downscaled SDR preview, metadata and HDR
  badge, filename template, Copy/Save/Save As/Annotate/Open With/Discard,
  keyboard shortcuts and accessible names.
- **Annotation editor**: pen, line, arrow, rectangle, ellipse, highlighter,
  text and blur; undo/redo; pointer and keyboard operation; applying flattens
  to SDR with an HDR warning.
- **Settings** window and `$XDG_CONFIG_HOME/snapper/config.json`: default
  action, save folder, filename template, HDR keep toggle, include cursor,
  delay, notifications and remember-region.
- **Appearance subscription** from the shell settings socket, with palette,
  tokens, custom CSS and reduced-motion updates and a silent fallback.
- **Packaging/session wiring**: `snapper-shot` package recipe; Aqueous
  `session-runtime.sh` uses `snapper-shot -f -b -c` and `snapper-shot -r -b -c` with a
  grabit fallback.

Phase 4 items (decorations/transients toggles, share/upload, engine
convergence, nix/fedora packaging follow-through) are deferred; see
`docs/PLAN.md` and `docs/ROADMAP.md`.

## Build

Requires Zig 0.17.1, GTK 4 (≥ 4.22.5), gtk4-layer-shell (≥ 1.3.0), libpng
(≥ 1.6.45), and a sibling `libpearl` checkout at `../libpearl`. The build checks
the minimum layer-shell and libpng versions through `pkg-config`. Pass
`-Dsystem-core=true` to link the installed `libpearl-1` core instead of
building it in-tree (package recipes resolve `../libpearl` to
`/usr/share/zig/libpearl`, overridable with `LIBPEARL_PREFIX`).

```sh
zig build          # build zig-out/bin/snapper-shot
zig build test     # unit tests (no display required)
zig build check-protocols   # diff vendored XMLs against sibling/system copies
```

## Usage

```sh
snapper-shot -f -b -c                # capture the focused output and copy it
snapper-shot -f -b -o                # save to ~/Pictures/Screenshots
snapper-shot -f -b -o /tmp/shot.png  # save to an explicit path
snapper-shot -f -w                   # fullscreen capture with preview window
snapper-shot -f -w --hdr             # request 16-bit HDR export (falls back to SDR)
snapper-shot -r -b -c                # keyboard/pointer region capture
snapper-shot -a -b -o                # capture the focused window
snapper-shot --settings              # open the settings window
```

With no action flags, `snapper-shot` copies (the previous
`aqueous-shell-action screenshot` behavior). `-o` without a value saves to the
configured Screenshots folder; `-w`/`--nonotify` suppresses notifications;
`--print-path` prints the saved path for scripts; `-n/--delay` waits before
capturing. When `-f` has no `OUTPUT`, the focused window's output is captured,
falling back to the output under the pointer and then the first output. In
region mode arrows move, Shift+arrows resize, Alt+arrows nudge
1 px, Tab cycles the active output, Enter captures and Esc cancels. In the
preview, Ctrl+C copies, Ctrl+S saves, Ctrl+Shift+S saves as, Ctrl+E annotates,
Enter saves and Esc closes.

## Architecture

- `src/engine/` — private-Wayland capture session, format/encoding selection,
  SDR tone mapping, HDR 16-bit conversion, PNG and PNG16 writers.
- `src/shot.zig` — captured SDR rendition + optional HDR destination and
  metadata description.
- `src/settings.zig`, `src/settings_window.zig` — config JSON and settings UI.
- `src/appearance.zig`, `src/appearance_client.zig` — libpearl style bootstrap
  and read-only shell appearance subscription.
- `src/selector/` — logical-coordinate geometry (pure), output enumeration and
  layer-shell overlay UI.
- `src/annotate/` — pure annotation model, Cairo/Pango rasterizer/editor UI.
- `src/preview.zig` — preview window and post-capture actions.
- `src/shell_query.zig` — thin `aqueousctl windows/cursor --json` queries.
- `src/clipboard.zig`, `src/notify.zig`, `src/files.zig` — `wl-copy`,
  `notify-send`, default save location and atomic GIO writes.

## Testing

```sh
zig build test                         # pure unit tests (no display)
python3 scripts/test-keyboard.py       # headless keyboard-only E2E
python3 scripts/a11y-audit.py          # headless AT-SPI audit
```

The Python harnesses launch a private headless Aqueous compositor with an
isolated runtime/config/home directory, and the a11y audit starts its own
private accessibility bus; they never touch the host session. Both suites are
registered in `scripts/test-suites.json`.

## CI/CD

- `.github/workflows/ci.yml` runs on pull requests and manual dispatch. In an
  Arch Linux container it checks out sibling `libpearl` and `Aqueous`
  repositories, builds and unit-tests snapper, verifies vendored protocols, and
  runs the private headless keyboard and a11y suites against a headless Aqueous
  build. The patched wlroots build is cached by Aqueous revision. Optional
  `aqueous_ref` / `libpearl_ref` inputs select dependency revisions.
- `.github/workflows/release.yml` runs on `v*` tags or manual dispatch. It
  runs the CI workflow with `ReleaseSafe`, builds the versioned binary, verifies
  it, packages `snapper-<version>-linux-x86_64.tar.gz` with `SHA256SUMS.txt`,
  and publishes them to the GitHub Release.

## Conventions

- Implementation in Zig; Python only for test harnesses.
- Register every test target in `scripts/test-suites.json`.
- Do not commit `.pot` changes on feature branches; translation templates are
  regenerated on main.
