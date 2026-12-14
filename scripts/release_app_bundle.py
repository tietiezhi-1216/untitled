"""Validate the app from release CI and re-sign its existing code for distribution."""

import argparse
import hashlib
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile


APP_NAME = "Untitled.app"
ENTITLEMENTS_NAME = "Untitled-DeveloperID.entitlements"
DRIVER_PATH = Path("Contents/Resources/PeripheralAudio/UntitledMicrophone.driver")


def run(*arguments):
    return subprocess.run(arguments, check=True, capture_output=True)


def nested_code(app):
    helpers = app / "Contents/Helpers"
    driver = app / DRIVER_PATH
    if not (helpers / "img2webp").is_file() or not driver.is_dir() or driver.is_symlink():
        raise ValueError("Missing the built app's WebP helper or microphone driver")
    executables = sorted(helpers.iterdir())
    if any(not helper.is_file() or helper.is_symlink() for helper in executables):
        raise ValueError("Expected individual Mach-O executables in Contents/Helpers")
    return executables, driver


def verify_build(app, architecture, sdk):
    helpers, driver = nested_code(app)
    binaries = [app / "Contents/MacOS/Untitled", *helpers, driver / "Contents/MacOS/UntitledMicrophone"]
    for binary in binaries:
        if run("/usr/bin/lipo", "-archs", binary).stdout.decode().split() != [architecture]:
            raise ValueError(f"{binary.name} does not match the verified build architecture {architecture}")
    if sdk:
        subprocess.run(("/bin/bash", Path(__file__).with_name("check-app-sdk.sh"), app, sdk, *binaries), check=True)
    for component in (*helpers, driver):
        run("/usr/bin/codesign", "--verify", "--strict", component)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", app)


def prepare(archive, output, source, source_policy, sha256, architecture, sdk):
    if not re.fullmatch(r"[0-9a-f]{40}", source) or not re.fullmatch(r"[0-9a-f]{64}", sha256):
        raise ValueError("Expected an exact source SHA and the archive SHA-256 from release CI")
    if architecture not in ("arm64", "x86_64"):
        raise ValueError("Expected a supported build architecture from release CI")
    if sdk:
        if not re.fullmatch(r"[0-9]+\.[0-9]+(?:\.[0-9]+)?", sdk) or int(sdk.split(".")[0]) < 26:
            raise ValueError("Expected a macOS 26 or newer build SDK from release CI")
    elif source_policy != "approved" or run("git", "ls-tree", source, "--", "scripts/check-app-sdk.sh").stdout:
        raise ValueError("Missing build SDK from release CI")

    with archive.open("rb") as stream:
        if hashlib.file_digest(stream, "sha256").hexdigest() != sha256:
            raise ValueError("Archive SHA-256 does not match the verified host build")
    if output.exists() or output.is_symlink():
        raise ValueError("Choose a new directory for the verified app")
    info = run("git", "show", f"{source}:Resources/Info.plist").stdout
    entitlements = run("git", "show", f"{source}:Resources/{ENTITLEMENTS_NAME}").stdout
    plistlib.loads(entitlements)
    with tempfile.TemporaryDirectory(prefix=".untitled-verified-", dir=output.parent) as directory:
        staged = Path(directory)
        run("/usr/bin/ditto", "-x", "-k", archive, staged)
        app = staged / APP_NAME
        if (app / "Contents/Info.plist").read_bytes() != info:
            raise ValueError("The archive bundle metadata does not match the release source Info.plist")
        verify_build(app, architecture, sdk)
        (staged / ENTITLEMENTS_NAME).write_bytes(entitlements)
        staged.rename(output)


def signature_metadata(code):
    result = run("/usr/bin/codesign", "--display", "--verbose=2", "--xml", "--entitlements", "-", code)
    identifier = next((line for line in result.stderr.splitlines() if line.startswith(b"Identifier=")), None)
    if not identifier:
        raise ValueError(f"Missing code signing identifier for {code.name}")
    return identifier, plistlib.loads(result.stdout) if result.stdout else None


def resign_nested(code, signing):
    old_metadata = signature_metadata(code)
    run("/usr/bin/codesign", "--force", *signing, "--preserve-metadata=identifier,entitlements", code)
    if signature_metadata(code) != old_metadata:
        raise ValueError(f"Re-signing changed the identifier or entitlements of {code.name}")


def sign(app, entitlements, identity):
    if not re.fullmatch(r"[0-9a-fA-F]{40}", identity):
        raise ValueError("Expected the Developer ID signing certificate fingerprint")
    signing = ("--sign", identity, "--options", "runtime", "--timestamp")
    requirement = f'-R=certificate leaf = H"{identity}"'
    helpers, driver = nested_code(app)
    for component in (*helpers, driver):
        resign_nested(component, signing)
        run("/usr/bin/codesign", "--verify", "--strict", requirement, component)
    run("/usr/bin/codesign", "--force", *signing, "--entitlements", entitlements, app)
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", requirement, app)
    if signature_metadata(app)[1] != plistlib.loads(entitlements.read_bytes()):
        raise ValueError("The signed app's entitlements do not match the release source")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    preparation = commands.add_parser("prepare")
    preparation.add_argument("--archive", type=Path, required=True)
    preparation.add_argument("--output", type=Path, required=True)
    preparation.add_argument("--source", required=True)
    preparation.add_argument("--source-policy", choices=("main", "approved"), required=True)
    preparation.add_argument("--sha256", required=True)
    preparation.add_argument("--architecture", required=True)
    preparation.add_argument("--sdk", required=True)
    signing = commands.add_parser("sign")
    signing.add_argument("--app", type=Path, required=True)
    signing.add_argument("--entitlements", type=Path, required=True)
    signing.add_argument("--identity", required=True)
    args = parser.parse_args()
    try:
        if args.command == "prepare":
            prepare(args.archive, args.output, args.source, args.source_policy, args.sha256, args.architecture, args.sdk)
        else:
            sign(args.app, args.entitlements, args.identity)
    except subprocess.CalledProcessError as error:
        if error.stderr:
            print(error.stderr.decode(errors="replace").strip())
        parser.exit(1, f"Release app {args.command} failed: {error}\n")
    except (OSError, ValueError, plistlib.InvalidFileException) as error:
        parser.exit(1, f"Release app {args.command} failed: {error}\n")


if __name__ == "__main__":
    main()
