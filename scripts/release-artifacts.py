"""Write the committed source archive and its local release metadata."""
import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import subprocess
from tempfile import TemporaryDirectory


REPO = Path(__file__).resolve().parents[1]
PROJECT = "apps/macos/Delegaete.xcodeproj/project.pbxproj"
INPUTS = (
    "apps/companion/pnpm-lock.yaml",
    "apps/macos/Package.resolved",
    "apps/macos/Delegaete.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved",
    "packages/DelegaeteKit/Package.resolved",
    "packages/DelegaeteKit/Sources/WhisperBridge/native/CMakeLists.txt",
    "packages/DelegaeteKit/Sources/WhisperBridge/LocalModels.swift",
    "scripts/setup-mlx.sh",
)


def git(*args):
    return subprocess.check_output(["git", *args], cwd=REPO)


def project_setting(project, key):
    versions = set(re.findall(rf'\b{key}\s*=\s*"?([0-9]+(?:\.[0-9]+){{1,2}})"?\s*;', project))
    if len(versions) != 1:
        raise ValueError(f"Expected a single {key} in the committed Xcode project.")
    return versions.pop()


def file_hash(path):
    with path.open("rb") as stream:
        digest = hashlib.sha256()
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("commit")
    parser.add_argument("--app", type=Path)
    parser.add_argument("--dmg", type=Path)
    args = parser.parse_args()
    if (args.app is None) != (args.dmg is None):
        parser.error("Pass both --app and --dmg for a release manifest.")

    commit = git("rev-parse", "--verify", "--end-of-options", args.commit + "^{commit}").decode().strip()
    project = git("show", f"{commit}:{PROJECT}").decode()
    version = project_setting(project, "MARKETING_VERSION")
    minimum_macos = project_setting(project, "MACOSX_DEPLOYMENT_TARGET")
    checksums = {path: hashlib.sha256(git("show", f"{commit}:{path}")).hexdigest() for path in INPUTS}
    manifest = {"version": version, "commit": commit, "architecture": "arm64",
                "minimumMacOS": minimum_macos, "sha256": checksums}
    manifest_name = "source-manifest.json"

    artifacts = REPO / "artifacts"
    artifacts.mkdir(exist_ok=True)
    archive_name = f"delegaete-{version}-source.tar.gz"
    with TemporaryDirectory(dir=artifacts) as staging:
        stage = Path(staging)
        archive = stage / archive_name
        subprocess.run(["git", "archive", "--format=tar.gz", f"--prefix=delegaete-{version}/",
                        f"--output={archive}", commit], cwd=REPO, check=True)
        checksums[f"artifacts/{archive_name}"] = file_hash(archive)

        if args.app is not None:
            with (args.app / "Contents/Info.plist").open("rb") as stream:
                metadata = plistlib.load(stream)
            if (metadata.get("CFBundleShortVersionString"), metadata.get("LSMinimumSystemVersion")) != (version, minimum_macos):
                raise ValueError("App version or minimum macOS differs from the committed Xcode project.")
            manifest["xcode"] = subprocess.check_output(["xcodebuild", "-version"], text=True).strip()
            dmg_path = args.dmg.resolve().relative_to(REPO).as_posix()
            dmg_hash = file_hash(args.dmg)
            checksums[dmg_path] = dmg_hash
            checksum = stage / (args.dmg.name + ".sha256")
            checksum.write_text(f"{dmg_hash}  {args.dmg.name}\n", encoding="utf-8")
            checksum.replace(args.dmg.with_name(checksum.name))
            manifest_name = "release-manifest.json"

        report = stage / manifest_name
        report.write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        archive.replace(artifacts / archive.name)
        report.replace(artifacts / report.name)
    print(f"Wrote artifacts/{archive_name} and artifacts/{manifest_name}")


if __name__ == "__main__":
    main()
