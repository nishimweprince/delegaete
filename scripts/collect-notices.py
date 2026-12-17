"""Collect third-party license files for the app and source-release review."""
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
listed = subprocess.check_output(
    ["pnpm", "--dir", str(companion), "list", "--prod", "--depth", "Infinity", "--json"], text=True
)
visited = set()
def visit(node, name=None):
    path = node.get("path")
    version = node.get("version")
    if name and path and version:
        key = (name, version)
        if key not in visited:
            visited.add(key)
            collect("npm/" + name.replace("/", "__") + "/" + version, Path(path))
    for collection in ("dependencies", "optionalDependencies"):
        for dependency, item in node.get(collection, {}).items():
            visit(item, dependency)

for package in json.loads(listed):
    visit(package)
for name in ("NOTICE", "LICENSE"):
    shutil.copyfile(repo / name, output / name)
