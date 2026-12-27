#!/usr/bin/env python3
"""Private headless Aqueous session helpers for snapper tests.

Everything runs in a private XDG_RUNTIME_DIR/XDG_CONFIG_HOME with a headless
compositor (WLR_BACKENDS=headless, pixman). The host display, session bus and
accessibility bus are never used.
"""
from __future__ import annotations

import json
import os
import pathlib
import shutil
import struct
import subprocess
import tempfile
import time
import zlib

ROOT = pathlib.Path(__file__).resolve().parents[1]
SKIP = 77

STRIP_PREFIXES = ('AQUEOUS_', 'WLR_', 'XDG_')
STRIP_NAMES = {
    'WAYLAND_DISPLAY', 'WAYLAND_SOCKET', 'DISPLAY', 'LD_PRELOAD',
    'DBUS_SESSION_BUS_ADDRESS', 'AT_SPI_BUS_ADDRESS', 'GTK_A11Y', 'NO_AT_BRIDGE',
}


def _first_existing(*candidates):
    for candidate in candidates:
        if not candidate:
            continue
        path = pathlib.Path(candidate)
        if path.is_file() and os.access(path, os.X_OK):
            return path
    return None


def resolve_snapper(explicit=None):
    return _first_existing(
        explicit,
        os.environ.get('SNAPPER_TEST_BIN'),
        ROOT / 'zig-out/bin/snapper-shot',
        shutil.which('snapper-shot'),
    )


def resolve_compositor(explicit=None):
    prefix = os.environ.get('PEARL_TEST_AQUEOUS_PREFIX')
    return _first_existing(
        explicit,
        os.environ.get('SNAPPER_TEST_COMPOSITOR'),
        os.environ.get('AQUEOUS_COMPOSITOR'),
        pathlib.Path(prefix) / 'bin/aqueous' if prefix else None,
        ROOT.parent / 'Aqueous/compositor/zig-out/bin/aqueous',
        shutil.which('aqueous'),
    )


def resolve_ctl(explicit=None, compositor=None):
    beside = pathlib.Path(compositor).with_name('aqueousctl') if compositor else None
    prefix = os.environ.get('PEARL_TEST_AQUEOUS_PREFIX')
    return _first_existing(
        explicit,
        os.environ.get('SNAPPER_TEST_CTL'),
        beside,
        pathlib.Path(prefix) / 'bin/aqueousctl' if prefix else None,
        ROOT.parent / 'Aqueous/compositor/zig-out/bin/aqueousctl',
        shutil.which('aqueousctl'),
    )


def wait_until(predicate, description, timeout=10.0, alive=None, interval=0.05):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if alive is not None and not alive():
            raise AssertionError(f'process exited while waiting for {description}')
        value = predicate()
        if value:
            return value
        time.sleep(interval)
    raise AssertionError(f'timed out waiting for {description}')


class Session:
    """Isolated headless compositor with private environment and optional a11y bus."""

    def __init__(self, *, compositor, ctl, a11y=False, config=None, prefix='snapper-test-'):
        self.compositor_binary = pathlib.Path(compositor)
        self.ctl_binary = pathlib.Path(ctl)
        self.base = pathlib.Path(tempfile.mkdtemp(prefix=prefix))
        self.runtime = self.base / 'runtime'
        self.runtime.mkdir(mode=0o700)
        self.xdg_config = self.base / 'config'
        self.xdg_config.mkdir()
        self.home = self.base / 'home'
        self.home.mkdir(mode=0o700)
        self.shots = self.base / 'shots'
        self.shots.mkdir()
        self.keep = False
        self._children = []
        self.a11y_address = None

        for name in ('config', 'rules', 'outputs', 'input', 'layout'):
            (self.base / f'{name}.toml').write_text('')

        env = {}
        for key, value in os.environ.items():
            if key in STRIP_NAMES or key.startswith(STRIP_PREFIXES):
                continue
            env[key] = value
        env.update(
            XDG_RUNTIME_DIR=str(self.runtime),
            XDG_CONFIG_HOME=str(self.xdg_config),
            XDG_CACHE_HOME=str(self.base / 'cache'),
            XDG_STATE_HOME=str(self.base / 'state'),
            HOME=str(self.home),
            WLR_BACKENDS='headless',
            WLR_HEADLESS_OUTPUTS='1',
            WLR_RENDERER='pixman',
            AQUEOUS_CONFIG=str(self.base / 'config.toml'),
            AQUEOUS_RULES=str(self.base / 'rules.toml'),
            AQUEOUS_OUTPUTS=str(self.base / 'outputs.toml'),
            AQUEOUS_INPUT=str(self.base / 'input.toml'),
            AQUEOUS_LAYOUT=str(self.base / 'layout.toml'),
        )
        # Match the session helper's binary for snapper's thin aqueousctl queries.
        env['PATH'] = str(self.ctl_binary.parent) + os.pathsep + env.get('PATH', '')
        self.env = env
        if config is not None:
            cfg_dir = self.xdg_config / 'snapper'
            cfg_dir.mkdir(parents=True, exist_ok=True)
            (cfg_dir / 'config.json').write_text(json.dumps(config))

        self._log = open(self.base / 'compositor.log', 'w+')
        self.compositor = subprocess.Popen(
            [str(self.compositor_binary), '-no-xwayland', '-c', 'true', '-no-a11y-manager'],
            env=self.env, stdout=self._log, stderr=self._log,
        )
        self._children.append(self.compositor)
        try:
            self.display_path = wait_until(self._wayland_socket, 'private Wayland socket', alive=self.alive)
            self.ipc_socket = wait_until(self._ipc_socket, 'private Aqueous IPC socket', alive=self.alive)
            assert self.display_path.is_relative_to(self.runtime)
            self.env['WAYLAND_DISPLAY'] = self.display_path.name
            self.env['AQUEOUS_SOCKET'] = str(self.ipc_socket)
            if a11y:
                self._start_a11y()
        except BaseException:
            self.close()
            raise

    def _wayland_socket(self):
        for path in self.runtime.glob('wayland-*'):
            if path.is_socket():
                return path
        return None

    def _ipc_socket(self):
        aqueous = self.runtime / 'aqueous'
        if not aqueous.exists():
            return None
        for path in aqueous.glob('*/ipc.sock'):
            if path.is_socket():
                return path
        return None

    def _start_a11y(self):
        bus = subprocess.Popen(
            ['dbus-daemon', '--config-file=/usr/share/defaults/at-spi2/accessibility.conf',
             '--nofork', '--print-address=1'],
            env=self.env, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True,
        )
        self._children.append(bus)
        address = bus.stdout.readline().strip()
        if not address:
            raise RuntimeError('could not start private accessibility bus')
        self.a11y_bus = bus
        self.a11y_address = address
        env = dict(self.env)
        env['AT_SPI_BUS_ADDRESS'] = address
        env['GTK_A11Y'] = 'atspi'
        self.env = env
        self.registryd = subprocess.Popen(
            ['/usr/lib/at-spi2-registryd', '--use-gnome-session'],
            env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self._children.append(self.registryd)
        time.sleep(0.3)
        if self.registryd.poll() is not None:
            raise RuntimeError('at-spi2-registryd exited on the private bus')

    def alive(self):
        return self.compositor.poll() is None

    def ctl(self, *args):
        result = subprocess.run(
            [str(self.ctl_binary), *args], env=self.env,
            capture_output=True, text=True, timeout=10,
        )
        if result.returncode != 0:
            raise AssertionError(f'aqueousctl {args} failed: {result.stderr.strip()}')
        try:
            return json.loads(result.stdout)
        except json.JSONDecodeError:
            return result.stdout

    def windows(self):
        items = self.ctl('windows', '--json')
        if not isinstance(items, list):
            return []
        return [w for w in items if w.get('app_id') in ('org.aqueous.Snapper', 'snapper', 'snapper-shot')]

    def window(self, title):
        for item in self.windows():
            if item.get('title') == title:
                return item
        return None

    def wait_window(self, title, timeout=10.0):
        return wait_until(lambda: self.window(title), f'window {title!r}', timeout=timeout, alive=self.alive)

    def wait_window_gone(self, title, timeout=10.0):
        return wait_until(lambda: self.window(title) is None, f'window {title!r} to close',
                          timeout=timeout, alive=self.alive)

    def activate(self, window):
        self.ctl('window', 'activate', '--id', window['id'], '--seat', 'default', '--json')

    def keys(self, *tokens, warm=True):
        """Sends keys through a virtual keyboard bound to the private display.

        A leading harmless key works around the first virtual-keyboard key
        being delivered before the compositor grants focus.
        """
        command = ['wtype']
        if warm:
            command += ['-k', 'x']
        command += list(tokens)
        result = subprocess.run(command, env=self.env, capture_output=True, text=True, timeout=10)
        if result.returncode != 0:
            raise AssertionError(f'wtype failed: {result.stderr.strip()}')

    def spawn(self, snapper, *args):
        log_path = self.base / f'snapper-{len(self._children)}.log'
        log = open(log_path, 'w')
        self._children.append(log)
        proc = subprocess.Popen(
            [str(snapper), *args], env=self.env,
            stdout=log, stderr=log, text=True,
        )
        self._children.append(proc)
        return proc

    def run(self, snapper, *args, timeout=20):
        return subprocess.run(
            [str(snapper), *args], env=self.env,
            capture_output=True, text=True, timeout=timeout,
        )

    def write_config(self, config):
        cfg_dir = self.xdg_config / 'snapper'
        cfg_dir.mkdir(parents=True, exist_ok=True)
        path = cfg_dir / 'config.json'
        path.write_text(json.dumps(config))
        return path

    def read_config(self):
        path = self.xdg_config / 'snapper/config.json'
        return json.loads(path.read_text())

    def close(self):
        for child in reversed(self._children):
            if isinstance(child, pathlib.Path):
                continue
            if hasattr(child, 'poll') and child.poll() is None:
                child.terminate()
                try:
                    child.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    child.kill()
                    child.wait()
        for child in self._children:
            if hasattr(child, 'close'):
                try:
                    child.close()
                except Exception:
                    pass
        try:
            self._log.close()
        except Exception:
            pass
        if not self.keep:
            shutil.rmtree(self.base, ignore_errors=True)


def png_info(data: bytes):
    if data[:8] != b'\x89PNG\r\n\x1a\n':
        raise AssertionError('not a PNG')
    info = {'chunks': {}, 'width': None, 'height': None}
    offset = 8
    while offset + 12 <= len(data):
        length, = struct.unpack('>I', data[offset:offset + 4])
        kind = data[offset + 4:offset + 8].decode('latin1')
        payload = data[offset + 8:offset + 8 + length]
        info['chunks'][kind] = payload
        if kind == 'IHDR':
            width, height, depth, color, _, _, interlace = struct.unpack('>IIBBBBB', payload)
            info.update(width=width, height=height, bit_depth=depth,
                        color_type=color, interlace=interlace)
        offset += 12 + length
        if kind == 'IEND':
            break
    return info


def decode_png_rgb(path_or_bytes):
    """Decodes an 8-bit non-interlaced RGB PNG (the SDR capture format)."""
    data = path_or_bytes if isinstance(path_or_bytes, (bytes, bytearray)) else pathlib.Path(path_or_bytes).read_bytes()
    info = png_info(data)
    assert info['bit_depth'] == 8 and info['color_type'] == 2 and info['interlace'] == 0, info
    width, height = info['width'], info['height']
    idat = b''
    offset = 8
    while offset + 12 <= len(data):
        length, = struct.unpack('>I', data[offset:offset + 4])
        kind = data[offset + 4:offset + 8]
        if kind == b'IDAT':
            idat += data[offset + 8:offset + 8 + length]
        offset += 12 + length
        if kind == b'IEND':
            break
    raw = zlib.decompress(idat)
    stride = width * 3
    assert len(raw) == (stride + 1) * height
    out = bytearray(stride * height)
    previous = bytearray(stride)
    for y in range(height):
        start = y * (stride + 1)
        filter_type = raw[start]
        row = bytearray(raw[start + 1:start + 1 + stride])
        for i in range(stride):
            left = row[i - 3] if i >= 3 else 0
            up = previous[i]
            upper_left = previous[i - 3] if i >= 3 else 0
            if filter_type == 0:
                value = row[i]
            elif filter_type == 1:
                value = (row[i] + left) & 0xff
            elif filter_type == 2:
                value = (row[i] + up) & 0xff
            elif filter_type == 3:
                value = (row[i] + ((left + up) >> 1)) & 0xff
            elif filter_type == 4:
                p = left + up - upper_left
                pa, pb, pc = abs(p - left), abs(p - up), abs(p - upper_left)
                predictor = left if pa <= pb and pa <= pc else (up if pb <= pc else upper_left)
                value = (row[i] + predictor) & 0xff
            else:
                raise AssertionError(f'unsupported PNG filter {filter_type}')
            row[i] = value
        out[y * stride:(y + 1) * stride] = row
        previous = row
    return width, height, bytes(out)
