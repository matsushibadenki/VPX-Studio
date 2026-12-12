"""Build VPX Studio and bundle its ThreeX and LumaPaint helpers for macOS."""

import argparse
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile


def verify_bundled_bridge(helper, fixtures):
    def import_fixture(name):
        return json.loads(subprocess.check_output([helper, fixtures / name]))

    normals = import_fixture("ThreeXNormals.glb")
    if not any(group.get("normals") and group["material"].get("normalTexture")
               for group in normals["groups"]):
        raise SystemExit("Bundled ThreeX helper did not preserve the fixture's normals and normal map")

    shadows = import_fixture("ThreeXLocalShadows.glb")
    light_kinds = {light["kind"] for light in shadows.get("lights", [])}
    if light_kinds != {"point", "spot"} or not any(
        group["material"]["alphaMode"] == "MASK" for group in shadows["groups"]
    ):
        raise SystemExit("Bundled ThreeX helper did not preserve the local lights and shadow caster")


def build_svg_helper(root):
    target = root / ".build/lumapaint-svg"
    manifest = root / "script/lumapaint-svg/Cargo.toml"
    environment = {**os.environ, "CARGO_TARGET_DIR": str(target)}
    subprocess.run(["cargo", "build", "--locked", "--release", "--manifest-path", str(manifest)],
                   cwd=root, env=environment, check=True)
    host = subprocess.check_output(["rustc", "--print", "host-tuple"], cwd=root, text=True).strip()
    metadata = json.loads(subprocess.check_output([
        "cargo", "metadata", "--locked", "--format-version", "1", "--filter-platform", host,
        "--manifest-path", str(manifest)
    ], cwd=root, env=environment))
    return target / "release/vpx-lumapaint-svg", metadata["packages"]


def copy_svg_notices(packages, destination):
    destination.mkdir()
    notices = []
    for package in packages:
        if not package.get("source"):
            continue
        identifier = f'{package["name"]}-{package["version"]}'
        root = Path(package["manifest_path"]).parent
        files = {item for item in root.iterdir()
                 if item.is_file() and item.name.upper().startswith(("LICENSE", "LICENCE", "COPYING", "NOTICE"))}
        if package.get("license_file"):
            files.add(root / package["license_file"])
        if not files:
            raise SystemExit(f"SVG helper dependency has no license file: {identifier}")
        folder = destination / identifier
        folder.mkdir()
        for item in sorted(files):
            shutil.copy2(item, folder / item.name)
        notices.append(f'{identifier}: {package.get("license") or "see license files"}')
    (destination / "DEPENDENCIES.txt").write_text("\n".join(sorted(notices)) + "\n", encoding="utf-8")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--threex", type=Path, default=Path("/Users/Shared/Program/Tauri/ThreeX"))
    parser.add_argument("--configuration", choices=("debug", "release"), default="release")
    parser.add_argument("--output", type=Path, default=Path("build/VPX Studio.app"))
    parser.add_argument("--sign", metavar="IDENTITY", help="Optional codesign identity")
    args = parser.parse_args()
    root = Path(__file__).resolve().parent.parent
    destination = args.output.resolve()
    if destination.suffix != ".app" or destination.exists():
        parser.error("Choose a new .app destination")

    config = args.configuration
    swift = ["swift", "build", "-c", config, "--product", "VPXStudio"]
    subprocess.run(swift, cwd=root, check=True)
    products = Path(subprocess.check_output(swift + ["--show-bin-path"], cwd=root, text=True).strip())
    bridge_command = [
        sys.executable, str(root / "script/import_threex_glb.py"), "--build-only",
        "--threex", str(args.threex.resolve())
    ]
    if config == "release":
        bridge_command.append("--release")
    bridge = Path(subprocess.check_output(bridge_command, cwd=root, text=True).strip())
    svg_bridge, svg_packages = build_svg_helper(root)
    resources = products / "VPXStudio_VPXStudio.bundle"
    if not resources.is_dir():
        raise SystemExit(f"SwiftPM resource bundle missing: {resources}")

    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".vpx-package-", dir=destination.parent) as staging:
        app = Path(staging) / destination.name
        contents = app / "Contents"
        executables = contents / "MacOS"
        executables.mkdir(parents=True)
        shutil.copy2(products / "VPXStudio", executables / "VPXStudio")
        helper = Path(shutil.copy2(bridge, executables / "vpx-threex-import"))
        svg_helper = Path(shutil.copy2(svg_bridge, executables / svg_bridge.name))
        bundled_resources = contents / "Resources" / resources.name
        shutil.copytree(resources, bundled_resources)
        copy_svg_notices(svg_packages, contents / "Resources" / "LumaPaintSVGNotices")
        shader_paths = ("Contents/Resources/StudioPipeline.metal", "StudioPipeline.metal")
        if not any((bundled_resources / path).is_file() for path in shader_paths):
            raise SystemExit("Metal pipeline source is missing from the bundled resources")
        with (root / "Sources/VPXStudio/StudioInfo.plist").open("rb") as source:
            info = plistlib.load(source)
        info.update(CFBundleExecutable="VPXStudio", CFBundleIdentifier="jp.vpxstudio.studio",
                    CFBundlePackageType="APPL", CFBundleName="VPX Studio",
                    CFBundleShortVersionString="0.1.0", CFBundleVersion="1", LSMinimumSystemVersion="15.0")
        with (contents / "Info.plist").open("wb") as output:
            plistlib.dump(info, output)

        if args.sign:
            for code in (helper, svg_helper, app):
                subprocess.run(["codesign", "--force", "--sign", args.sign, "--options", "runtime", code], check=True)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        verify_bundled_bridge(helper, root / "Tests/VPXStudioTests/Fixtures")
        png = subprocess.check_output([svg_helper], input=(
            b'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 16 9"><rect width="16" height="9"/></svg>'
        ))
        if not png.startswith(b"\x89PNG\r\n\x1a\n"):
            raise SystemExit("Bundled LumaPaint helper did not rasterize SVG")
        if destination.exists():
            raise FileExistsError(destination)
        app.rename(destination)
    print(destination)


if __name__ == "__main__":
    main()
