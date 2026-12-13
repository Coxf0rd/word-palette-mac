"""Shared HSV palette and exact sampling for the Word picture editor."""
import colorsys
from collections import defaultdict
from functools import lru_cache

from PIL import Image, ImageChops


def classify(r, g, b):
    h, s, v = colorsys.rgb_to_hsv(r / 255, g / 255, b / 255)

    if v < 0.15:
        return "Чёрные"
    if s < 0.15:
        if v > 0.85:
            return "Белые"
        return "Серые"
    if h < 0.05 or h >= 0.95:
        return "Красные"
    if h < 0.17:
        return "Оранжевые"
    if h < 0.45:
        return "Зелёные"
    if h < 0.72:
        return "Синие/голубые"
    return "Фиолетовые/розовые"


class ImageError(ValueError):
    """Short, displayable diagnosis; never include paths or document content."""


@lru_cache(maxsize=100)
def group_scale(tolerance):
    ratio = (max(1, min(100, tolerance)) - 1) / 99
    return (round(36 - 30 * ratio), round(5 - 4 * ratio),
            round(8 - 6 * ratio), 0.10 + 0.10 * ratio)


def color_group(rgb, tolerance):
    hue_bins, sat_bins, val_bins, neutral_limit = group_scale(tolerance)
    r, g, b = rgb
    h, s, v = colorsys.rgb_to_hsv(r / 255, g / 255, b / 255)
    vi = min(int(v * val_bins), val_bins - 1)
    if s < neutral_limit:
        return f"N:{vi}"
    hi = min(int(h * hue_bins), hue_bins - 1)
    si = min(int(s * sat_bins), sat_bins - 1)
    return f"C:{hi}:{si}:{vi}"


def candidate_tables(settings):
    """Conservative HSV channel masks for detailed photographs.

    Pillow quantizes HSV channels to bytes. Pad their intervals (and allow
    both ends of the hue circle); every candidate is still checked against
    the original full-precision classifier before replacing its colour.
    """
    hue, sat, val, neutral = group_scale(settings["tolerance"])
    tables = [[0] * 256 for _ in range(3)]

    def include(ranges):
        for table, (lo, hi) in zip(tables, ranges):
            start, end = max(0, int(255 * lo) - 2), min(256, int(255 * hi) + 3)
            table[start:end] = [255] * (end - start)

    for key in settings["replacements"]:
        group, *ids = key.split(":")
        if group == "N":
            v = int(ids[0])
            include(((0, 1), (0, neutral), (v / val, (v + 1) / val)))
        else:
            include((i / n, (i + 1) / n) for i, n in zip(map(int, ids), (hue, sat, val)))
    for key in settings["exact_replacements"]:
        rgb = (int(s) / 255 for s in key.split(","))
        include((x, x) for x in colorsys.rgb_to_hsv(*rgb))
    if tables[0][0] or tables[0][-1]:
        tables[0][:3] = tables[0][-3:] = [255] * 3
    return tables


def candidates(image, tables):
    h, s, v = (channel.point(table)
               for channel, table in zip(image.convert("HSV").split(), tables))
    return ImageChops.darker(ImageChops.darker(h, s), v).tobytes()


def palette(image, tolerance):
    # Word drawings usually have few colours: keep their counts exact, even
    # at full print resolution. Bound the interactive cost of detailed photos.
    counts = image.getcolors(65536)
    sampled = counts is None and image.width * image.height > 160000
    if counts is None:
        sample = image
        if sampled:
            bounds = image.getbbox()
            if not bounds:
                raise ImageError("На рисунке нет видимых пикселей.")
            sample = image.crop(bounds)
            scale = min(1, (160000 / (sample.width * sample.height)) ** 0.5)
            size = tuple(min(160000, max(1, int(d * scale))) for d in sample.size)
            sampled = size != sample.size
            if sampled:
                sample = sample.resize(size, Image.Resampling.NEAREST)
        counts = sample.getcolors(sample.width * sample.height)

    groups = defaultdict(lambda: [0, 0, 0, 0])
    total = 0
    for count, (r, g, b, a) in counts:
        if not a:
            continue
        total += count
        entry = groups[color_group((r, g, b), tolerance)]
        entry[0] += count
        entry[1] += r * count
        entry[2] += g * count
        entry[3] += b * count
    if not total:
        raise ImageError("На рисунке нет видимых пикселей.")

    result = []
    for key, (count, sr, sg, sb) in groups.items():
        rgb = [round(v / count) for v in (sr, sg, sb)]
        name = classify(*rgb)
        hex_color = "#{:02X}{:02X}{:02X}".format(*rgb)
        result.append({
            "id": key,
            "name": ("≈" if sampled else "") + f"{name} · {hex_color}",
            "rgb": rgb,
            "pixels": count,
            "percent": round(count / total * 100, 4),
        })
    result.sort(key=lambda row: (-row["pixels"], row["id"]))
    return {"width": image.width, "height": image.height,
            "tolerance": tolerance, "sampled": sampled,
            "total_groups": len(result), "groups": result}


def pick(image, x, y):
    if not (0 <= x < image.width and 0 <= y < image.height):
        raise ImageError("Выберите точку внутри рисунка.")
    r, g, b, alpha = image.getpixel((x, y))
    if not alpha:
        raise ImageError("Здесь прозрачный пиксель. Выберите видимый цвет.")
    # Native channel masks count exact RGB across all non-zero alpha values.
    mask = image.getchannel("A").point([0] + [255] * 255)
    total = mask.histogram()[255]
    for channel, value in zip("RGB", (r, g, b)):
        match = image.getchannel(channel).point([255 if i == value else 0 for i in range(256)])
        mask = ImageChops.darker(mask, match)
    count = mask.histogram()[255]
    return {"rgb": [r, g, b], "pixels": count, "percent": count / total * 100}
