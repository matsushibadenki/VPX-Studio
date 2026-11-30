"""Build VPX Studio and bundle its ThreeX helper for macOS."""

import argparse
import json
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
        bundled_resources = contents / "Resources" / resources.name
        shutil.copytree(resources, bundled_resources)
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
            for code in (helper, app):
                subprocess.run(["codesign", "--force", "--sign", args.sign, "--options", "runtime", code], check=True)
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
        verify_bundled_bridge(helper, root / "Tests/VPXStudioTests/Fixtures")
        if destination.exists():
            raise FileExistsError(destination)
        app.rename(destination)
    print(destination)


if __name__ == "__main__":
    main()
