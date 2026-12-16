# /// script
# dependencies = ["pillow"]
# ///
"""Generate the abra macOS app icon (1024px master PNG + AppIcon.icns).

Design: "Cream & Ink" — warm creamy paper macOS superellipse matching abra's
monochrome Ink & Paper palette (#FAF9F5 -> #F4F4F1 -> #E6E5DE), subtle
letterpress deboss, deep crisp ink (#111113) microphone with curved 4-point
sparkle, and optically tuned small sizes (16px / 32px / 128px+).

Run:  uv run shells/mac/icon/gen_icon.py
"""

from __future__ import annotations

import math
import subprocess
import tempfile
from pathlib import Path

from PIL import Image, ImageChops, ImageDraw, ImageFilter

BASE = 1024
SS = 4  # 4x supersampling for razor-sharp anti-aliased curves


def _lerp_rgb(c1: tuple[int, int, int], c2: tuple[int, int, int], t: float) -> tuple[int, int, int]:
    t = max(0.0, min(1.0, t))
    return (
        int(round(c1[0] + (c2[0] - c1[0]) * t)),
        int(round(c1[1] + (c2[1] - c1[1]) * t)),
        int(round(c1[2] + (c2[2] - c1[2]) * t)),
    )


def _squircle_polygon(cx: float, cy: float, half: float, n: float = 5.0, steps: int = 360) -> list[tuple[float, float]]:
    """Sample an Apple-style superellipse |x|^n + |y|^n = 1."""
    pts: list[tuple[float, float]] = []
    exp = 2.0 / n
    for i in range(steps):
        theta = (2.0 * math.pi * i) / steps
        ct = math.cos(theta)
        st = math.sin(theta)
        x = cx + math.copysign(abs(ct) ** exp, ct) * half
        y = cy + math.copysign(abs(st) ** exp, st) * half
        pts.append((x, y))
    return pts


def _vertical_gradient(
    w: int, h: int, stops: list[tuple[float, tuple[int, int, int]]]
) -> Image.Image:
    strip = Image.new("RGB", (1, h))
    for y in range(h):
        t = y / max(1, h - 1)
        color = stops[-1][1]
        for (t0, c0), (t1, c1) in zip(stops, stops[1:]):
            if t <= t1:
                local = (t - t0) / max(1e-6, t1 - t0)
                color = _lerp_rgb(c0, c1, local)
                break
        strip.putpixel((0, y), color)
    return strip.resize((w, h), Image.Resampling.BILINEAR)


def _bezier_sparkle_points(cx: float, cy: float, r: float, waist: float, seg_steps: int = 16) -> list[tuple[float, float]]:
    """Four-point concave star sampled via quadratic Bezier curves."""
    tips = [(cx, cy - r), (cx + r, cy), (cx, cy + r), (cx - r, cy)]
    controls = [
        (cx + waist, cy - waist),
        (cx + waist, cy + waist),
        (cx - waist, cy + waist),
        (cx - waist, cy - waist),
    ]
    pts: list[tuple[float, float]] = []
    for i in range(4):
        p0 = tips[i]
        p1 = controls[i]
        p2 = tips[(i + 1) % 4]
        for s in range(seg_steps):
            t = s / seg_steps
            u = 1.0 - t
            x = u * u * p0[0] + 2 * u * t * p1[0] + t * t * p2[0]
            y = u * u * p0[1] + 2 * u * t * p1[1] + t * t * p2[1]
            pts.append((x, y))
    return pts


def _draw_emblem_mask(size_px: int, *, mode: str) -> tuple[Image.Image, Image.Image]:
    """Return `(full_mask, capsule_mask)` at `size_px` (4096x4096)."""
    k = size_px / BASE
    mask = Image.new("L", (size_px, size_px), 0)
    cap_mask = Image.new("L", (size_px, size_px), 0)
    d = ImageDraw.Draw(mask)
    dc = ImageDraw.Draw(cap_mask)

    cx = 512.0 * k
    stroke_scale = 1.20 if mode == "tiny" else 1.0

    # 1) Capsule mic: (422, 270) -> (602, 590), r=90
    cap_box = [422 * k, 270 * k, 602 * k, 590 * k]
    cap_r = 90 * k
    d.rounded_rectangle(cap_box, radius=cap_r, fill=255)
    dc.rounded_rectangle(cap_box, radius=cap_r, fill=255)

    # 2) Cradle arc: smooth filled annulus polygon (zero Pillow line-joint slits)
    # with generous creamy clearance around the mic capsule + round end-caps.
    cradle_stroke = 44.0 * stroke_scale * k
    arc_cx = 512.0 * k
    arc_cy = 466.0 * k
    arc_r = 166.0 * k
    r_out = arc_r + cradle_stroke / 2.0
    r_in = arc_r - cradle_stroke / 2.0
    steps = 160
    outer_pts = [
        (arc_cx + math.cos(math.pi * i / steps) * r_out, arc_cy + math.sin(math.pi * i / steps) * r_out)
        for i in range(steps + 1)
    ]
    inner_pts = [
        (arc_cx + math.cos(math.pi * i / steps) * r_in, arc_cy + math.sin(math.pi * i / steps) * r_in)
        for i in range(steps, -1, -1)
    ]
    d.polygon(outer_pts + inner_pts, fill=255)
    cap_rad = cradle_stroke / 2.0
    for ang in (0.0, math.pi):
        ex = arc_cx + math.cos(ang) * arc_r
        ey = arc_cy + math.sin(ang) * arc_r
        d.ellipse([ex - cap_rad, ey - cap_rad, ex + cap_rad, ey + cap_rad], fill=255)

    # 3) Stem: connects cradle bottom (y = arc_cy + arc_r) to base top (y = 716)
    stem_w = 44.0 * stroke_scale * k
    stem_top = arc_cy + arc_r - 2 * k
    stem_bot = 716 * k
    d.rectangle([cx - stem_w / 2, stem_top, cx + stem_w / 2, stem_bot + 10 * k], fill=255)

    # 4) Base: rounded pill (412, 716) -> (612, 760)
    base_h = 44.0 * stroke_scale * k
    base_y0 = 716 * k
    d.rounded_rectangle(
        [412 * k, base_y0, 612 * k, base_y0 + base_h],
        radius=base_h / 2.0,
        fill=255,
    )

    # 5) Curved 4-point monochrome ink sparkle + quiet dot
    if mode != "tiny":
        sp_r = (80.0 if mode == "small" else 66.0) * k
        sp_w = (15.5 if mode == "small" else 13.0) * k
        sp_pts = _bezier_sparkle_points(716 * k, 296 * k, sp_r, sp_w)
        d.polygon(sp_pts, fill=255)
        if mode == "full":
            dot_r = 14.0 * k
            dx, dy = 782 * k, 384 * k
            d.ellipse([dx - dot_r, dy - dot_r, dx + dot_r, dy + dot_r], fill=255)

    return mask, cap_mask


def render_icon(target_px: int, *, mode: str = "full") -> Image.Image:
    """Render the Cream & Ink icon at 4x supersampling and downsample via LANCZOS."""
    work_px = max(BASE, target_px) * SS
    k = work_px / BASE
    canvas = Image.new("RGBA", (work_px, work_px), (0, 0, 0, 0))

    cx = 512.0 * k
    cy = 512.0 * k
    half = 412.0 * k  # 100..924 -> 824px squircle
    sq_pts = _squircle_polygon(cx, cy, half, n=5.0, steps=480)

    sq_mask = Image.new("L", (work_px, work_px), 0)
    ImageDraw.Draw(sq_mask).polygon(sq_pts, fill=255)

    # 1) Ambient & contact drop shadows composited underneath the squircle
    def _add_shadow(dy: float, blur: float, alpha: int) -> None:
        sh_mask = ImageChops.offset(sq_mask, 0, int(round(dy * k)))
        sh_mask = sh_mask.filter(ImageFilter.GaussianBlur(radius=blur * k))
        sh_alpha = sh_mask.point(lambda p: int(p * alpha / 255))
        sh_layer = Image.new("RGBA", (work_px, work_px), (0, 0, 0, 0))
        sh_layer.putalpha(sh_alpha)
        canvas.alpha_composite(sh_layer)

    _add_shadow(12.0, 22.0, int(255 * 0.26))
    _add_shadow(2.0, 3.0, int(255 * 0.16))

    # 2) Warm creamy paper gradient body (#FAF9F5 -> #F4F4F1 -> #E6E5DE)
    body_rgb = _vertical_gradient(
        work_px,
        work_px,
        [
            (0.0, (0xFA, 0xF9, 0xF5)),
            (0.55, (0xF4, 0xF4, 0xF1)),
            (1.0, (0xE6, 0xE5, 0xDE)),
        ],
    )
    body = body_rgb.convert("RGBA")
    body.putalpha(sq_mask)
    canvas.alpha_composite(body)

    # 3) Subtle top inner white rim + soft bottom inner shade (for >= 32px)
    if mode != "tiny":
        inner_rim = Image.new("L", (work_px, work_px), 0)
        rim_pts = _squircle_polygon(cx, cy, half - 3.0 * k, n=5.0, steps=480)
        ImageDraw.Draw(inner_rim).line(rim_pts + [rim_pts[0]], fill=255, width=max(1, int(round(3.0 * k))))
        # Fade rim smoothly from 85% at top (y=100) to 0% at midline (y=512)
        fade = Image.new("L", (1, work_px), 0)
        y_top = int(round(100 * k))
        y_mid = int(round(512 * k))
        for y in range(y_top, y_mid):
            t = 1.0 - (y - y_top) / max(1, y_mid - y_top)
            fade.putpixel((0, y), int(round(255 * 0.85 * (t ** 1.4))))
        fade_2d = fade.resize((work_px, work_px), Image.Resampling.BILINEAR)
        rim_alpha = ImageChops.multiply(ImageChops.multiply(inner_rim, fade_2d), sq_mask)
        rim_layer = Image.new("RGBA", (work_px, work_px), (255, 255, 255, 0))
        rim_layer.putalpha(rim_alpha)
        canvas.alpha_composite(rim_layer)

        # Bottom inner shade (lower 30%)
        bot_band = Image.new("L", (work_px, work_px), 0)
        bot_pts = _squircle_polygon(cx, cy, half - 5.0 * k, n=5.0, steps=480)
        ImageDraw.Draw(bot_band).line(bot_pts + [bot_pts[0]], fill=255, width=max(1, int(round(8.0 * k))))
        bot_band = bot_band.filter(ImageFilter.GaussianBlur(radius=6.0 * k))
        bfade = Image.new("L", (1, work_px), 0)
        y_start = int(round(680 * k))
        y_end = int(round(924 * k))
        for y in range(y_start, min(work_px, y_end + 1)):
            t = (y - y_start) / max(1, y_end - y_start)
            bfade.putpixel((0, y), int(round(255 * 0.08 * t)))
        bfade_2d = bfade.resize((work_px, work_px), Image.Resampling.BILINEAR)
        bot_alpha = ImageChops.multiply(ImageChops.multiply(bot_band, bfade_2d), sq_mask)
        bot_layer = Image.new("RGBA", (work_px, work_px), (0, 0, 0, 0))
        bot_layer.putalpha(bot_alpha)
        canvas.alpha_composite(bot_layer)

    # 4) Crisp 2px outer hairline (#0A0A0A @ 12%) so cream reads cleanly on Light Dock too
    hair_mask = Image.new("L", (work_px, work_px), 0)
    hair_pts = _squircle_polygon(cx, cy, half - 1.0 * k, n=5.0, steps=480)
    ImageDraw.Draw(hair_mask).line(hair_pts + [hair_pts[0]], fill=255, width=max(1, int(round(2.0 * k))))
    hair_alpha = hair_mask.point(lambda p: int(p * 0.13))
    hair_layer = Image.new("RGBA", (work_px, work_px), (10, 10, 10, 0))
    hair_layer.putalpha(hair_alpha)
    canvas.alpha_composite(hair_layer)

    # 5) Emblem: letterpress white highlight below + deep ink (#111113) with subtle capsule sheen
    emblem_mask, cap_mask = _draw_emblem_mask(work_px, mode=mode)

    if mode != "tiny":
        lp_mask = ImageChops.offset(emblem_mask, 0, int(round(3.0 * k)))
        lp_mask = lp_mask.filter(ImageFilter.GaussianBlur(radius=1.5 * k))
        lp_alpha = lp_mask.point(lambda p: int(p * 0.58))
        lp_layer = Image.new("RGBA", (work_px, work_px), (255, 255, 255, 0))
        lp_layer.putalpha(lp_alpha)
        canvas.alpha_composite(lp_layer)

    # Base deep ink (#111113)
    ink_layer = Image.new("RGBA", (work_px, work_px), (0x11, 0x11, 0x13, 0))
    ink_layer.putalpha(emblem_mask)
    canvas.alpha_composite(ink_layer)

    # Subtle top sheen on capsule (#26262A -> #111113)
    if mode == "full":
        sheen_rgb = _vertical_gradient(
            work_px,
            work_px,
            [
                (0.0, (0x28, 0x28, 0x2C)),
                (0.26, (0x28, 0x28, 0x2C)),
                (0.45, (0x11, 0x11, 0x13)),
                (1.0, (0x11, 0x11, 0x13)),
            ],
        ).convert("RGBA")
        sheen_rgb.putalpha(cap_mask)
        canvas.alpha_composite(sheen_rgb)

    return canvas.resize((target_px, target_px), Image.Resampling.LANCZOS)


def main() -> None:
    icon_dir = Path(__file__).resolve().parent
    master = render_icon(1024, mode="full")
    out_png = icon_dir / "abra-1024.png"
    master.save(out_png)
    print(f"wrote {out_png}")

    # Package multi-resolution AppIcon.icns with optically tuned small sizes
    with tempfile.TemporaryDirectory() as tmp:
        iconset = Path(tmp) / "AppIcon.iconset"
        iconset.mkdir()
        specs = [
            ("icon_16x16.png", 16, "tiny"),
            ("icon_16x16@2x.png", 32, "small"),
            ("icon_32x32.png", 32, "small"),
            ("icon_32x32@2x.png", 64, "small"),
            ("icon_128x128.png", 128, "full"),
            ("icon_128x128@2x.png", 256, "full"),
            ("icon_256x256.png", 256, "full"),
            ("icon_256x256@2x.png", 512, "full"),
            ("icon_512x512.png", 512, "full"),
            ("icon_512x512@2x.png", 1024, "full"),
        ]
        cache: dict[tuple[int, str], Image.Image] = {}
        for filename, px, mode in specs:
            img = cache.get((px, mode))
            if img is None:
                img = master if (px == 1024 and mode == "full") else render_icon(px, mode=mode)
                cache[(px, mode)] = img
            img.save(iconset / filename)

        out_icns = icon_dir / "AppIcon.icns"
        subprocess.run(
            ["iconutil", "-c", "icns", str(iconset), "-o", str(out_icns)],
            check=True,
        )
        print(f"wrote {out_icns}")


if __name__ == "__main__":
    main()
