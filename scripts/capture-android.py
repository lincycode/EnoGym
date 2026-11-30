#!/usr/bin/env python3
"""Inspect an isolated emulator and save only the requested evidence."""
import argparse
import os
from pathlib import Path
import re
import subprocess
from uuid import uuid4
import xml.etree.ElementTree as ET

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('serial')
parser.add_argument('name')
parser.add_argument('--screenshot', action='store_true', help='Save a PNG.')
parser.add_argument('--save-hierarchy', action='store_true', help='Save the UI hierarchy as XML.')
parser.add_argument('--output-dir', type=Path, help='Directory for the requested evidence.')
args = parser.parse_args()
if not re.fullmatch(r'emulator-\d+', args.serial):
    parser.error('Use an isolated emulator serial; this helper does not target phones.')
if not re.fullmatch(r'[a-z0-9-]+', args.name):
    parser.error('Use a lowercase capture name with digits or hyphens.')
save_evidence = args.screenshot or args.save_hierarchy
if save_evidence != (args.output_dir is not None):
    parser.error('Use --output-dir together with --screenshot or --save-hierarchy.')
sdk = os.environ.get('ANDROID_HOME') or os.environ.get('ANDROID_SDK_ROOT')
if not sdk:
    parser.error('Set ANDROID_HOME before capturing.')
adb = [str(Path(sdk) / 'platform-tools/adb'), '-s', args.serial]


def run(*command):
    return subprocess.check_output([*adb, *command], timeout=45)


def capture_hierarchy():
    remote_path = f'/sdcard/gymmane-qa-{uuid4().hex}.xml'
    try:
        result = run('shell', 'uiautomator', 'dump', remote_path)
        if b'UI hierchary dumped' not in result and b'UI hierarchy dumped' not in result:
            raise SystemExit('UI capture did not settle; retry after inspecting the emulator state.')
        return run('exec-out', 'cat', remote_path)
    finally:
        run('shell', 'rm', '-f', remote_path)


evidence = {}
if args.save_hierarchy or not save_evidence:
    xml = capture_hierarchy()
    for node in ET.fromstring(xml).iter('node'):
        label = node.get('text') or node.get('content-desc')
        if label and node.get('bounds') != '[0,0][0,0]':
            print(label, node.get('bounds'))
    if args.save_hierarchy:
        evidence['xml'] = xml

if args.screenshot:
    png = run('exec-out', 'screencap', '-p')
    if not png.startswith(b'\x89PNG\r\n\x1a\n'):
        raise SystemExit('Capture did not return a PNG; inspect the emulator before retrying.')
    evidence['png'] = png

for suffix, contents in evidence.items():
    target = args.output_dir / f'{args.name}.{suffix}'
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_bytes(contents)
    print(target)
