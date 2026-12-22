"""Offline packaging regression. Only modifies a disposable native tree."""
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]


def verify_copy(root):
    assert root.resolve() != ROOT and not (root / ".git").exists()
    env = dict(os.environ, ROT_SIGNING_IDENTITY="-", ROT_MLX_PYTHON="/nonexistent")

    def build(config, fail=False):
        result = subprocess.run(["./Scripts/build-app.sh", config], cwd=root, env=env,
                                text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        path = root / ".build/apps" / config / "build.json"
        if fail:
            assert result.returncode and not path.exists(), result.stdout
            assert "deliberate build failure" in result.stdout, result.stdout
            return
        assert not result.returncode, result.stdout
        data = json.loads(path.read_text())
        assert data["key"]["inputs"]["configuration"] == config
        plist = plistlib.loads((root / "App/Info.plist").read_bytes())
        assert data["key"]["inputs"]["features"] == plist["RotFeatures"]
        for key, value in data["output"].items():
            assert hashlib.sha256((path.parent / "Rot.app" / key).read_bytes()).hexdigest() == value
        print(data["build"], "cached" if "verified cached" in result.stdout else "assembled", flush=True)
        return data

    release = root / ".build/apps/release/Rot.app"
    resources = release / "Contents/Resources"
    original = build("release")
    assert not (resources / "local-model.json").exists()
    assert build("release") == original
    debug = build("debug")
    assert debug["key"]["product"] != original["key"]["product"]
    assert build("release") == original
    skill = next((root / "Skills").glob("*/SKILL.md"))
    packaged = resources / skill.relative_to(root)
    before = skill.read_bytes()
    times = skill.stat()
    try:
        skill.write_bytes(before + b"\n")
        os.utime(skill, ns=(times.st_atime_ns, times.st_mtime_ns))
        assert build("release")["build"] != original["build"]
        assert packaged.read_bytes() == skill.read_bytes()
    finally:
        skill.write_bytes(before)
    assert build("release") == original
    packaged.unlink()
    assert build("release") == original and packaged.is_file()
    bad = root / "Packages/RotCore/Sources/BrokenFixture.swift"
    try:
        bad.write_text('#error("deliberate build failure")\n')
        build("release", fail=True)
        subprocess.run(["codesign", "--verify", "--deep", "--strict", release], check=True)
        assert packaged.read_bytes() == skill.read_bytes()
    finally:
        bad.unlink(missing_ok=True)
    assert build("release") == original
    print("PASS packaging, cache invalidation, recovery and retained bundle")


if __name__ == "__main__":
    if not __debug__:
        raise SystemExit("Run without -O so assertions are active.")
    with tempfile.TemporaryDirectory(prefix="Rot build ") as folder:
        root = Path(folder)
        for name in ("App", "Packages", "Scripts", "Sidecar", "Skills", "Tests", "evals"):
            shutil.copytree(ROOT / name, root / name, ignore=shutil.ignore_patterns(
                "node_modules", "__pycache__", ".DS_Store", ".venv", ".pytest_cache"))
        shutil.copy(ROOT / "Package.swift", root)
        # Reuse SDK modules only. No package products, intermediates, app or build record.
        for name in ("ModuleCache.noindex", "SDKExplicitPrecompiledModules", "SDKStatCaches.noindex"):
            path = Path(".build/v2/out") / name
            if (ROOT / path).is_dir():
                (root / path).parent.mkdir(parents=True, exist_ok=True)
                (root / path).symlink_to(ROOT / path)
        verify_copy(root)
