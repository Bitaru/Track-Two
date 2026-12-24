# /// script
# requires-python = ">=3.11"
# dependencies = ["dmgbuild==2.0.0"]
# ///

import argparse
import filecmp
import re
import sys
from pathlib import Path

import dmgbuild
from ds_store import DSStore
from mac_alias import Alias


APP_NAME = "Track Two.app"
VOLUME_NAME = "Track Two"
BACKGROUND_NAME = ".background.tiff"
WINDOW_POSITION = (100, 100)
# Finder includes its title bar in these bounds, unlike the icon coordinates.
WINDOW_SIZE = (680, 408)
ICON_SIZE = 112
TEXT_SIZE = 14
ICON_LOCATIONS = {APP_NAME: (188, 188), "Applications": (492, 188)}
HIDDEN_CHROME = (
    "ShowStatusBar", "ShowTabView", "ShowToolbar", "ShowPathbar",
    "ShowSidebar", "ContainerShowSidebar", "PreviewPaneVisibility",
)


def require(condition, message):
    if not condition:
        raise ValueError(message)


def regular_file(path):
    return path.is_file() and not path.is_symlink()


def build(app, background, output):
    require(all(p.is_absolute() for p in (app, background, output)),
            "build paths must be absolute")
    require(app.name == APP_NAME and app.is_dir() and not app.is_symlink(),
            f"expected a directory named {APP_NAME}")
    icon = app / "Contents/Resources/Intercom.icns"
    require(not (app / "Contents").is_symlink() and not icon.parent.is_symlink()
            and regular_file(icon), "missing or symlinked application icon")
    require(background.suffix == ".png" and regular_file(background),
            "background must be a regular PNG file")
    retina = background.with_name(background.stem + "@2x.png")
    require(regular_file(retina), "missing or symlinked @2x background")
    scales = re.compile(re.escape(background.stem) + r"@\d+x\.png$")
    require({p.name for p in background.parent.iterdir() if scales.fullmatch(p.name)}
            == {retina.name}, "unexpected background scale variants")
    require(output.suffix == ".dmg", "output must end in .dmg")

    dmgbuild.build_dmg(str(output), VOLUME_NAME, settings={
        "format": "UDZO",
        "filesystem": "HFS+",
        "files": [str(app)],
        "symlinks": {"Applications": "/Applications"},
        "icon": str(icon),
        "background": str(background),
        # Leave extension display to Finder. SetFile would alter the signed app.
        "window_rect": (WINDOW_POSITION, WINDOW_SIZE),
        "icon_locations": ICON_LOCATIONS,
        "icon_size": ICON_SIZE,
        "text_size": TEXT_SIZE,
        "label_pos": "bottom",
        "default_view": "icon-view",
        "show_status_bar": False,
        "show_tab_view": False,
        "show_toolbar": False,
        "show_pathbar": False,
        "show_sidebar": False,
    }, lookForHiDPI=True)


def verify(mountpoint):
    require(mountpoint.is_dir(), "mountpoint is not a directory")
    entries = {p.name for p in mountpoint.iterdir()}
    expected = {APP_NAME, "Applications", ".DS_Store", ".VolumeIcon.icns", BACKGROUND_NAME}
    require(entries == expected, f"unexpected image contents: {sorted(entries ^ expected)}")
    app = mountpoint / APP_NAME
    require(app.is_dir() and not app.is_symlink(), "application is not a directory")
    applications = mountpoint / "Applications"
    require(applications.is_symlink() and applications.readlink() == Path("/Applications"),
            "Applications is not a symlink to /Applications")
    for name in (".DS_Store", ".VolumeIcon.icns", BACKGROUND_NAME):
        require(regular_file(mountpoint / name), f"{name} is not a regular file")
    icon = app / "Contents/Resources/Intercom.icns"
    require(not (app / "Contents").is_symlink() and not icon.parent.is_symlink()
            and regular_file(icon), "missing or symlinked application icon")
    require(filecmp.cmp(mountpoint / ".VolumeIcon.icns", icon, shallow=False),
            "volume icon differs from application icon")

    with DSStore.open(str(mountpoint / ".DS_Store"), "r") as store:
        require(store["."]["icvl"] == (b"type", b"icnv"), "Finder is not in icon view")
        window = store["."]["bwsp"]
        bounds = f"{{{{{WINDOW_POSITION[0]}, {WINDOW_POSITION[1]}}}, {{{WINDOW_SIZE[0]}, {WINDOW_SIZE[1]}}}}}"
        require(window.get("WindowBounds") == bounds, "incorrect Finder window bounds")
        for key in HIDDEN_CHROME:
            require(window.get(key) is False, f"Finder chrome is visible or missing: {key}")
        view = store["."]["icvp"]
        for key, value in {
            "iconSize": ICON_SIZE, "textSize": TEXT_SIZE, "labelOnBottom": True,
            "arrangeBy": "none", "showIconPreview": False, "showItemInfo": False,
            "scrollPositionX": 0, "scrollPositionY": 0, "backgroundType": 2,
        }.items():
            require(view.get(key) == value, f"incorrect Finder icon view setting: {key}")
        alias = Alias.from_bytes(view["backgroundImageAlias"])
        require(alias.target.filename == BACKGROUND_NAME
                and alias.target.cnid == (mountpoint / BACKGROUND_NAME).stat().st_ino,
                "Finder background does not reference the image artwork")
        for name, location in ICON_LOCATIONS.items():
            require(store[name]["Iloc"] == location, f"incorrect icon position: {name}")


def main():
    parser = argparse.ArgumentParser(description="Build or verify the Track Two Finder installer")
    commands = parser.add_subparsers(dest="command", required=True)
    builder = commands.add_parser("build")
    builder.add_argument("app", type=Path)
    builder.add_argument("background", type=Path)
    builder.add_argument("output", type=Path)
    verifier = commands.add_parser("verify")
    verifier.add_argument("mountpoint", type=Path)
    args = parser.parse_args()
    if args.command == "build":
        build(args.app, args.background, args.output)
    else:
        verify(args.mountpoint)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, KeyError) as error:
        sys.exit(f"installer: {error}")
