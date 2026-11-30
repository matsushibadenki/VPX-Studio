"""Convert an embedded GLB to a VPX Studio scene using a local ThreeX checkout."""
import argparse
import json
from pathlib import Path
import subprocess
import tempfile

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("--threex", type=Path, default=Path("/Users/Shared/Program/Tauri/ThreeX"))
parser.add_argument("--release", action="store_true")
parser.add_argument("--build-only", action="store_true")
parser.add_argument("input", type=Path, nargs="?")
parser.add_argument("output", type=Path, nargs="?")
args = parser.parse_args()
if not args.build_only and (args.input is None or args.output is None or not args.output.name.endswith(".threex.json")):
    parser.error("Output filename must end in .threex.json")
root = Path(__file__).resolve().parent
checkout = args.threex.resolve()
with tempfile.TemporaryDirectory() as temporary:
    manifest = Path(temporary) / "Cargo.toml"
    manifest.write_text(
        '[package]\nname = "vpx-threex-import"\nversion = "0.1.0"\nedition = "2024"\n'
        '[[bin]]\nname = "vpx-threex-import"\n'
        f'path = {json.dumps(str(root / "threex-import/main.rs"))}\n'
        '[dependencies]\n'
        'gltf = { version = "1.4.1", default-features = false, features = ["utils", "extensions", "KHR_materials_unlit", "KHR_lights_punctual"] }\n'
        'serde = { version = "1", features = ["derive"] }\n'
        'serde_json = "1"\nbase64 = "0.22"\nglam = "0.30"\n'
        f'threex-core = {{ path = {json.dumps(str(checkout / "crates/core"))} }}\n'
        f'threex-storage = {{ path = {json.dumps(str(checkout / "crates/storage"))} }}\n'
    )
    target = root.parent / ".build/threex"
    profile = ["--release"] if args.release else []
    subprocess.run([
        "cargo", "build", "--offline", "--quiet", "--manifest-path", str(manifest),
        "--target-dir", str(target), *profile
    ], check=True)
    bridge = target / ("release" if args.release else "debug") / "vpx-threex-import"
    if args.build_only:
        print(bridge)
    else:
        geometry = subprocess.check_output([str(bridge), str(args.input.resolve())])
        with args.output.open("xb") as output:
            output.write(geometry)
