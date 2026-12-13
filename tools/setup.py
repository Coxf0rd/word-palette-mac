#!/usr/bin/env python3
"""Build a user-local Word Palette installation. Never edit Word preferences."""
from __future__ import annotations

import argparse
import hashlib
import json
import os
from pathlib import Path
import platform
import plistlib
import pwd
import re
import shutil
import stat
import subprocess
import sys
import sysconfig
from zipfile import ZipFile

ROOT = Path(__file__).resolve().parents[1]
SRC = ROOT / "src"
PRODUCT = "word-palette-mac"
VERSION = "2.0.0"
RECEIPT = ".word-palette.json"
TEMPLATE_SHA256 = "ce32f41842f5c4f65c1ecb09323aa9a25d6089a94de36b33fbfe0b9258c703ed"
SCRIPTS = "Library/Application Scripts/com.microsoft.Word"
STARTUP = "Library/Group Containers/UBF8T346G9.Office/User Content.localized/Startup.localized/Word"


class InstallError(Exception):
    pass


def require(condition, message):
    if not condition:
        raise InstallError(message)


def digest(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def run(*args):
    subprocess.run([str(x) for x in args], check=True, stdin=subprocess.DEVNULL)


def check_word_closed(sandbox):
    if not sandbox:
        state = subprocess.run(["/usr/bin/pgrep", "-x", "Microsoft Word"], stdout=subprocess.DEVNULL)
        require(state.returncode == 1, "Сохраните документы, завершите Word (⌘Q) и повторите.")


def preflight(home):
    require(sys.platform == "darwin" and int(platform.mac_ver()[0].split(".")[0]) >= 13,
            "Нужна macOS 13 или новее.")
    arch = platform.machine()
    require(arch in {"arm64", "x86_64"} and not sysconfig.get_config_var("Py_GIL_DISABLED"),
            "Нужен обычный CPython для Apple Silicon или Intel.")
    require(sys.implementation.name == "cpython" and (3, 11) <= sys.version_info[:2] <= (3, 15),
            "Нужен CPython 3.11–3.15 с pip.")
    compiler = subprocess.check_output(["/usr/bin/swiftc", "--version"], text=True)
    parsed = re.search(r"Swift version (\d+)\.(\d+)", compiler)
    require(parsed and tuple(map(int, parsed.groups())) >= (5, 9),
            "Обновите Command Line Tools: нужен Swift 5.9 или новее.")
    require(re.search(r"Target: " + arch + r"-apple-macos", compiler),
            "Архитектуры Python и Swift не совпадают. Запустите установку без Rosetta.")
    for base in (Path("/Applications"), home / "Applications"):
        info = base / "Microsoft Word.app/Contents/Info.plist"
        if info.is_file():
            word = plistlib.loads(info.read_bytes())
            if word.get("CFBundleIdentifier") == "com.microsoft.Word":
                version = word.get("CFBundleShortVersionString", "")
                require(version.startswith("16."), "Нужен настольный Microsoft Word 16.x.")
                print(f"Word {version} · {arch} · Python {platform.python_version()}", flush=True)
                return
    raise InstallError("Установите Microsoft Word в /Applications или ~/Applications.")


def check_source():
    template = SRC / "WordPalette.dotm"
    require(digest(template) == TEMPLATE_SHA256, "Контрольная сумма шаблона не совпала.")
    with ZipFile(template) as z:
        require(z.testzip() is None and z.read("customUI/customUI.xml") == (SRC / "ribbon.xml").read_bytes(),
                "Неверный шаблон. Скачайте полный выпуск заново.")


def build(stage, wheelhouse):
    runtime = stage / "WordPalette"
    runtime.mkdir()
    engine = runtime / "engine"
    pip = [sys.executable, "-IB", "-m", "pip", "--isolated", "--disable-pip-version-check",
           "--no-cache-dir", "install", "--no-compile", "--no-deps", "--only-binary=:all:",
           "--require-hashes", "--target", engine, "-r", ROOT / "requirements-mac.txt"]
    if wheelhouse:
        pip += ["--no-index", "--find-links", wheelhouse]
    else:
        pip += ["--index-url", "https://pypi.org/simple"]
    run(*pip)
    for name in ("analyze_palette.py", "extract_invert.py"):
        shutil.copyfile(SRC / "engine" / name, engine / name)
    (runtime / "python-path").write_text(str(Path(sys.executable).resolve()), encoding="utf-8")
    bundle = runtime / "WordPalette.app"
    binary = bundle / "Contents/MacOS/WordPalette"
    binary.parent.mkdir(parents=True)
    shutil.copyfile(SRC / "Info.plist", bundle / "Contents/Info.plist")
    run("/usr/bin/swiftc", "-O", "-framework", "AppKit", SRC / "word_menu_panel.swift", "-o", binary)
    run("/usr/bin/codesign", "--force", "--sign", "-", bundle)
    run("/usr/bin/codesign", "--verify", "--strict", bundle)
    run(binary, "--self-test")
    for name in ("WordPalette.applescript", "WordPalette.dotm"):
        shutil.copyfile(SRC / name, stage / name)
    (runtime / RECEIPT).write_text(json.dumps(inventory(paths_in(stage)), sort_keys=True), encoding="utf-8")


def paths_in(scripts, startup=None):
    return (scripts / "WordPalette", scripts / "WordPalette.applescript",
            (startup or scripts) / "WordPalette.dotm")


def inventory(paths):
    runtime, bridge, template = paths
    require(all(p.is_file() and not p.is_symlink() for p in (bridge, template)) and
            runtime.is_dir() and not runtime.is_symlink(), "Найдены неполные или чужие файлы Word Palette.")
    items = {}
    for item in runtime.rglob("*"):
        if item == runtime / RECEIPT:
            continue
        kind = item.lstat().st_mode
        require(stat.S_ISREG(kind) or stat.S_ISDIR(kind), f"Посторонняя ссылка или специальный файл: {item}")
        items[item.relative_to(runtime).as_posix()] = digest(item) if stat.S_ISREG(kind) else "dir"
    return {"package": PRODUCT, "files": items, "bridge": digest(bridge), "template": digest(template)}


def verify_existing(paths):
    for path in paths:
        require(not path.is_symlink(), f"Обнаружена символическая ссылка: {path}")
    if not any(path.exists() for path in paths):
        return False
    receipt = paths[0] / RECEIPT
    require(not receipt.is_symlink() and receipt.is_file() and receipt.stat().st_size < 1024 * 1024,
            "Уже есть одноимённые файлы без квитанции этой установки. Замена отменена.")
    expected = json.loads(receipt.read_text(encoding="utf-8"))
    require(expected == inventory(paths), "Файлы установки изменены. Проверьте их вручную: замена отменена.")
    return True


def safe_directory(home, relative):
    dest = home
    for part in Path(relative).parts:
        dest /= part
        require(not dest.is_symlink() and (not dest.exists() or dest.is_dir()),
                f"Небезопасный путь установки: {dest}")
    return dest


def deploy(home, *, remove=False, sandbox=False, wheelhouse=None):
    check_word_closed(sandbox)
    scripts = safe_directory(home, SCRIPTS)
    startup = safe_directory(home, STARTUP)
    targets = paths_in(scripts, startup)
    stage = scripts / ".WordPalette-install"
    require(not stage.is_symlink() and not stage.exists(),
            f"Другая или прерванная установка. Проверьте каталог: {stage}")
    installed = verify_existing(targets)
    if remove and not installed:
        print("Word Palette уже удалена.")
        return
    if not remove:
        preflight(home)
        check_source()
        scripts.mkdir(parents=True, exist_ok=True)
        startup.mkdir(parents=True, exist_ok=True)
    # Exclusive staging directory. Never replace a live item before all tests pass.
    stage.mkdir(mode=0o700)
    kept, placed = [], []
    clean = True
    try:
        if not remove:
            build(stage, wheelhouse)
            verify_existing(paths_in(stage))
        check_word_closed(sandbox)
        require(verify_existing(targets) == installed, "Состояние изменилось во время сборки.")
        old = stage / "previous"
        old.mkdir()
        if installed:
            for path in reversed(targets):
                backup = old / path.name
                path.rename(backup)
                kept.append((backup, path))
        if not remove:
            for path in targets:
                source = stage / path.name
                source.rename(path)
                placed.append((path, source))
            verify_existing(targets)
    except BaseException:
        clean = False
        for path, source in reversed(placed):
            path.rename(source)
        for backup, path in reversed(kept):
            backup.rename(path)
        clean = True
        raise
    finally:
        if clean:
            shutil.rmtree(stage)
        else:
            print(f"Резервные файлы оставлены в {stage}", file=sys.stderr)
    print("Word Palette удалена." if remove else
          f"Word Palette {VERSION} установлена. Откройте Word → Главная → Палитра.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=("install", "remove"))
    parser.add_argument("--wheelhouse", type=Path, help="Local directory of verified Pillow wheels")
    parser.add_argument("--sandbox", type=Path, help="Isolated packaging tests only. Never targets Word.")
    args = parser.parse_args()
    require(os.geteuid() != 0, "Запускайте установку от своего имени, без sudo.")
    os.umask(0o077)
    home = Path(pwd.getpwuid(os.getuid()).pw_dir).resolve()
    if args.sandbox:
        root = args.sandbox.resolve(strict=True)
        require(root != home and not root.is_relative_to(home / "Library") and root.is_dir()
                and root.name.startswith("WordPalette-test-") and root.stat().st_uid == os.getuid()
                and not (root / "Library").is_symlink(), "Нужен отдельный каталог теста WordPalette-test-*.")
        home = root
    if args.wheelhouse is not None:
        args.wheelhouse = args.wheelhouse.resolve(strict=True)
        require(args.wheelhouse.is_dir(), "Не найдена папка wheel.")
    deploy(home, remove=args.action == "remove", sandbox=bool(args.sandbox), wheelhouse=args.wheelhouse)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, InstallError, subprocess.CalledProcessError) as error:
        print(f"Word Palette: {error}", file=sys.stderr)
        sys.exit(1)
