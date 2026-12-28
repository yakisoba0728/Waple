"""Require the packaged app to handle an event and terminate normally, using a disposable home."""
from pathlib import Path
import argparse
import hashlib
import json
import plistlib
import subprocess
import tempfile
import uuid


def check_resources(resources: Path) -> None:
    """Check the inventory referenced by NOTICE against the actual signed bundle."""
    try:
        for name in ("LICENSE", "NOTICE"):
            if not (resources / name).read_text(encoding="utf-8").strip():
                raise RuntimeError(f"empty packaged {name}")
        index = resources / "spec/assets"
        manifest = json.loads((index / "manifest.json").read_text(encoding="utf-8"))
        inventory = json.loads((index / "inventory.json").read_text(encoding="utf-8"))
        if manifest["weVersion"] != inventory["weVersion"]:
            raise RuntimeError("different Wallpaper Engine versions in manifest and inventory")
        expected = next(item["value"] for item in manifest["entries"] if item["id"] == "assets.fileHashes")
        totals = {item["id"]: item["value"] for item in inventory["entries"]}
        assets = resources / "WEAssets"
        files = {file.relative_to(assets).as_posix(): file for file in assets.rglob("*") if file.is_file()}
        if not files or files.keys() != expected.keys() or len(files) != totals["assets.fileCount"]:
            raise RuntimeError("packaged WEAssets file list differs from the inventory")
        total = 0
        for relative, file in files.items():
            data = file.read_bytes()
            total += len(data)
            if hashlib.sha256(data).hexdigest()[:16] != expected[relative]:
                raise RuntimeError(f"packaged WEAssets hash mismatch for {relative}")
        if total != totals["assets.totalBytes"]:
            raise RuntimeError("packaged WEAssets byte count differs from the inventory")
    except (OSError, ValueError, KeyError, TypeError, AttributeError, StopIteration) as error:
        raise RuntimeError(f"missing or invalid packaged notices or inventory: {error}") from error
    print(f"  Verified notices and {len(files)} packaged WEAssets files ({total} bytes).")


def isolated_environment(home: Path) -> dict[str, str]:
    temporary = home / "tmp"
    temporary.mkdir()
    # Keep developer flags, key material and corpus paths out of both executables.
    return {"PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": str(home),
            "CFFIXED_USER_HOME": str(home), "TMPDIR": str(temporary) + "/"}


def check_app(executable: Path, language: str, timeout: float = 20) -> None:
    with tempfile.TemporaryDirectory(prefix="waple-package-smoke-") as directory:
        home = Path(directory).resolve()
        token = str(uuid.uuid4())
        env = isolated_environment(home)
        env.update(WAPLE_PACKAGE_SMOKE_TOKEN=token, WAPLE_PACKAGE_SMOKE_LANGUAGE=language)
        result = subprocess.run([str(executable.resolve()), "--waple-package-smoke",
                                 "-AppleLanguages", f"({language})"],
                                cwd=home, env=env, text=True, capture_output=True, timeout=timeout)
        expected = [f"WAPLE_READY {token} {language}", f"WAPLE_TERMINATED {token}"]
        markers = [line for line in result.stdout.splitlines() if line.startswith("WAPLE_")]
        if result.returncode != 0 or markers != expected:
            raise RuntimeError(f"app smoke failed ({language}, exit={result.returncode}, "
                               f"signals={markers!r})\n{result.stderr[-4000:]}")
        print(f"  Packaged app ({language}) responded and terminated cleanly.")


def check_saver(saver: Path, timeout: float = 20) -> None:
    driver = Path(__file__).resolve().parent / "tests/WapleSaverBundleDriver.m"
    with tempfile.TemporaryDirectory(prefix="waple-saver-host-") as directory:
        root = Path(directory).resolve()
        # CFBundle restricts plug-in languages to those of the host by default. A bare
        # command-line tool only declares English, unlike the system screen saver host.
        contents = root / "SaverBundleHost.app/Contents"
        host = contents / "MacOS/SaverBundleHost"
        host.parent.mkdir(parents=True)
        (contents / "Info.plist").write_bytes(plistlib.dumps({
            "CFBundleExecutable": host.name, "CFBundleIdentifier": f"kr.yaki.savercheck.{uuid.uuid4()}",
            "CFBundlePackageType": "APPL", "CFBundleDevelopmentRegion": "ko",
            "CFBundleAllowMixedLocalizations": True, "CFBundleLocalizations": ["en", "ko"],
        }))
        subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "AppKit", "-framework", "QuartzCore",
                        "-framework", "ScreenSaver", str(driver), "-o", str(host)], check=True)
        for language in ("ko", "en"):
            home = root / language
            home.mkdir()
            result = subprocess.run([str(host), str(saver.resolve()), language, "-AppleLanguages", f"({language})"],
                                    cwd=home, env=isolated_environment(home), text=True,
                                    capture_output=True, timeout=timeout)
            if result.returncode != 0 or "WAPLE_SAVER_BUNDLE_OK" not in result.stdout.splitlines():
                raise RuntimeError(f"screen saver host failed ({language}, exit={result.returncode})\n"
                                   f"{result.stderr[-4000:]}")
            print(f"  Loaded packaged screen saver ({language}) and displayed an isolated snapshot.")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("--resources-only", action="store_true", help="Skip AppKit on headless builders")
    args = parser.parse_args()
    app = args.app.resolve()
    check_resources(app / "Contents/Resources")
    if args.resources_only:
        return
    check_saver(app / "Contents/Resources/Waple.saver")
    for language in ("ko", "en"):
        check_app(app / "Contents/MacOS/Waple", language)


if __name__ == "__main__":
    main()
