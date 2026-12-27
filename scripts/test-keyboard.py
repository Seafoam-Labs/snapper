#!/usr/bin/env python3
"""Keyboard-only end-to-end test for snapper against a private headless session.

Covers fullscreen SDR/HDR-fallback capture, region selection with keyboard
move/resize/nudge + remember-last-region, cancellation, preview save/close,
and the annotation editor (keyboard rectangle + apply + save), driven entirely
through a virtual keyboard on the private compositor. Never touches the host
display or session bus.
"""
from __future__ import annotations

import argparse
import pathlib
import shutil
import subprocess
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from headless_session import (  # noqa: E402
    SKIP, Session, decode_png_rgb, png_info, resolve_compositor, resolve_ctl, resolve_snapper, wait_until,
)


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--snapper', type=pathlib.Path)
    parser.add_argument('--compositor', type=pathlib.Path)
    parser.add_argument('--ctl', type=pathlib.Path)
    return parser.parse_args()


def parse_float(value, default):
    if isinstance(value, (int, float)):
        return float(value)
    try:
        return float(value)
    except (TypeError, ValueError):
        return default


def primary_output(outputs):
    for output in outputs:
        if not output.get('enabled', True):
            continue
        mode = next((m for m in output.get('modes', []) if m.get('current')), None)
        assert mode, f'no current mode on {output.get("name")}'
        scale = parse_float(output.get('scale'), 1.0) or 1.0
        transform = output.get('transform', 'normal')
        swapped = transform in ('90', '270', 'flipped-90', 'flipped-270')
        mode_w, mode_h = mode['width'], mode['height']
        logical_w = int(round((mode_h if swapped else mode_w) / scale))
        logical_h = int(round((mode_w if swapped else mode_h) / scale))
        pos = output.get('position') or {}
        return {
            'name': output['name'], 'x': int(pos.get('x', 0)), 'y': int(pos.get('y', 0)),
            'width': logical_w, 'height': logical_h, 'scale': scale,
        }
    raise AssertionError('no enabled output')


def default_selection(out):
    width = max(64, out['width'] // 2)
    height = max(64, out['height'] // 2)
    return {
        'x': out['x'] + (out['width'] - width) // 2,
        'y': out['y'] + (out['height'] - height) // 2,
        'width': width,
        'height': height,
    }


def buffer_size_for(rect, scale):
    import math
    # Output origin is (0, 0) on the headless output; floor/ceil outward.
    x0 = math.floor(rect['x'] * scale + 1e-6)
    y0 = math.floor(rect['y'] * scale + 1e-6)
    x1 = math.ceil((rect['x'] + rect['width']) * scale - 1e-6)
    y1 = math.ceil((rect['y'] + rect['height']) * scale - 1e-6)
    return x1 - x0, y1 - y0


def wait_file(pattern_dir, name, timeout=8.0):
    return wait_until(lambda: (pattern_dir / name).exists() and (pattern_dir / name),
                      f'file {name}', timeout=timeout)


def red_pixels(rgb, width, height):
    count = 0
    for i in range(0, width * height * 3, 3):
        r, g, b = rgb[i], rgb[i + 1], rgb[i + 2]
        if r > 150 and g < 110 and b < 110:
            count += 1
    return count


def main():
    args = parse_args()
    snapper = resolve_snapper(args.snapper)
    compositor = resolve_compositor(args.compositor)
    ctl = resolve_ctl(args.ctl, compositor)
    if not snapper:
        print('skip: snapper-shot binary not found (build with zig build first)', file=sys.stderr)
        return SKIP
    if not compositor or not ctl:
        print('skip: Aqueous compositor/aqueousctl not found', file=sys.stderr)
        return SKIP
    if not shutil.which('wtype'):
        print('skip: wtype is required for virtual keyboard input', file=sys.stderr)
        return SKIP

    session = Session(compositor=compositor, ctl=ctl, prefix='snapper-keyboard-')
    failed = False
    try:
        outputs = session.ctl('outputs', '--json')
        out = primary_output(outputs)
        full_size = buffer_size_for({'x': 0, 'y': 0, **out}, out['scale'])
        print(f'output {out["name"]} logical {out["width"]}x{out["height"]} scale {out["scale"]}')

        # 1. Background fullscreen capture (SDR) and --hdr fallback on SDR output.
        sdr = session.base / 'full-sdr.png'
        result = session.run(snapper, '-f', '-b', '-w', '--print-path', '-o', str(sdr))
        assert result.returncode == 0, result.stderr
        assert result.stdout.strip() == str(sdr), result.stdout
        info = png_info(sdr.read_bytes())
        assert (info['width'], info['height'], info['bit_depth']) == (full_size[0], full_size[1], 8), info
        print('ok fullscreen SDR capture')

        hdr = session.base / 'full-hdr.png'
        result = session.run(snapper, '--hdr', '-f', '-b', '-w', '-o', str(hdr))
        assert result.returncode == 0, result.stderr
        hinfo = png_info(hdr.read_bytes())
        assert hinfo['bit_depth'] == 8, f'expected SDR fallback on headless output: {hinfo}'
        print('ok --hdr falls back to SDR PNG')

        # 2. Region selector: keyboard move/resize/nudge, Enter capture, remembered region.
        session.write_config({
            'save_dir': str(session.shots), 'filename_template': 'Shot-{n}',
            'notify': False, 'remember_region': True,
        })
        expected = default_selection(out)
        expected['width'] += 20   # Shift+Right x2
        expected['height'] += 10  # Shift+Down x1
        expected['x'] += 3        # Alt+Right x3
        region = session.base / 'region.png'
        proc = session.spawn(snapper, '-r', '-b', '-w', '--print-path', '-o', str(region))
        time.sleep(1.0)
        assert proc.poll() is None, 'selector exited before Enter'
        session.keys('-M', 'shift', '-k', 'Right', '-k', 'Right', '-k', 'Down', '-m', 'shift',
                     '-M', 'alt', '-k', 'Right', '-k', 'Right', '-k', 'Right', '-m', 'alt',
                     '-k', 'Return')
        assert proc.wait(timeout=20) == 0
        assert region.exists(), 'region capture did not write a PNG'
        rw, rh = buffer_size_for(expected, out['scale'])
        rinfo = png_info(region.read_bytes())
        assert (rinfo['width'], rinfo['height']) == (rw, rh), (rinfo, rw, rh)
        _, _, rgb = decode_png_rgb(region)
        assert len(set(rgb)) == 1, 'overlay UI leaked into the region capture'
        config = session.read_config()
        assert config['remembered_region'] == expected, (config['remembered_region'], expected)
        print(f'ok region keyboard capture {rw}x{rh} and remembered region')

        # 3. Remembered region is reused on the next selection.
        remembered_png = session.base / 'region-remembered.png'
        proc = session.spawn(snapper, '-r', '-b', '-w', '-o', str(remembered_png))
        time.sleep(1.0)
        assert proc.poll() is None
        session.keys('-k', 'Return')
        assert proc.wait(timeout=20) == 0
        rinfo2 = png_info(remembered_png.read_bytes())
        assert (rinfo2['width'], rinfo2['height']) == (rw, rh), rinfo2
        print('ok remembered region reused')

        # 4. Esc cancels the selector without saving.
        cancel = session.base / 'region-cancel.png'
        proc = session.spawn(snapper, '-r', '-b', '-w', '-o', str(cancel))
        time.sleep(1.0)
        assert proc.poll() is None
        session.keys('-k', 'Escape')
        assert proc.wait(timeout=15) == 0
        assert not cancel.exists()
        print('ok Esc cancels region selection')

        # 5. Preview window: Enter saves to configured dir, Esc closes.
        proc = session.spawn(snapper, '-f', '-w')
        window = session.wait_window('Screenshot')
        session.activate(window)
        session.keys('-k', 'Return')
        shot0 = wait_file(session.shots, 'Shot-0.png')
        sinfo = png_info(shot0.read_bytes())
        assert (sinfo['width'], sinfo['height']) == (full_size[0], full_size[1]), sinfo
        print('ok preview Enter saves')

        # 6. Active-window capture while the preview is the focused window.
        active = session.base / 'active.png'
        result = session.run(snapper, '-a', '-b', '-w', '-o', str(active))
        assert result.returncode == 0, result.stderr
        ainfo = png_info(active.read_bytes())
        assert ainfo['width'] > 0 and ainfo['height'] > 0 and ainfo['width'] <= full_size[0], ainfo
        print(f'ok active window capture {ainfo["width"]}x{ainfo["height"]}')

        # 7. Window-under-cursor: use pointer coordinates when the compositor
        # exposes them, otherwise verify the clear missing-query error path.
        under = session.base / 'under-cursor.png'
        cursor_probe = session.ctl('cursor', '--json') if shutil.which('wlrctl') else {}
        has_cursor_position = type(cursor_probe.get('x')) is int and type(cursor_probe.get('y')) is int
        if has_cursor_position:
            preview_window = session.wait_window('Screenshot')
            geometry = preview_window['geometry']
            target_x = int(geometry['x']) + int(geometry['width']) // 2
            target_y = int(geometry['y']) + int(geometry['height']) // 2
            for dx, dy in ((-10000, -10000), (target_x, target_y)):
                moved = subprocess.run(
                    ['wlrctl', 'pointer', 'move', str(dx), str(dy)],
                    env=session.env, capture_output=True, text=True, timeout=10,
                )
                assert moved.returncode == 0, moved.stderr
            def cursor_at_target():
                cursor = session.ctl('cursor', '--json')
                return cursor if (cursor.get('x'), cursor.get('y')) == (target_x, target_y) else None
            wait_until(cursor_at_target, 'pointer over preview window', timeout=5.0)
            result = session.run(snapper, '-u', '-b', '-w', '-o', str(under))
            assert result.returncode == 0, result.stderr
            uinfo = png_info(under.read_bytes())
            assert uinfo['width'] > 0 and uinfo['height'] > 0, uinfo
            print(f'ok window under cursor capture {uinfo["width"]}x{uinfo["height"]}')
        else:
            result = session.run(snapper, '-u', '-b', '-w', '-o', str(under))
            assert result.returncode != 0 and 'pointer' in result.stderr.lower(), result.stderr
            print('ok window-under-cursor reports missing pointer query')

        # 8. Settings window opens, is keyboard-dismissable, and exits cleanly.
        settings_proc = session.spawn(snapper, '--settings')
        settings_win = session.wait_window('Snapper Settings')
        session.activate(settings_win)
        session.keys('-k', 'Escape')
        assert settings_proc.wait(timeout=15) == 0
        session.wait_window_gone('Snapper Settings')
        print('ok settings window opens and Esc closes')

        # 9. Annotation editor via keyboard: Ctrl+E, rectangle, arrows, Ctrl+Enter apply, save.
        session.keys('-M', 'ctrl', '-k', 'e', '-m', 'ctrl')
        editor = session.wait_window('Annotate screenshot')
        session.activate(editor)
        tokens = ['-k', 'r', '-k', 'space']
        tokens += sum((['-k', 'Right'] for _ in range(5)), [])
        tokens += sum((['-k', 'Down'] for _ in range(5)), [])
        tokens += ['-k', 'space', '-M', 'ctrl', '-k', 'Return', '-m', 'ctrl']
        session.keys(*tokens)
        session.wait_window_gone('Annotate screenshot')
        preview = session.wait_window('Screenshot')
        session.activate(preview)
        session.keys('-k', 'Return')
        annotated = wait_file(session.shots, 'Shot-0-1.png')
        width, height, rgb = decode_png_rgb(annotated)
        assert (width, height) == (full_size[0], full_size[1]), (width, height)
        reds = red_pixels(rgb, width, height)
        assert reds > 100, f'annotated rectangle not found in saved PNG (red pixels: {reds})'
        print(f'ok keyboard annotation applied and saved ({reds} red pixels)')

        session.keys('-k', 'Escape')
        assert proc.wait(timeout=10) == 0
        print('PASS: keyboard-only headless capture flow')
        return 0
    except Exception as error:
        failed = True
        print(f'FAIL: {error}', file=sys.stderr)
        return 1
    finally:
        if failed:
            session.keep = True
            print(f'evidence kept at {session.base}', file=sys.stderr)
        session.close()


if __name__ == '__main__':
    sys.exit(main())
