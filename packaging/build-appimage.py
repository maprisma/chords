#!/usr/bin/env python3
"""The Maprisma Chords AppImage (after Maprisma Launcher's packaging/build-appimage.py), made from the release tarball (tools/build-release.py):
dist/Maprisma-Chords-<version>-x86_64.AppImage and its SHA-256.

The AppDir holds the tarball's app/ as usr/lib/maprisma-chords, its share/ files as usr/share, and at the
top the desktop entry, the icon and an AppRun that starts usr/lib/maprisma-chords/maprisma-chords. appimagetool and
its runtime are pinned, checked files (no download while building):

    packaging/build-appimage.py [--tool <appimagetool>] [--runtime <runtime-x86_64>]

defaults ~/Applications/appimagetool-1.9.1-x86_64.AppImage and
~/Applications/appimage-runtime-20251108-x86_64 (AppImage/type2-runtime release 20251108).

The AppDir and the AppImage are made by packaging/appimage.py, a byte-identical copy of
maprisma-kit-rs tools/appimage.py (never edit it here: the kit's tools/check-appimage.py compares the
copies, `--write` refreshes them); this script only gives it the app's own values.
"""
import argparse
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(Path(__file__).resolve().parent))
sys.dont_write_bytecode = True  # no packaging/__pycache__ from the import below
import appimage  # noqa: E402  (packaging/appimage.py)

APP_ID = 'com.maprisma.Chords'
SLUG = 'maprisma-chords'
FILE = 'Maprisma-Chords'


def main():
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument('--tool', type=Path, help='appimagetool (default: the pinned, checked one)')
    parser.add_argument('--runtime', type=Path, help='type2 runtime (default: the pinned, checked one)')
    args = parser.parse_args()
    sys.path.insert(0, str(ROOT / 'tools'))
    ver = __import__('importlib').import_module('build-release').version()
    dist = ROOT / 'dist'
    archive = dist / f'{SLUG}-{ver}-x86_64.tar.gz'
    if not archive.is_file():
        sys.exit(f'{archive} is missing: tools/build-release.py first')
    out = dist / f'{FILE}-{ver}-x86_64.AppImage'
    try:
        digest = appimage.from_tarball(archive, APP_ID, out, tool=args.tool, runtime=args.runtime)
    except appimage.AppImageError as error:
        sys.exit(f'Error: {error}')
    print(f'\n{out}\nsha256 {digest}')


if __name__ == '__main__':
    main()
