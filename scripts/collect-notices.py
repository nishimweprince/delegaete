"""Collect third-party license files for the app and source-release review."""
import hashlib
import json
from pathlib import Path
import shutil
import subprocess

repo = Path(__file__).resolve().parents[1]
output = repo / ".build" / "notices"
if output.exists():
    shutil.rmtree(output)
output.mkdir(parents=True)

def collect(label, path):
    destination = output / label
    for source in sorted(path.iterdir()):
        if source.is_file() and source.name.lower().startswith(("license", "copying", "notice", "ofl")):
            destination.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(source, destination / source.name)
    return destination.is_dir()

swift = repo / "packages" / "DelegaeteKit"
lock = json.loads((swift / "Package.resolved").read_text())
checkouts = {path.name.lower(): path for path in (swift / ".build" / "checkouts").iterdir() if path.is_dir()}
for package in lock["pins"]:
    checkout = checkouts.get(package["identity"].lower())
    if checkout:
        collect("swift/" + package["identity"], checkout)

native = repo / ".build" / "whisper" / "_deps" / "whisper-src"
collect("native/whisper.cpp", native)

companion = repo / "apps" / "companion"
# These npm releases omit the LICENSE from radix-ui/primitives at
# fcef0668a5c827e5a4baac405474d75680f9a4eb. The installed Tabs copy matches it.
radix_notice_fallbacks = {
    ("@radix-ui/react-compose-refs", "1.1.2"),
    ("@radix-ui/react-context", "1.1.2"),
    ("@radix-ui/react-direction", "1.1.1"),
    ("@radix-ui/react-id", "1.1.1"),
    ("@radix-ui/react-use-callback-ref", "1.1.1"),
    ("@radix-ui/react-use-layout-effect", "1.1.1"),
}
radix_license = companion / "node_modules/@radix-ui/react-tabs/LICENSE"
radix_checksum = "0e80a2d229d2fd4fc7e8636142ec5d0ff0bc031f14c15b682e2ac01dfd5b5138"
listed = subprocess.check_output(
    ["pnpm", "--dir", str(companion), "list", "--prod", "--depth", "Infinity", "--json"], text=True
)
visited = set()
missing_notices = []
def visit(node, name=None):
    path = node.get("path")
    version = node.get("version")
    if name and path and version:
        key = (name, version)
        if key not in visited:
            visited.add(key)
            label = "npm/" + name.replace("/", "__") + "/" + version
            if not collect(label, Path(path)):
                if (key in radix_notice_fallbacks and radix_license.is_file()
                        and hashlib.sha256(radix_license.read_bytes()).hexdigest() == radix_checksum):
                    destination = output / label
                    destination.mkdir(parents=True, exist_ok=True)
                    shutil.copyfile(radix_license, destination / "LICENSE")
                else:
                    missing_notices.append(f"{name}@{version}")
    for collection in ("dependencies", "optionalDependencies"):
        for dependency, item in node.get(collection, {}).items():
            visit(item, dependency)

for package in json.loads(listed):
    visit(package)
if missing_notices:
    raise SystemExit("Missing license files for installed npm packages: " + ", ".join(sorted(missing_notices)))
for name in ("NOTICE", "LICENSE"):
    shutil.copyfile(repo / name, output / name)
