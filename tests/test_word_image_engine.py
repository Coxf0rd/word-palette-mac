"""Local regression tests; generate all pixels in an isolated temp folder.

Run: python3 -B tests/test_word_image_engine.py
"""
import json
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import zlib

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "src" / "engine"))
from PIL import Image

import extract_invert as engine
from analyze_palette import color_group


class WordImageEngineTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.source = self.root / "source.bin"
        self.output = self.root / "result.png"
        self.settings = self.root / "settings.json"
        self.rules = {"mode": 0, "invert": True, "tolerance": 20,
                      "replacements": {}, "exact_replacements": {}}
        self.pixels = [(255, 0, 0, 255), (254, 0, 0, 100),
                       (255, 0, 0, 0), (0, 255, 0, 255),
                       (255, 0, 0, 128), (3, 5, 6, 255)]
        self.image = Image.new("RGBA", (3, 2))
        self.image.putdata(self.pixels)
        self.image.save(self.source, "PNG")

    def command(self, name, *args):
        return engine.session(self.source, name, [str(a) for a in args])

    def render(self, name="render", **updates):
        self.settings.write_text(json.dumps({**self.rules, **updates}), encoding="utf-8")
        self.command(name, self.output, self.settings)
        with Image.open(self.output) as result:
            self.assertEqual(result.format, "PNG")
            return result.copy()

    def cli(self, *args):
        return subprocess.run([sys.executable, "-B", engine.__file__, *map(str, args)],
                              capture_output=True, text=True, timeout=30)

    def test_inversion_alpha_and_double_inversion(self):
        first = self.render()
        self.assertEqual(first.size, self.image.size)
        self.assertEqual(list(first.get_flattened_data()), [
            (255 - r, 255 - g, 255 - b, a) if a else (r, g, b, a)
            for r, g, b, a in self.pixels])
        self.assertEqual(self.render("preview").tobytes(), first.tobytes())
        self.source.write_bytes(self.output.read_bytes())
        self.assertEqual(self.render().tobytes(), self.image.tobytes())

    def test_legacy_rounding_and_threshold(self):
        for mode in (1, 2):
            for invert in (False, True):
                expected = []
                for r, g, b, a in self.pixels:
                    v = round(.299 * r + .587 * g + .114 * b)
                    if invert:
                        v = 255 - v
                    if mode == 2:
                        v = 255 if v >= 128 else 0
                    expected.append((v, v, v, a) if a else (r, g, b, a))
                self.assertEqual(list(self.render(mode=mode, invert=invert).get_flattened_data()), expected)

    def test_priority_eyedropper_group_mode_and_reset(self):
        red = color_group((255, 0, 0), 20)
        settings = {"mode": 2, "replacements": {red: [1, 2, 3]},
                    "exact_replacements": {"255,0,0": [4, 5, 6]}}
        result = self.render(**settings)
        self.assertEqual(list(result.get_flattened_data())[:5],
                         [(4, 5, 6, 255), (1, 2, 3, 100), (255, 0, 0, 0),
                          (0, 0, 0, 255), (4, 5, 6, 128)])
        self.assertEqual(self.render(invert=False).tobytes(), self.image.tobytes())

    def test_palette_pick_and_tolerance(self):
        self.assertNotEqual(color_group((220, 0, 0), 1), color_group((255, 0, 0), 1))
        self.assertEqual(color_group((220, 0, 0), 100), color_group((255, 0, 0), 100))
        groups = self.command("palette", 20)["groups"]
        self.assertEqual(sum(g["pixels"] for g in groups), 5)
        self.assertEqual(groups[0]["percent"], 60)
        self.assertEqual(self.command("pick", 1, 1),
                         {"rgb": [255, 0, 0], "pixels": 2, "percent": 40})
        for x, y in ((2, 0), (-1, 0), (3, 1)):
            with self.assertRaises(engine.ImageError):
                self.command("pick", x, y)

    def test_exif_orientation_before_all_commands(self):
        exif = Image.Exif()
        exif[274] = 6
        self.image.save(self.source, "PNG", exif=exif)
        meta = self.command("palette", 20)
        self.assertEqual((meta["width"], meta["height"]), (2, 3))
        self.assertEqual(self.command("pick", 0, 0)["rgb"], [0, 255, 0])
        expected = self.image.transpose(Image.Transpose.ROTATE_270)
        for action in ("render", "preview"):
            result = self.render(action, invert=False)
            self.assertEqual(result.tobytes(), expected.tobytes())
            self.assertNotIn("exif", result.info)

    def test_supported_formats_and_preview_bound(self):
        for fmt in ("PNG", "JPEG", "BMP"):
            Image.new("RGB", (1920, 120), "navy").save(self.source, fmt)
            preview = self.render("preview")
            self.assertEqual(preview.size, (1024, 64))
            self.assertEqual(self.render().size, (1920, 120))

    def test_preview_keeps_thin_lines_after_replacement(self):
        image = Image.new("RGB", (2048, 160))
        image.putdata([(255, 0, 0), (0, 0, 255)] * (1024 * 160))
        image.save(self.source, "PNG")
        self.assertEqual(self.command("pick", 1024, 80)["percent"], 50)
        options = {"invert": False, "exact_replacements": {"255,0,0": [0, 255, 0]}}
        for rules in ({"invert": False}, options):
            preview = self.render("preview", **rules)
            expected = self.render(**rules)
            expected.thumbnail((1024, 1024), Image.Resampling.LANCZOS)
            self.assertEqual(preview.tobytes(), expected.tobytes())
        red, green, blue, alpha = preview.getpixel((512, 40))
        self.assertEqual((red, alpha), (0, 255))
        self.assertGreater(min(green, blue), 120)

    def test_detailed_photo_candidates_match_original_classifier(self):
        image = Image.new("RGB", (500, 400))
        image.putdata([(i & 255, i >> 8 & 255, (i * 17 + (i >> 16)) & 255)
                       for i in range(200000)])
        image.save(self.source, "PNG")
        groups = self.command("palette", 20)
        self.assertTrue(groups["sampled"])
        self.assertLessEqual(sum(g["pixels"] for g in groups["groups"]), 160000)
        selected = image.getpixel((423, 133))
        settings = {**self.rules, "replacements": {
            color_group(selected, 20): [42, 17, 100], "N:0": [1, 2, 3]},
            "exact_replacements": {"%d,%d,%d" % selected: [12, 34, 56]}}
        expected = Image.new("RGBA", image.size)
        expected.putdata([(*engine.process_pixel(rgb, settings), 255)
                          for rgb in image.get_flattened_data()])
        self.assertEqual(self.render(**settings).tobytes(), expected.tobytes())
        self.assertEqual(self.command("pick", 423, 133)["pixels"], 1)

    def test_no_silent_fallback_or_bad_destinations(self):
        for changes in ({"mode": True}, {"mode": 3}, {"invert": "false"},
                        {"tolerance": 0}, {"tolerance": 101}, {"replacements": []},
                        {"replacements": {"C:30:0:1": [1, 2, 3]}},
                        {"exact_replacements": {"1,2,3": [256, 0, 0]}},
                        {"exact_replacements": {"-1,2,3": [1, 2, 3]}}):
            with self.assertRaises(engine.ImageError):
                self.render(**changes)
        for content in ("{}", "invalid"):
            self.settings.write_text(content)
            with self.assertRaises(engine.ImageError):
                self.command("render", self.output, self.settings)
        self.assertFalse(self.output.exists())
        self.settings.write_text(json.dumps(self.rules))
        for path in (self.source, self.settings, self.root.parent / "unrelated.png"):
            with self.assertRaises(engine.ImageError):
                self.command("render", path, self.settings)

    def test_limits_and_atomic_output(self):
        self.assertEqual(engine.MAX_OUTPUT, engine.MAX_INPUT)
        self.output.write_bytes(b"previous")
        for bound in ("MAX_INPUT", "MAX_OUTPUT", "MAX_PIXELS"):
            with patch.object(engine, bound, 1), self.assertRaises(engine.ImageError):
                self.render()
            self.assertEqual(self.output.read_bytes(), b"previous")
            self.assertEqual(set(self.root.iterdir()), {self.source, self.settings, self.output})

    def test_unsupported_corrupt_and_animated(self):
        self.source.write_bytes(b"not an image")
        with self.assertRaises(engine.ImageError):
            self.render()
        for fmt in ("GIF", "PNG"):
            self.image.save(self.source, fmt, save_all=True,
                            append_images=[Image.new("RGBA", (3, 2), "blue")])
            with self.assertRaises(engine.ImageError):
                self.command("palette", 20)

    def test_reject_16_bit_rgb_before_downconversion(self):
        def chunk(name, data):
            return (struct.pack(">I", len(data)) + name + data +
                    struct.pack(">I", zlib.crc32(name + data)))
        rgb16 = struct.pack(">IIBBBBB", 1, 1, 16, 2, 0, 0, 0)
        self.source.write_bytes(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", rgb16) +
                                chunk(b"IDAT", zlib.compress(b"\0" * 7)) + chunk(b"IEND", b""))
        with self.assertRaisesRegex(engine.ImageError, "8 бит"):
            self.render()
        self.assertFalse(self.output.exists())

    def test_corrupt_exif_is_not_silently_discarded(self):
        broken = b"Exif\0\0II*\0\x08\0\0\0"
        self.settings.write_text(json.dumps(self.rules))
        for fmt in ("PNG", "JPEG"):
            self.image.convert("RGB").save(self.source, fmt, exif=broken)
            result = self.cli(self.source, "render", self.output, self.settings)
            self.assertNotEqual(result.returncode, 0)
            self.assertEqual(result.stdout, "")
            self.assertIn("повреждены", result.stderr)
            self.assertNotIn("/", result.stderr)
            self.assertNotIn("Traceback", result.stderr)
            self.assertFalse(self.output.exists())

    def test_cli_errors_do_not_expose_paths(self):
        result = self.cli(self.source, "pick", 2, 0)
        self.assertNotEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertIn("прозрачный", result.stderr)
        self.assertNotIn(str(self.root), result.stderr)
        self.assertNotIn("Traceback", result.stderr)

    def test_reject_legacy_document_protocol(self):
        # The portable edition accepts only an isolated raster, never a document.
        result = self.cli(self.source, 1, self.output, "--extract-only")
        self.assertNotEqual(result.returncode, 0)
        self.assertFalse(self.output.exists())

    def test_cli_color_roundtrip(self):
        self.settings.write_text(json.dumps(self.rules))
        res = self.cli(self.source, "render", self.output, self.settings)
        self.assertEqual(res.returncode, 0, res.stderr)
        with Image.open(self.output) as result:
            self.assertEqual(result.getpixel((0, 0)), (0, 255, 255, 255))
            self.assertEqual(result.getpixel((0, 1)), (255, 0, 255, 255))


if __name__ == "__main__":
    unittest.main()
