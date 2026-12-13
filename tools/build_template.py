#!/usr/bin/env python3
"""Add the ribbon to an empty, locally compiled Word Palette VBA template.

Developer utility, not run by the installer. Does not remove personal paths
from the VBA project; its output belongs in the ignored local dist directory.
"""
import argparse
import hashlib
from pathlib import Path
from xml.etree import ElementTree as ET
from zipfile import ZipFile, ZIP_DEFLATED

ROOT = Path(__file__).resolve().parents[1]
REL = b'<Relationship Id="wpColorsRibbon" Type="http://schemas.microsoft.com/office/2006/relationships/ui/extensibility" Target="customUI/customUI.xml"/>'
cli = argparse.ArgumentParser(description=__doc__)
cli.add_argument("template", type=Path)
args = cli.parse_args()
with ZipFile(args.template) as archive:
    entries = {name: archive.read(name) for name in archive.namelist()}

vba = entries["word/vbaProject.bin"]
if not all(key in vba for key in (b"WordPaletteOnAction", b"EditSelectedPicture", b"WordPaletteCommands")):
    raise SystemExit("Compile the WordPaletteCommands module in Word first.")
if b"application/vnd.ms-word.template.macroEnabledTemplate.main+xml" not in entries["[Content_Types].xml"]:
    raise SystemExit("Expected a Word macro-enabled template (.dotm).")
doc = ET.fromstring(entries["word/document.xml"])
if doc.find(".//{*}t") is not None or any(k.startswith("word/media/") for k in entries):
    raise SystemExit("Use a new empty template, not a document with data.")
rels = entries["_rels/.rels"]
if b"/ui/extensibility" in rels:
    raise SystemExit("Use a new template with no other ribbon customizations.")
entries["_rels/.rels"] = rels.replace(b"</Relationships>", REL + b"</Relationships>")
if entries["_rels/.rels"].count(REL) != 1:
    raise SystemExit("The ribbon relationship could not be added.")
entries["customUI/customUI.xml"] = (ROOT / "src/ribbon.xml").read_bytes()
for name, data in entries.items():
    if name.endswith((".rels", ".xml")):
        ET.fromstring(data)

target = ROOT / "dist/WordPalette.dotm"
target.parent.mkdir(exist_ok=True)
with ZipFile(target, "x", ZIP_DEFLATED) as out:
    for name in sorted(entries):
        out.writestr(name, entries[name])
print(target, hashlib.sha256(target.read_bytes()).hexdigest())
print("Local test only. The VBA metadata may contain personal paths. Do not publish this file.")
