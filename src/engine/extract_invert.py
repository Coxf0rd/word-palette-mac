"""Local Word picture engine. Session input is the selected embedded image,
not a saved document, clipboard image, or drawing index.
"""
import json
import os
import re
import sys
import tempfile
import warnings
from functools import lru_cache
from pathlib import Path

from PIL import Image, ImageOps

from analyze_palette import (ImageError, candidate_tables, candidates, color_group,
                             group_scale, palette, pick)


MAX_INPUT = 18 * 1024 * 1024
MAX_OUTPUT = MAX_INPUT  # A rendered picture must be editable again.
MAX_PIXELS = 20_000_000
PREVIEW_EDGE = 1024
INVALID_SETTINGS = "Не удалось прочитать параметры обработки. Сбросьте настройки."


def valid_rgb(value):
    return (isinstance(value, list) and len(value) == 3 and
            all(type(n) is int and 0 <= n <= 255 for n in value))


def parse_settings(raw):
    """Reject partial or stale rules instead of silently inverting by default."""
    keys = {"invert", "mode", "tolerance", "replacements", "exact_replacements"}
    if (not isinstance(raw, dict) or set(raw) != keys or
            type(raw["invert"]) is not bool or type(raw["mode"]) is not int or
            raw["mode"] not in (0, 1, 2) or type(raw["tolerance"]) is not int or
            not 1 <= raw["tolerance"] <= 100):
        raise ImageError(INVALID_SETTINGS)
    hue, sat, val, _ = group_scale(raw["tolerance"])
    for field in ("replacements", "exact_replacements"):
        if not isinstance(raw[field], dict):
            raise ImageError(INVALID_SETTINGS)
        for key, value in raw[field].items():
            if not valid_rgb(value):
                raise ImageError(INVALID_SETTINGS)
            if field == "exact_replacements":
                parts, limits = key.split(","), (256, 256, 256)
            else:
                kind, *parts = key.split(":")
                limits = {"C": (hue, sat, val), "N": (val,)}.get(kind)
            if (not limits or len(parts) != len(limits) or
                    any(len(p) > 3 or not p.isdecimal() or str(int(p)) != p or
                        int(p) >= limit for p, limit in zip(parts, limits))):
                raise ImageError(INVALID_SETTINGS)
    return raw


def load_image(source):
    try:
        if source.stat().st_size > MAX_INPUT:
            raise ImageError("Файл рисунка больше 18 МиБ. Выберите меньший рисунок.")
        # Pillow reports 16-bit RGB PNG as ordinary RGB after discarding its
        # low bytes. Check the bit depth in IHDR before decoding any pixels.
        with source.open("rb") as stream:
            header = stream.read(25)
        if header.startswith(b"\x89PNG\r\n\x1a\n") and header[24:25] == b"\x10":
            raise ImageError("Выберите рисунок с глубиной 8 бит на канал.")
        with warnings.catch_warnings():
            # Pillow may otherwise emit a local path and ignore broken EXIF,
            # silently changing orientation between Word and the preview.
            warnings.simplefilter("error", UserWarning)
            warnings.simplefilter("error", Image.DecompressionBombWarning)
            with Image.open(source, formats=("PNG", "JPEG", "BMP")) as original:
                if original.width * original.height > MAX_PIXELS:
                    raise ImageError("Разрешение больше 20 Мп. Выберите меньший рисунок.")
                if getattr(original, "n_frames", 1) != 1:
                    raise ImageError("Анимированные рисунки не поддерживаются.")
                ImageOps.exif_transpose(original, in_place=True)
                image = original.convert("RGBA")
                # EXIF has already been applied, and may contain private metadata.
                # Preserve the RGB profile/DPI, never copy the original thumbnail.
                image.info.clear()
                if "dpi" in original.info:
                    image.info["dpi"] = original.info["dpi"]
                if original.mode in ("RGB", "RGBA", "P") and "icc_profile" in original.info:
                    image.info["icc_profile"] = original.info["icc_profile"]
                return image
    except (Image.DecompressionBombError, Image.DecompressionBombWarning) as error:
        raise ImageError("Разрешение больше 20 Мп. Выберите меньший рисунок.") from error
    except UserWarning as error:
        raise ImageError("Данные рисунка повреждены. Пересохраните его как PNG.") from error
    except ImageError:
        raise
    except (OSError, ValueError, SyntaxError) as error:
        raise ImageError("Не удалось открыть рисунок. Выберите PNG, JPEG или BMP.") from error


# Preserve the original coefficients and Python's rounding at half-tones.
# PIL's standard RGB → L conversion differs at some threshold pixels.
_RED, _GREEN, _BLUE = (tuple(weight * value for value in range(256))
                       for weight in (0.299, 0.587, 0.114))


def _gray(r, g, b):
    return round(_RED[r] + _GREEN[g] + _BLUE[b])


@lru_cache(maxsize=4)
def _tones(mode, invert):
    levels = range(255, -1, -1) if invert else range(256)
    return [v if mode == 1 else (255 if v >= 128 else 0) for v in levels]


def process_pixel(rgb, settings):
    # The eyedropper overrides the HSV group; neither is inverted afterwards.
    exact = settings.get("exact_replacements")
    if exact:
        target = exact.get("%d,%d,%d" % rgb)
        if target is not None:
            return tuple(target)
    replacements = settings["replacements"]
    if replacements:
        target = replacements.get(color_group(rgb, settings["tolerance"]))
        if target is not None:
            return tuple(target)

    r, g, b = rgb
    if settings["mode"] == 0:
        return (255 - r, 255 - g, 255 - b) if settings["invert"] else rgb
    value = _tones(settings["mode"], settings["invert"])[_gray(r, g, b)]
    return (value, value, value)


def _base_image(image, settings):
    if settings["mode"] == 0:
        if not settings["invert"]:
            return image
        result = image.point(list(reversed(range(256))) * 3 + list(range(256)))
    else:
        mono = Image.new("L", image.size)
        mono.putdata([_gray(r, g, b) for r, g, b, _ in image.get_flattened_data()])
        result = mono.point(_tones(settings["mode"], settings["invert"])).convert("RGBA")
        result.putalpha(image.getchannel("A"))
    # Don't invent RGB values for fully transparent source pixels.
    result.paste(image, mask=image.getchannel("A").point([255] + [0] * 255))
    return result


def _tiles(image):
    columns = min(65536, image.width)
    rows = 65536 // columns
    for y in range(0, image.height, rows):
        for x in range(0, image.width, columns):
            yield (x, y, min(image.width, x + columns), min(image.height, y + rows))


def process_image(image, settings, preview=False):
    """Transform the supplied RGBA image in bounded tiles; it may be consumed."""
    rules = settings["replacements"] or settings.get("exact_replacements")

    @lru_cache(maxsize=32768)
    def transform(rgba):
        if not rgba[3]:
            return rgba
        return (*process_pixel(rgba[:3], settings), rgba[3])

    # Charts favour repeated colours. For photos, screen out pixels that
    # cannot match any rule before the full-precision HSV comparison.
    detailed = rules and image.getcolors(32768) is None
    tables = candidate_tables(settings) if detailed else None
    if not rules and settings["mode"] == 0:
        image = _base_image(image, settings)
    else:
        for box in _tiles(image):
            source = image.crop(box)
            if rules and not tables:
                source.putdata(list(map(transform, source.get_flattened_data())))
                output = source
            else:
                output = _base_image(source, settings)
                if tables:
                    original, pixels = source.load(), output.load()
                    for hit in re.finditer(b"\xff", candidates(source, tables)):
                        y, x = divmod(hit.start(), source.width)
                        pixels[x, y] = transform(original[x, y])
            image.paste(output, box)
    if preview:
        # Never sample before applying exact RGB rules: that erases thin lines.
        image.thumbnail((PREVIEW_EDGE,) * 2, Image.Resampling.LANCZOS)
    return image


def save_result(image, path):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as out:
        temporary = Path(out.name)
        try:
            image.save(out, "PNG", compress_level=4, **image.info)
            if out.tell() > MAX_OUTPUT:
                raise ImageError("Обработанный PNG больше 18 МиБ. Рисунок в Word не изменён.")
            out.close()
            os.replace(temporary, path)
        finally:
            temporary.unlink(missing_ok=True)


def session(source, command, args):
    if not source.is_absolute() or source.is_symlink() or not source.is_file():
        raise ImageError("Нет исходного рисунка. Откройте редактор заново.")
    if command == "palette" and len(args) == 1:
        if not args[0].isdecimal() or not 1 <= int(args[0]) <= 100:
            raise ImageError("Допуск должен быть от 1 до 100.")
        return palette(load_image(source), int(args[0]))
    if command == "pick" and len(args) == 2:
        if not all(arg.isdecimal() for arg in args):
            raise ImageError("Выберите точку внутри рисунка.")
        return pick(load_image(source), *map(int, args))
    if command not in ("preview", "render") or len(args) != 2:
        raise ImageError("Неизвестная команда редактора.")
    output, config = map(Path, args)
    if (output.parent != source.parent or config.parent != source.parent or
            output.is_symlink() or config.is_symlink() or
            output.suffix.lower() != ".png" or output in (source, config)):
        raise ImageError("Неверная папка рисунка. Откройте редактор заново.")
    try:
        if config.stat().st_size > 512 * 1024:
            raise ImageError(INVALID_SETTINGS)
        settings = parse_settings(json.loads(config.read_text(encoding="utf-8")))
    except (OSError, ValueError, RecursionError) as error:
        raise ImageError(INVALID_SETTINGS) from error
    image = load_image(source)
    result = process_image(image, settings, preview=(command == "preview"))
    save_result(result, output)


def main(argv):
    if len(argv) < 2:
        raise ImageError("Не указан рисунок или режим обработки.")
    response = session(Path(argv[0]), argv[1], argv[2:])
    if response is not None:
        print(json.dumps(response, ensure_ascii=False))


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except ImageError as error:
        sys.exit(str(error))
    except Exception:
        sys.exit("Не удалось обработать рисунок. Проверьте файл и попробуйте ещё раз.")
