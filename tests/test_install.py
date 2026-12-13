#!/usr/bin/env python3
"""macOS integration test. Installs ONLY in a new private sandbox."""
import argparse
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tools"))
import setup


def check(ok, label):
    if not ok:
        raise AssertionError(label)
    print("ok:", label, flush=True)


def exercise(root, wheels):
    scripts, startup = root / setup.SCRIPTS, root / setup.STARTUP
    runtime, bridge, template = setup.paths_in(scripts, startup)
    control = scripts / "other-project.applescript"
    scripts.mkdir(parents=True)
    control.write_text("unchanged", encoding="utf-8")
    startup.mkdir(parents=True)
    unrelated = startup / "Unrelated.dotm"
    unrelated.write_bytes(b"untouched")

    def invoke(install=True, ok=True, source=wheels):
        command = "Install.command" if install else "Uninstall.command"
        args = ["/bin/zsh", "-f", ROOT / command, "--sandbox", root]
        if source and install:
            args += ["--wheelhouse", str(source)]
        result = subprocess.run(args, cwd=root, capture_output=True, timeout=300, text=True)
        if (result.returncode == 0) != ok:
            raise AssertionError(result.stdout + result.stderr)
        return result.stdout + result.stderr

    def snapshot():
        return {p.relative_to(root): hashlib.sha256(p.read_bytes()).digest()
                for p in root.rglob("*") if p.is_file()}

    bridge.write_bytes(b"foreign")
    invoke(ok=False)
    invoke(False, False)
    check(bridge.read_bytes() == b"foreign" and not runtime.exists(), "foreign file protected")
    bridge.unlink()
    bridge.symlink_to(control)
    invoke(ok=False)
    check(bridge.is_symlink() and control.read_bytes() == b"unchanged", "symlink refused")
    bridge.unlink()

    invoke()
    check(setup.verify_existing((runtime, bridge, template)), "installed manifest and checksums")
    check(setup.digest(template) == setup.TEMPLATE_SHA256, "released Word template")
    binary = runtime / "WordPalette.app/Contents/MacOS/WordPalette"
    tmp = Path(os.environ.get("TMPDIR", tempfile.gettempdir()))
    start = set(tmp.glob("Palette Check *"))
    setup.run(binary, "--self-test")
    check(set(tmp.glob("Palette Check *")) == start, "self-test removes its temporary files")
    invoke()
    check(setup.verify_existing((runtime, bridge, template)), "repeat installation / update")
    before = snapshot()
    empty = root / "empty wheelhouse"
    empty.mkdir()
    invoke(ok=False, source=empty)
    check(before == snapshot(), "dependency failure leaves working installation intact")
    extra = runtime / "foreign"
    extra.write_bytes(b"do not delete")
    invoke(False, False)
    check(extra.read_bytes() == b"do not delete", "unexpected file protected")
    extra.unlink()
    original = template.read_bytes()
    template.write_bytes(original + b"changed")
    invoke(ok=False)
    invoke(False, False)
    check(template.read_bytes().endswith(b"changed"), "modified template protected")
    template.write_bytes(original)

    # Inject a failure after moving the first old file to the rollback area.
    rename = Path.rename
    def fail(source, dest):
        if source == bridge:
            raise OSError("intentional failure")
        return rename(source, dest)

    with patch.object(Path, "rename", fail):
        try:
            setup.deploy(root, remove=True, sandbox=True)
        except OSError as exc:
            if str(exc) != "intentional failure":
                raise
        else:
            raise AssertionError("fault not triggered")
    check(before == snapshot(), "mid-operation rollback")

    invoke(False)
    invoke(False)
    check(not any(p.exists() for p in (runtime, bridge, template)), "uninstall and repeated uninstall")
    check(control.read_bytes() == b"unchanged" and unrelated.read_bytes() == b"untouched",
          "unrelated files intact")
    check(not (scripts / ".WordPalette-install").exists(), "no stale staging files")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--wheelhouse", type=Path)
    opt = cli.parse_args()
    with tempfile.TemporaryDirectory(prefix="WordPalette-test-имя с пробелами-") as tmp:
        exercise(Path(tmp).resolve(), opt.wheelhouse.resolve() if opt.wheelhouse else None)
