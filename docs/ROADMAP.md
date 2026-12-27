# snapper roadmap

Phases 0–3 are implemented (see `docs/PLAN.md`, "Implementation status"). This
document keeps the task-level breakdown; unchecked items are phase 4
follow-ups and live-HDR output verification.

## Status snapshot

- Phases 0–3: implemented and covered by `zig build test`, the headless
  keyboard-only end-to-end test and the private-bus AT-SPI audit. Window-under-
  cursor uses `aqueousctl cursor --json` pointer position (Aqueous window-info
  v12).
- Remaining: the phase 1 exit gate on a real HDR output still needs a live
  display pass; phase 4 items are deferred.

Conventions that apply to every phase: Zig implementation only; add tests and
register new targets in `scripts/test-suites.json`; keyboard operation and
accessible names are required for every new UI surface; no `.pot` changes on
feature branches (translation templates are regenerated on main).

---

## Phase 1 — HDR/SDR engine, preview window, core settings

### 1.1 10-bit capture and per-format encoding

- [x] Extend `image.Format` with `xrgb2101010`, `argb2101010`, `xbgr2101010`,
  `abgr2101010` (SHM fourcc values `0x30335258`, `0x30335241`, `0x30334258`,
  `0x30334241`). Decode: 10-bit channel extraction (R low for `*bgr*`, high for
  `*rgb*` on little-endian words — mirror `pixels_copy` in grabit's
  `pixels.c` for reference: R = word & 1023 for BGR30, R = word >> 20 & 1023 for
  RGB30 with the byte layout of the SHM word).
- [x] After session `done`, call `CaptureColorManagerV1.getSessionInfo(session)`
  (v2) and parse `aqueous_capture_color_session_v1` `format` events
  (`format`, `primaries`, `transfer_function`, `reference_white`, `sdr_white`)
  until `done`. Keep the map `format → expected encoding` on `State`.
  Destroy the session-info object with the session.
- [x] Extend `Options` with `prefer_hdr: bool`. Selection policy:
  - `prefer_hdr == false` → current 8-bit SDR-first behavior (Aqueous offers
    `XRGB8888` first on HDR outputs; that is the SDR conversion).
  - `prefer_hdr == true` → choose a 10-bit format whose session encoding is
    `bt2020` + `pq` (or the output description says PQ when session info is
    missing); fall back to 8-bit and report the fallback (log + notification).
  - If only 10-bit is offered and `prefer_hdr == false`, keep a clear
    `UnsupportedFormat` error rather than guessing.
- [x] Extend `Capture`/`image.Encoding.Described` with optional
  `mastering_display` (red/green/blue/white xy, min/max luminance) and
  `content_light` (max_cll, max_fall) from the per-frame
  `get_frame_info` events; keep the `unavailable` path intact.
- Tests: format table and selection precedence (8-bit/SDR vs 10-bit/PQ),
  10-bit decode against hand-computed words, session-info parsing helper.

### 1.2 Color pipeline (SDR tone mapping and HDR passthrough)

- [x] Move color math into a dedicated `src/engine/color.zig`:
  - PQ EOTF (ST 2084) with a 1024-entry LUT indexed by 10-bit code, returning
    absolute cd/m² (same formula as `screencopy_sdr_conversion_init` in
    Aqueous patch 0014 and grabit's `tonemap.c`).
  - HLG: reject with `UnsupportedTransfer` for now (Aqueous HDR10 emits PQ;
    HLG outputs are not advertised).
  - Transfer handling for SDR: `gamma22` → existing gamma22→sRGB LUT; `srgb` →
    identity; `linear` (scRGB/Wine): scale and encode sRGB.
  - BT.2020→sRGB matrix (absolute colorimetric, D65) using the constants in
    Pearl's `capture` conversion or `tonemap.c`:
    `[[1.660491,-0.587641,-0.072850],[-0.124550,1.132900,-0.008349],
    [-0.018151,-0.100579,1.118730]]`.
  - Relative scale: `nits / sdr_white` where `sdr_white` comes from the frame
    metadata (0.0001 cd/m² units → divide by 10000). Default 203 cd/m² when
    metadata has 0.
  - Highlight roll-off: pick one policy and document it; recommend a knee at
    0.8 with `tanh` compression (grabit's `knee`/`roll_off`) rather than a hard
    clip because Aqueous Auto HDR pushes SDR content above diffuse white.
  - sRGB OETF encode to 8-bit (4096-entry LUT like a grabit/Pearl reference).
- [x] Policies:
  - HDR export: decode-less passthrough of 10-bit BT.2020/PQ code values.
  - SDR export from 10-bit PQ: PQ EOTF → /sdr_white → matrix → roll-off →
    sRGB. This matches what the compositor's 8-bit path does except for the
    roll-off; verify against the compositor's path on a known test image and
    record the expected deltas in a test comment.
- Tests: PQ LUT known codes (e.g. 10-bit 520 ≈ 100 cd/m²), monotonicity, white
  point round trip (code for sdr_white → 255), matrix identity on neutral gray,
  gamma22 LUT unchanged.

### 1.3 HDR export (16-bit PNG with cICP/mDCV/cLLI)

- [x] Add `libpng` link to `build.zig` (`linkSystemLibrary("libpng", .{ .use_pkg_config = .yes })`;
  system has 1.6.59, needs ≥ 1.6.45 for `png_set_cICP`).
- [x] New `src/engine/png16.zig` using `@cImport({ @cInclude("png.h"); })`:
  - classic write API with `png_set_error_fn` + `setjmp` error path returning
    `error.PngEncodeFailed`; write to memory (`png_set_write_fn` into an
    `ArrayList(u8)`) so `files.writeFile` keeps atomic GIO replacement.
  - `png_set_IHDR(..., 16, PNG_COLOR_TYPE_RGB, ...)`;
    `png_set_cICP(png, 9, 16, 0)` (BT.2020 primaries, PQ transfer, RGB matrix)
    when encoding is BT.2020/PQ; `png_set_mDCV(...)` from `mastering_display`
    when present; `png_set_cLLI(...)` from `content_light` when present.
    Use `png_set_cHRM` fallback only if needed (cICP carries the colorimetry).
  - 10-bit → 16-bit expansion: replicate high bits
    (`v16 = (v10 << 6) | (v10 >> 4)`) so 0→0 and 1023→65535 exactly; document
    the choice.
- [x] CLI/settings gate: `--hdr` (or `keep_hdr` setting) requests 10-bit/HDR.
  If the frame is 8-bit or metadata is unavailable, fall back to the SDR PNG
  path and surface a notification/log instead of failing the capture. Edited,
  annotated, or rounded outputs always stay 8-bit (documented).
- Tests: chunk walker in Zig verifying signature, IHDR 16-bit RGB, presence
  and payload of `cICP` (bytes `9,16,0,0` little-endian per PNG spec), `mDCV`,
  `cLLI`; compare against a reference PNG produced by grabit's HDR path if one
  is available on the test machine.

### 1.4 Preview window (libpearl)

- [x] Switch `main.zig` from `gio.Application` to `gtk.Application` for window
  support (keep id `org.aqueous.Snapper`, `handles_command_line`; connect
  `command-line` and `activate` as today, `activate` opens the normal capture
  flow). Keep `-b/--background` as the headless path used by keybinds.
- [x] New `src/preview/` with a libpearl-styled window:
  - large preview (GtkPicture/GdkTexture; 8-bit SDR frame, or the tone-mapped
    SDR rendition of an HDR frame with a `BT.2020 · PQ · 16-bit` badge);
  - metadata line (WxH, format, encoding, bit depth, HDR yes/no);
  - filename entry prefilled from the template; action buttons via libpearl
    `actionFlow`/`iconButton`: Copy, Save, Save As, Open With (`gio.AppInfo`
    launch), Discard;
  - shortcuts: Ctrl+C copy, Ctrl+S save, Ctrl+Shift+S save as, Esc close
    (discard), Enter save; accessible names via `widgets.name`; focus order
    checked; `appearance.applyWindow` tags the toplevel with the palette scope.
- [x] Flow: capture → preview → action. `-c`/`-o` without `-b` keep the preview
  open with those actions preselected; with `-b` skip the window entirely.
- [x] Keep `wl-copy` for clipboard in this phase (owned non-persistent window
  is fine for background); preview Copy uses the same path so behavior matches.
  Pearl clipboard-history integration remains a phase 4 item unless the shell
  exposes a stable client route sooner.

### 1.5 Core settings and appearance subscription

- [x] Settings storage decision (settle before implementing): propose
  `~/.config/snapper/config.json` read/written with `std.json` and
  `gio.File.replaceContents` (same atomic write as screenshots), honoring
  `XDG_CONFIG_HOME`. Keys: `default_action` (`copy|save|preview`), `save_dir`
  (default `$XDG_PICTURES_DIR/Screenshots`), `filename_template`
  (default `Screenshot-{timestamp}`), `keep_hdr`, `include_cursor`,
  `delay_secs`, `notify`, `remember_region`.
- [x] Filename template: placeholders `{timestamp}` (unix seconds), `{date}`,
  `{time}`, `{n}` (collision counter); implement time formatting with
  `glib.DateTime` (check bindings) and cover with unit tests; invalid
  templates fall back to the default.
- [x] Settings UI: a libpearl-styled window with `formRow`/`check`/`spin`
  widgets and accessible labels. Decision deferred: embed a page in Pearl's
  settings later, but phase 1 ships a snapper-owned window to avoid shell
  changes.
- [x] Appearance subscription: port a minimal read-only client from Pearl:
  - reference files: `pearl/src/settings/client.zig` (handshake: `hello`,
    identity verification, `settings:1` requests, `page.enter appearance` to
    receive snapshot events), `pearl/src/settings/protocol.zig`,
    `pearl/src/aqueous/transport.zig` + `codec.zig` (newline-delimited JSON
    framing over the `AQUEOUS_SOCKET` unix socket), and
    `pearl/src/ui/appearance_subscription.zig` + `appearance_observer.zig`.
  - scope: receive `Snapshot` JSON, parse with `libpearl.appearance.Snapshot.read`,
    apply scope/palette/tokens/reduced-motion; `style.apply(window)`. Asset
    transfer (`asset_transfer.zig`) only if window styles need theme images —
    otherwise skip and keep default palette when unavailable/locked.
  - fall back silently to the phase 0 default palette when the shell socket is
    absent (standalone sessions, tests).
- Tests: settings read/write round trip (temp dir), template expansion, snapshot
  decode already covered by libpearl; add a transport framing test if the port
  brings new code.

### 1.6 Phase 1 exit criteria

- [ ] `snapper-shot --hdr -f -o` on an HDR output produces a 16-bit PNG whose cICP
  is BT.2020/PQ and whose pixels are the captured PQ code values (verified on
  the G95NC against the output profile); default capture remains the exact
  compositor SDR conversion (existing pixel-diff check). [unit-tested and
  headless fallback verified; live G95NC profile check still pending]
- [x] Preview window works keyboard-only, follows libpearl palette via the
  shell subscription when available, and saves/copies/saves-as.
- [x] All tests registered; `zig build test` green; `zig build` clean.

---

## Phase 2 — region selector (logical coordinates) and window modes

### 2.1 Overlays and freeze

- [x] Vendor `gtk4-layer-shell` bindings from
  `pearl/bindings/generated/gtk4layershell1/` (same generator pin), link
  `gtk4-layer-shell-0` **before** `gtk4` in the module link order (documented
  interposition requirement), and add the build-time pkg-config check
  (`gtk4-layer-shell-0 >= 1.3.0`).
- [x] On selector open: freeze each output with one SDR capture (existing
  engine, `paint_cursors=false`), show it dimmed in a layer-shell overlay per
  output (layer overlay, exclusive keyboard, anchors all edges, logical size).
- [x] Selection state lives in compositor **logical coordinates** (one rect
  spanning outputs): drag/resize handles for pointer users, dim outside,
  crosshair, size readout in logical px, magnifier loupe rendering from the
  frozen frame (nearest-neighbor sample + pixel grid).
- [x] Remember-last-region: restore from config in logical coordinates; default
  to a centered rect on the focused output when none exists.
- [x] Tests: pure geometry module (logical ↔ buffer mapping with scale and
  transform, rounding outward as in Pearl's crop path; clamp across outputs),
  unit tested without a display.

### 2.2 Keyboard-only operation and a11y

- [x] Selector keymap: Arrows move, Shift+Arrows resize, Alt+Arrows nudge 1 px,
  Tab cycles the active output, Enter captures, Esc cancels (returns focus).
- [x] Selection change emits accessible live announcements (GTK 4.24 accessible
  announcement API) and the readout text is exposed; `reduced_motion` disables
  non-essential animation.
- [x] Validation: keyboard-only end-to-end test (Python harness driving a
  private Aqueous session if the test infrastructure supports it; otherwise a
  component-level test with synthetic key events) plus an AT-SPI audit of
  selector and preview windows. Register both in `scripts/test-suites.json`.

### 2.3 Stitching across outputs

- [x] For each intersecting output: map the logical rect to buffer pixels
  (scale + transform, round outward), capture with the selected mode (SDR
  8-bit, or 10-bit PQ when keep-hdr and every intersecting output is
  PQ/BT.2020), then composite in logical space into one image.
- [x] Mixed-encoding regions (some outputs PQ, some SDR): either SDR-convert
  all for the stitched output or refuse HDR with a clear message — settle the
  rule in implementation and test it.

### 2.4 Window modes

- [x] Active window: `aqueousctl windows --json` exposes per-window
  `states: ["focused", ...]`; resolve the focused entry's `id` to a
  foreign-toplevel handle (identifier) and capture via
  `ext_foreign_toplevel_image_capture_source_manager_v1` (interface is already
  generated; add `ext_foreign_toplevel_list_v1` listener from
  `pearl/src/services/image_copy.zig` as the reference client).
- [x] Window under cursor: `aqueousctl cursor --json` exposes logical `x`/`y`
  and the containing `output` (Aqueous window-info v12); hit-test against
  `aqueousctl windows --json` geometry in logical coordinates.
- [x] Scene/toplevel captures describe the SDR rendered destination
  (aqueous-capture-color contract): window modes produce SDR PNGs in phase 2;
  HDR window export is explicitly deferred.
- [x] Enable `-r`, `-a`, `-u` CLI paths and remove the phase-0 rejection;
  `screenshot-region` keybind switches from grabit to `snapper-shot -r -b -c`.

### 2.5 Phase 2 exit criteria

- [x] Region capture across two outputs with different scales rounds correctly
  and is covered by geometry tests; keyboard-only capture passes; a11y audit
  clean; window modes work on Aqueous with the cursor query merged.

---

## Phase 3 — annotation editor

- [x] Canvas widget (GtkDrawingArea + cairo, or Gsk for GPU-backed rendering)
  with a pure, testable document model: shapes list + undo/redo stack + crop
  state. Coordinates in image pixels; store edits so they can be serialized for
  re-editing while the app runs.
- [x] Tool order: pen/freehand, line, arrow, rectangle, ellipse, highlighter,
  text (pango layout), blur/pixelate; later: numbered steps, crop.
  Color/width palette via libpearl controls.
- [x] Every tool and action is keyboard-operable (move/draw with arrows +
  modifiers, focusable tool buttons with accessible names); toolbar uses
  libpearl widgets and follows the active palette.
- [x] Output: flatten annotations onto the SDR 8-bit image for PNG/JPEG/WebP
  export and clipboard; if the capture was HDR, annotating switches to the SDR
  rendition with a visible note (HDR annotation export stays out of scope).
- [x] Tests: undo/redo invariants, hit-testing handles, flatten geometry
  golden pixels; golden rendered image for one representative annotation set.

---

## Phase 4 — deferred items and follow-ups

- [ ] Decorations/transients toggles: investigate what the foreign-toplevel
  scene source includes (Pearl draws titlebars in the shell); decide whether a
  compositor-side option is needed before adding the two settings.
- [ ] Share/upload: integrate with Pearl plugins or a small service config;
  "Open With" covers the minimal case.
- [ ] Recording: separate project (PipeWire + encoder); out of scope for
  snapper.
- [ ] Pearl engine convergence: replace `pearl/src/services/image_copy.zig`
  capture internals with snapper's engine module via a path dependency (or the
  inverse if snapper becomes a library first); evaluate after phase 2 drags the
  engine through real HDR and window-mode usage.
- [ ] Packaging follow-through once snapper is published: add to
  `Aqueous/nix/components.nix` (`makeBinPath` and function arguments),
  `scripts/fedora-install.sh`, `scripts/gentoo-install.sh`; `.desktop` entries
  for preview/settings windows and app-id activation; man page;
  `libpearl-i18n` catalogs. [snapper-shot PKGBUILD, Aqueous PKGBUILD dependencies
  and `session-runtime.sh` wiring are done]
- [ ] Portal integration: route xdg-desktop-portal screenshot requests to
  snapper if desired (currently portal uses Pearl's capture picker/service).

---

## Open decisions

| Decision | Chosen | Notes |
|---|---|---|
| Settings format/path | `$XDG_CONFIG_HOME/snapper/config.json` via `std.json` + GIO atomic write | Implemented in `src/settings.zig` |
| Filename template syntax | `Screenshot-{timestamp}` default with `{timestamp}`, `{date}`, `{time}`, `{n}` | Implemented in `src/settings.zig` / `src/files.zig` |
| SDR roll-off | Knee at 0.8 with `tanh` | Implemented in `src/engine/color.zig`; hard clip matches compositor 8-bit exactly, revisit after live HDR A/B |
| Preview HDR representation | Tone-mapped SDR preview + encoding badge | Implemented in `src/preview.zig`; no HDR preview surface |
| Clipboard history | `wl-copy` through phases 1–3; revisit direct integration | Keeps background path simple |
| Window under cursor query | Extend `aqueousctl cursor --json` with position | Implemented in Aqueous window-info v12 and snapper `-u`; headless test covers both |
| Settings UI home | snapper window | Implemented in `src/settings_window.zig`; revisit embedding in Pearl later |

## Suggested execution order

1. Phase 1.1–1.3 (engine + PNG16 + tests) — pure, no UI dependencies.
2. Phase 1.5 appearance subscription + settings storage — needed by the
   preview window styling.
3. Phase 1.4 preview window + 1.6 exit checks.
4. Phase 2.1–2.3 selector with logical-coordinate geometry tests, then 2.2
   keyboard/a11y, then 2.4 window modes (plus the Aqueous cursor query).
5. Phase 3 annotation; Phase 4 items as capacity allows.
