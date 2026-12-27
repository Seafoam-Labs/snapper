# snapper — screenshot tool for Aqueous

Standalone project at `~/Projects/snapper`, sibling of Aqueous, pearl and
libpearl. Presentation uses libpearl; capture talks directly to the compositor.

## Architecture

- **Direct capture**: snapper opens its own Wayland connection and uses
  ext-image-copy-capture + ext-image-capture-source (output, foreign-toplevel)
  + `aqueous_capture_color_v1` v2. No shell round-trip in the interactive
  select → capture → preview loop.
- **Engine**: lives in `src/engine/` (session/frame handling, color metadata,
  SDR conversion, PNG writers). Pearl's existing capture service keeps working
  untouched; converging it on snapper's engine is a follow-up.
- **Shell IPC** is only for: appearance subscription (settings socket),
  clipboard-history integration, notifications, and thin queries
  (`aqueousctl cursor --json` / `windows --json`) for cursor and active-window
  identity.
- **Presentation**: libpearl Style/widgets/icons, libpearl-i18n, appearance
  observer following the shell settings socket; gtk4-layer-shell for overlays
  (link order: layer-shell before GTK's Wayland dependency).

## Selection in logical coordinates

- Region selector works entirely in logical compositor-layout coordinates: one
  layer-shell overlay per output, one selection rectangle spanning them, size
  readout in logical pixels.
- At capture time the logical rect maps to each intersecting output's buffer
  pixels (scale + transform, rounding outwards) and frames are stitched in
  logical space for cross-monitor regions.
- Remember-last-region stores logical coordinates.
- Window modes resolve via the thin queries above and use the foreign-toplevel
  source directly.

## Keyboard-only and a11y (first-class, from phase 0)

- Selector launches with a live selection (last region or centered default) so
  no pointer is required; arrows move, Shift+arrows resize, Alt+arrows nudge
  by 1px, Tab cycles the active output, Enter captures, Esc cancels.
- Loupe and size readout render in keyboard mode too.
- Selection position/size announced through accessible live updates; every
  control carries an accessible name (libpearl `widgets.name`); preview image
  gets a descriptive label; focus order is audited.
- `reduced_motion` from the appearance snapshot is honored.
- Annotation inherits the requirement: keyboard-operable tools and canvas.
- Validation: keyboard-only end-to-end capture test plus AT-SPI/a11y audit,
  registered in `scripts/test-suites.json`.

## Scope

- Core options: delay, include cursor, default post-capture action, save
  directory + filename template, SDR quality, HDR keep toggle.
- Deferred explicitly: "include decorations" and "include transient windows"
  toggles and any compositor protocol work they need (phase 4).
- Clipboard is always SDR (Wayland clipboards carry no color metadata); HDR is
  a file-save feature.
- Window capture on HDR: scene sources render an SDR destination; HDR export
  of individual PQ windows is out of initial scope.

## Color pipeline

- SDR: PQ → linear (absolute) → scale by `1/sdr_white` from the metadata →
  BT.2020→sRGB matrix → highlight roll-off → sRGB encode. gamma22-described
  frames get the gamma22→sRGB LUT (as Pearl does).
- HDR: keep 10-bit PQ code values; export 16-bit PNG with cICP(9,16,0), mDCV
  from `mastering_display`, cLLI from `content_light` via libpng ≥ 1.6.45.
  libavif/libjxl are installed for later optional formats.
- Format selection uses `get_session_info` (v2) to know each offered format's
  encoding before choosing; 10-bit is preferred when HDR export is requested,
  falling back to 8-bit SDR.

## Session & packaging integration

- `session-runtime.sh`: `screenshot` → `snapper-shot -f -b -c`; `screenshot-region`
  → `snapper-shot -r -b -c`, with grabit kept as a fallback when snapper-shot is absent.
- New `snapper-shot` package; `aqueous-session` depends on snapper-shot (grabit stays as
  fallback); nix/fedora/gentoo references remain phase 4 follow-up work.
- App id `org.aqueous.Snapper`; settings live in
  `$XDG_CONFIG_HOME/snapper/config.json` (phase 1 decision).

## Phasing

| Phase | Content | Size |
|---|---|---|
| 0 | Repo scaffold (build.zig/zon, bindings pipeline, libpearl Style + appearance observer + GApplication), CLI, background fullscreen → copy/save + notification, keybind rewiring, Pearl output-id routing fix; keyboard/a11y conventions established | small |
| 1 | HDR/SDR engine (10-bit selection, tone map, 16-bit PNG writer) + preview window + core settings | core |
| 2 | Region selector in logical coords, keyboard + live announcements, cross-output stitching, window modes, remember-last-region | medium-large |
| 3 | Annotation editor (arrows/shapes/text/blur first; numbered steps/crop later), keyboard-operable | largest single piece |
| 4 | Deferred: decorations/transients toggles, share/upload; recording separate; optional Pearl engine convergence | deferred |

## Implementation status

Phases 0–3 are implemented; phase 4 items remain deferred. The task-level
breakdown and remaining items live in `docs/ROADMAP.md`.

- Engine (`src/engine/`): direct ext-image-copy-capture on a private Wayland
  connection; session color info (v2) per offered format; 8-bit SDR and 10-bit
  BT.2020/PQ selection; PQ→linear→BT.2020→sRGB tone mapping with knee/tanh
  highlight roll-off; gamma22→sRGB LUT; 16-bit PNG writer with
  cICP(9,16,0), mDCV and cLLI; atomic GIO file writes; clipboard via wl-copy;
  notifications via notify-send.
- Preview (`src/preview.zig`): libpearl card, downscaled SDR rendition,
  metadata line and HDR badge, filename template entry, Copy/Save/Save As/
  Annotate/Open With/Discard actions, keyboard shortcuts and accessible names.
- Settings (`src/settings.zig`, `src/settings_window.zig`): JSON config with
  default action, save directory, filename template, HDR keep toggle, cursor,
  delay, notifications and remember-region; libpearl settings window.
- Appearance (`src/appearance.zig`, `src/appearance_client.zig`): read-only
  settings-socket subscription updates palette, tokens, custom CSS and
  reduced-motion tokens; silent default-palette fallback without a shell.
- Region selector (`src/selector/`): one layer-shell overlay per output with
  frozen frames, selection in logical compositor coordinates spanning outputs,
  pointer and keyboard operation, loupe/readout, accessible live
  announcements, remembered regions and cross-output stitching with outward
  rounding and mixed-encoding SDR fallback.
- Window modes: `-a` resolves the focused window via `aqueousctl windows
  --json` and captures through the foreign-toplevel source (SDR). `-u` uses
  the logical pointer coordinates and output from `aqueousctl cursor --json`
  (Aqueous window-info v12) to hit-test windows; older compositors return a
  clear error.
- Annotation (`src/annotate/`): pen, line, arrow, rectangle, ellipse,
  highlighter, text and blur tools; undo/redo; pointer and keyboard operation;
  apply flattens to an 8-bit SDR rendition with a visible HDR note.
- Packaging and session wiring: snapper-shot PKGBUILD with layer-shell/libpng
  dependencies; Aqueous `session-runtime.sh` routes screenshot and
  screenshot-region to snapper-shot with grabit fallback.
- Validation: `zig build test`, protocol check, headless keyboard-only
  end-to-end test (`scripts/test-keyboard.py`) and private-bus AT-SPI audit
  (`scripts/a11y-audit.py`), all registered in `scripts/test-suites.json`.
  Headless validation covers the SDR/fallback paths; the phase 1 exit check on
  a live HDR output (G95NC) still needs a live-display pass.
