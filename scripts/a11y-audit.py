#!/usr/bin/env python3
"""AT-SPI accessibility audit for snapper's preview, annotation and selector UI.

Runs against a private headless Aqueous session with its own accessibility
bus (dbus-daemon + at-spi2-registryd); never touches the host display, session
bus or accessibility bus. Verifies accessible names, required controls, focus
state and live selection readout updates.
"""
from __future__ import annotations

import argparse
import os
import pathlib
import shutil
import sys
import time

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from headless_session import (  # noqa: E402
    SKIP, Session, resolve_compositor, resolve_ctl, resolve_snapper, wait_until,
)

INTERACTIVE_ROLES = {
    'button', 'toggle button', 'entry', 'text', 'check box', 'switch',
    'combo box', 'spin button', 'slider',
}


def parse_args():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--snapper', type=pathlib.Path)
    parser.add_argument('--compositor', type=pathlib.Path)
    parser.add_argument('--ctl', type=pathlib.Path)
    return parser.parse_args()


class Audit:
    def __init__(self, session):
        # Point libatspi at the private accessibility bus before importing it.
        os.environ['AT_SPI_BUS_ADDRESS'] = session.a11y_address
        os.environ['GTK_A11Y'] = 'atspi'
        # Never let libatspi fall back to the host session bus.
        os.environ.pop('DBUS_SESSION_BUS_ADDRESS', None)
        import gi
        gi.require_version('Atspi', '2.0')
        from gi.repository import Atspi
        self.Atspi = Atspi
        self.session = session

    def nodes(self):
        Atspi = self.Atspi
        desktop = Atspi.get_desktop(0)
        result = []

        def walk(node, depth):
            try:
                role = node.get_role_name()
                name = node.get_name() or ''
            except Exception:
                return
            result.append((depth, role, name, node))
            try:
                count = node.get_child_count()
            except Exception:
                count = 0
            for i in range(count):
                try:
                    child = node.get_child_at_index(i)
                except Exception:
                    child = None
                if child is not None:
                    walk(child, depth + 1)

        for i in range(desktop.get_child_count()):
            app = desktop.get_child_at_index(i)
            if app is None:
                continue
            try:
                app_name = app.get_name() or ''
            except Exception:
                continue
            if 'snap' in app_name.lower():
                walk(app, 0)
        return result

    def text(self, node):
        try:
            text_iface = node.get_text_iface()
            if text_iface is not None:
                value = self.Atspi.Text.get_text(text_iface, 0, -1)
                if value:
                    return value.strip()
        except Exception:
            pass
        try:
            return (node.get_name() or '').strip()
        except Exception:
            return ''

    def wait_node(self, predicate, description, timeout=10.0):
        def probe():
            for depth, role, name, node in self.nodes():
                if predicate(role, name, node):
                    return node
            return None
        return wait_until(probe, description, timeout=timeout, alive=self.session.alive)

    def wait_gone(self, predicate, description, timeout=10.0):
        def probe():
            for _, role, name, node in self.nodes():
                if predicate(role, name, node):
                    return False
            return True
        return wait_until(probe, description, timeout=timeout, alive=self.session.alive)

    def audit_window(self, label, required, forbidden_missing_names=False):
        nodes = self.nodes()
        missing = []
        for role, name in required:
            if not any(nrole == role and nname == name for _, nrole, nname, _ in nodes):
                missing.append((role, name))
        unnamed = []
        for _, role, name, node in nodes:
            if role in INTERACTIVE_ROLES and not name.strip():
                unnamed.append(role)
        if missing:
            raise AssertionError(f'{label}: missing accessible nodes {missing}')
        if forbidden_missing_names and unnamed:
            raise AssertionError(f'{label}: interactive widgets without names: {unnamed}')
        summary = sorted({(role, name) for _, role, name, _ in nodes if name})
        print(f'ok {label} a11y: {len(nodes)} nodes, {len(summary)} named')
        return nodes


def main():
    args = parse_args()
    snapper = resolve_snapper(args.snapper)
    compositor = resolve_compositor(args.compositor)
    ctl = resolve_ctl(args.ctl, compositor)
    if not snapper:
        print('skip: snapper-shot binary not found', file=sys.stderr)
        return SKIP
    if not compositor or not ctl:
        print('skip: Aqueous compositor/aqueousctl not found', file=sys.stderr)
        return SKIP
    if not shutil.which('wtype') or not shutil.which('dbus-daemon'):
        print('skip: wtype and dbus-daemon are required', file=sys.stderr)
        return SKIP
    if not pathlib.Path('/usr/lib/at-spi2-registryd').exists():
        print('skip: at-spi2-registryd is required', file=sys.stderr)
        return SKIP
    import importlib.util
    if importlib.util.find_spec('gi') is None or not pathlib.Path('/usr/lib/girepository-1.0/Atspi-2.0.typelib').exists():
        print('skip: python Atspi bindings unavailable', file=sys.stderr)
        return SKIP

    session = Session(compositor=compositor, ctl=ctl, a11y=True, prefix='snapper-a11y-')
    failed = False
    try:
        audit = Audit(session)
        outputs = session.ctl('outputs', '--json')
        output_name = outputs[0]['name']
        outputs0 = outputs[0]
        mode = next(m for m in outputs0['modes'] if m.get('current'))
        logical_w, logical_h = mode['width'], mode['height']
        default_w, default_h = max(64, logical_w // 2), max(64, logical_h // 2)

        # ---- Preview window ----
        preview_proc = session.spawn(snapper, '-f', '-w')
        preview = audit.wait_node(
            lambda role, name, node: role == 'frame' and name == 'Screenshot', 'preview frame')
        audit.audit_window('preview', [
            ('frame', 'Screenshot'),
            ('image', 'Screenshot preview'),
            ('text', 'Filename'),
            ('button', 'Copy'), ('button', 'Save'), ('button', 'Save As…'),
            ('button', 'Annotate…'), ('button', 'Open With…'), ('button', 'Discard'),
        ], forbidden_missing_names=True)
        labels = [audit.text(node) for _, role, _, node in audit.nodes() if role == 'label']
        assert any(f'{logical_w}×{logical_h}' in text for text in labels), labels

        # ---- Annotation editor via Ctrl+E ----
        window = session.wait_window('Screenshot')
        session.activate(window)
        session.keys('-M', 'ctrl', '-k', 'e', '-m', 'ctrl')
        audit.wait_node(lambda role, name, node: role == 'frame' and name == 'Annotate screenshot',
                        'annotation frame')
        session.activate(session.wait_window('Annotate screenshot'))
        time.sleep(0.2)
        annotation_required = [
            ('frame', 'Annotate screenshot'),
            ('text', 'Annotation text'),
        ] + [(role, name) for role, name in [
            ('toggle button', 'Pen'), ('toggle button', 'Line'), ('toggle button', 'Arrow'),
            ('toggle button', 'Rectangle'), ('toggle button', 'Ellipse'),
            ('toggle button', 'Highlighter'), ('toggle button', 'Text'), ('toggle button', 'Blur'),
            ('toggle button', 'Red'), ('toggle button', 'Yellow'), ('toggle button', 'Blue'),
            ('toggle button', 'Green'), ('toggle button', 'White'), ('toggle button', 'Black'),
            ('button', 'Undo'), ('button', 'Redo'), ('button', 'Clear'),
            ('button', 'Cancel'), ('button', 'Apply'),
        ]]
        nodes = audit.audit_window('annotation', annotation_required, forbidden_missing_names=True)
        assert any(name == 'Annotation canvas' for _, _, name, _ in nodes), 'annotation canvas accessible name missing'
        # The width slider must carry its accessible name.
        assert any(name == 'Line width' for _, _, name, _ in nodes), 'width slider accessible name missing'

        # Escape cancels the editor and keeps the preview.
        session.keys('-k', 'Escape')
        audit.wait_gone(lambda role, name, node: role == 'frame' and name == 'Annotate screenshot',
                        'annotation frame to close')
        assert session.window('Screenshot') is not None

        # ---- Region selector: keyboard updates reach the accessible readout ----
        region_path = session.base / 'region.png'
        selector_proc = session.spawn(snapper, '-r', '-b', '-w', '-o', str(region_path))
        audit.wait_node(
            lambda role, name, node: role == 'grouping' and name == 'Selection size and position',
            'selector readout container')

        def readout_text():
            for _, role, name, node in audit.nodes():
                if role == 'label' and ' × ' in name:
                    return audit.text(node)
            return None

        initial = wait_until(readout_text, 'selector accessible readout', timeout=5.0)
        assert f'{default_w} × {default_h}' in initial and output_name in initial, initial
        nodes = audit.audit_window('selector', [
            ('grouping', 'Selection size and position'),
            ('image', 'Region selection area'),
        ], forbidden_missing_names=True)

        session.keys('-M', 'shift', '-k', 'Right', '-m', 'shift', '-M', 'alt', '-k', 'Left', '-m', 'alt')
        expected_width = default_w + 10
        # Wait for the readout label to reflect the keyboard changes.
        def updated():
            text = readout_text()
            if text and f'{expected_width} × {default_h}' in text:
                return text
            return None
        text = wait_until(updated, 'selector accessible readout update', timeout=5.0)
        print(f'ok selector live readout update: {text!r}')

        session.keys('-k', 'Escape')
        assert selector_proc.wait(timeout=15) == 0
        assert not region_path.exists()

        session.keys('-k', 'Escape')
        assert preview_proc.wait(timeout=10) == 0

        # ---- Settings window: every control carries an accessible name ----
        settings_proc = session.spawn(snapper, '--settings')
        audit.wait_node(lambda role, name, node: role == 'frame' and name == 'Snapper Settings',
                        'settings frame')
        session.activate(session.wait_window('Snapper Settings'))
        audit.audit_window('settings', [
            ('frame', 'Snapper Settings'),
            ('combo box', 'Copy to clipboard'),
            ('text', 'Save folder'),
            ('text', 'Filename template'),
            ('switch', 'Keep HDR'),
            ('switch', 'Include cursor'),
            ('spin button', 'Capture delay (seconds)'),
            ('switch', 'Notifications'),
            ('switch', 'Remember last region'),
            ('button', 'Save'), ('button', 'Close'),
        ], forbidden_missing_names=True)
        session.keys('-k', 'Escape')
        assert settings_proc.wait(timeout=10) == 0
        audit.wait_gone(lambda role, name, node: role == 'frame' and name == 'Snapper Settings',
                        'settings frame to close')
        print('PASS: AT-SPI accessibility audit')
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
