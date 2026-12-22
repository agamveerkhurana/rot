"""Build and verify a native bundle. Only a successfully published build has build.json."""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
MIN_OS = "14.2"
TARGET = f"arm64-apple-macosx{MIN_OS}"
BUNDLE = "Rot.app"
EXECUTABLE = "Contents/MacOS/Rot"
SMOKE_FLAGS = (b"--smoke-headless", b"ROT_STATE", b"ROT_CACHE",
               b"ROT_TEST_DRIVE")


def output(*args):
    return subprocess.check_output(args, text=True, stderr=subprocess.STDOUT).strip()


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def digest(data):
    return hashlib.sha256(data).hexdigest()


def fingerprint(value):
    return digest(json.dumps(value, sort_keys=True).encode())


def files(directory):
    require(directory.is_dir() and not directory.is_symlink(), f"Invalid directory: {directory}")
    result = {}
    for path in sorted(directory.rglob("*")):
        require(not path.is_symlink(), f"Unexpected symlink: {path}")
        if path.is_file():
            result[str(path.relative_to(directory))] = digest(path.read_bytes())
    return result


def signing_identity():
    # Resolve the friendly name before caching so a renewed certificate changes the build.
    local = ROOT / ".signing-identity"
    selected = os.environ.get("ROT_SIGNING_IDENTITY") or (local.read_text().strip() if local.exists() else None) or None
    if selected == "-":
        return "-"
    identities = output("security", "find-identity", "-p", "codesigning")
    wanted = selected or "Rot Local Dev"
    matches = [key for key, name in re.findall(r'([A-Fa-f0-9]{40}) "([^"]+)"', identities)
               if wanted in (key, name)]
    if not matches and selected is None:
        return "-"
    require(len(matches) == 1, "Select a unique signing identity by fingerprint or use - for ad hoc.")
    return matches[0]


def local_worker(config):
    if config != "debug":
        return None
    python = Path(os.environ.get("ROT_MLX_PYTHON") or ROOT / ".mlx-venv/bin/python").absolute()
    worker = ROOT / "Sidecar"
    # Without the model itself the worker has nothing to run.
    model = Path.home() / ".cache/huggingface/hub/models--mlx-community--Qwen3-VL-8B-Instruct-4bit/snapshots"
    if not any(model.glob("*/*.safetensors")):
        return None
    if not os.access(python, os.X_OK) or not (worker / "rot_mlx/__main__.py").is_file():
        return None
    return {"python": str(python), "sidecarDirectory": str(worker)}


def inputs(config, identity, worker):
    sources = [Path("Package.swift"), Path("App/Info.plist"), Path("App/Rot.entitlements"),
               Path("App/AppIcon.icns")]
    if Path("Package.resolved").exists():
        sources.append(Path("Package.resolved"))
    for folder, pattern in (("App", "*.swift"), ("Packages", "*.swift"), ("Scripts", "*.sh"),
                            ("Scripts", "*.py"), ("Sidecar/rot_mlx", "*.py")):
        sources.extend(Path(folder).rglob(pattern))
    features = plistlib.loads(Path("App/Info.plist").read_bytes())["RotFeatures"]
    require("ask" in features, "The app requires Ask")
    hashes = {str(path): digest(path.read_bytes()) for path in sources}
    hashes.update({f"Skills/{name}": sha for name, sha in files(Path("Skills")).items()})
    return {
        "configuration": config, "features": features, "target": TARGET, "compiler": output("swift", "--version"),
        "sdk": output("xcrun", "--sdk", "macosx", "--show-sdk-build-version"),
        "signer": identity, "files": hashes,
        "worker": fingerprint(worker) if worker else None,
    }


def compile_product(config):
    command = ["swift", "build", "--disable-sandbox", "--scratch-path", ".build/v2",
               "-c", config, "--triple", TARGET]
    for attempt in range(2):
        result = subprocess.run(command + ["--product", "RotApp"], stdout=subprocess.PIPE,
                                stderr=subprocess.STDOUT, text=True)
        print(result.stdout, flush=True)
        if not result.returncode:
            break
        if attempt or "build service has encountered an internal inconsistency" not in result.stdout:
            result.check_returncode()
    binary = Path(output(*command, "--show-bin-path")) / "RotApp"
    require(os.access(binary, os.X_OK), "Missing Swift product")
    require(output("lipo", "-archs", binary) == "arm64", "Unexpected architecture")
    require(re.search(r"minos\s+" + re.escape(MIN_OS) + r"\s", output("xcrun", "vtool", "-show-build", binary)),
            "Linked minimum OS differs from 14.2")
    data = binary.read_bytes()
    require(all((flag in data) == (config == "debug") for flag in SMOKE_FLAGS),
            "Development switches disagree with build configuration")
    return binary


def verify(bundle):
    subprocess.run(["codesign", "--verify", "--strict", "--deep", bundle], check=True)


def assemble(bundle, binary, build_id, worker, identity):
    executable = bundle / EXECUTABLE
    resources = bundle / "Contents/Resources"
    executable.parent.mkdir(parents=True)
    resources.mkdir()
    shutil.copy(binary, executable)
    info = plistlib.loads(Path("App/Info.plist").read_bytes())
    require(info["LSMinimumSystemVersion"] == MIN_OS, "Minimum OS mismatch in Info.plist")
    info["RotBuild"] = build_id
    shutil.copy("App/AppIcon.icns", resources)
    (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    shutil.copytree("Skills", resources / "Skills")
    if worker:
        (resources / "local-model.json").write_text(json.dumps(worker))
    args = ["codesign", "--force", "--sign", identity]
    if identity != "-":
        args += ["--options", "runtime", "--entitlements", "App/Rot.entitlements"]
    subprocess.run([*args, bundle], check=True)
    verify(bundle)
    if identity != "-":
        requirement = subprocess.check_output(["codesign", "-d", "-r-", bundle], stderr=subprocess.STDOUT)
        require(b"cdhash" not in requirement, "Unstable designated requirement")
    require(output("dwarfdump", "--uuid", executable).split()[1] ==
            output("dwarfdump", "--uuid", binary).split()[1], "Signed executable UUID changed")


def build(base, config):
    bundle, record = base / BUNDLE, base / "build.json"
    previous = record.read_bytes() if record.exists() else b"{}"
    record.unlink(missing_ok=True)
    try:
        cached = json.loads(previous)
    except ValueError:
        cached = {}
    identity, worker = signing_identity(), local_worker(config)
    manifest = inputs(config, identity, worker)
    binary = compile_product(config)
    key = {"inputs": manifest, "product": digest(binary.read_bytes())}
    build_id = f"{config} {fingerprint(key)[:16]}"
    if (isinstance(cached, dict) and cached.get("key") == key and bundle.is_dir()
            and cached.get("output") == files(bundle)):
        verify(bundle)
        current = cached
        print("Using verified cached bundle")
    else:
        current = None
    with tempfile.TemporaryDirectory(dir=base) as directory:
        stage = Path(directory)
        if current is None:
            assemble(stage / BUNDLE, binary, build_id, worker, identity)
            current = {"build": build_id, "key": key, "output": files(stage / BUNDLE)}
        require(inputs(config, identity, local_worker(config)) == manifest
                and digest(binary.read_bytes()) == key["product"], "Inputs changed during build. Retry.")
        (stage / "build.json").write_text(json.dumps(current, indent=2, sort_keys=True) + "\n")
        if (stage / BUNDLE).exists():
            # Keep the last artifact through compilation, signing and verification.
            backup = base / "previous" / BUNDLE
            if bundle.exists():
                if backup.exists():
                    shutil.rmtree(backup)
                backup.parent.mkdir(exist_ok=True)
                bundle.rename(backup)
            try:
                (stage / BUNDLE).rename(bundle)
            except OSError:
                if backup.exists():
                    backup.rename(bundle)
                raise
        (stage / "build.json").replace(record)
    print(f"Verified {build_id} ({'ad hoc' if identity == '-' else 'certificate'}) at {bundle}")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("config", nargs="?", choices=["debug", "release"], default="debug")
    args = parser.parse_args()
    os.chdir(ROOT)
    destination = ROOT / ".build/apps" / args.config
    destination.mkdir(parents=True, exist_ok=True)
    with (ROOT / ".build/apps/.lock").open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        build(destination, args.config)
