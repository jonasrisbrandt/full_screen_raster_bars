#!/usr/bin/env python3
"""
Convert PNG/JPG images into Amiga planar bitplanes + palette include.

Default target is tuned for A500 lowres assets:
- 320x256
- 4 bitplanes
- fit + pad scaling
- median-cut quantization with dithering
- optional index-0 reservation for COLOR00/rasterbar workflows
"""

from __future__ import annotations

import argparse
import re
import sys
from collections import Counter
from pathlib import Path
from typing import List, Sequence, Tuple

from PIL import Image


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Convert image to Amiga bitplanes (.bin) + palette (.asm)."
    )
    parser.add_argument("input", type=Path, help="Input PNG/JPG image path.")
    parser.add_argument("--width", type=int, default=320, help="Target width (default: 320).")
    parser.add_argument("--height", type=int, default=256, help="Target height (default: 256).")
    parser.add_argument(
        "--bitplanes",
        type=int,
        choices=(4, 5),
        default=4,
        help="Number of bitplanes: 4 (16 colors) or 5 (32 colors).",
    )
    parser.add_argument(
        "--scale",
        choices=("fit-pad", "stretch", "crop"),
        default="fit-pad",
        help="Scaling policy.",
    )
    parser.add_argument(
        "--dither",
        choices=("on", "off"),
        default="on",
        help="Dithering mode for quantization.",
    )
    parser.add_argument(
        "--reserve-color0",
        choices=("on", "off"),
        default="on",
        help="Reserve palette index 0 for transparent/background pixels.",
    )
    parser.add_argument(
        "--layout",
        choices=("planes", "combined", "both"),
        default="both",
        help="Bitplane output layout.",
    )
    parser.add_argument(
        "--outdir",
        type=Path,
        default=Path("build/assets"),
        help="Output directory (default: build/assets).",
    )
    parser.add_argument(
        "--name",
        type=str,
        default=None,
        help="Asset symbol/name prefix (default: derived from input filename).",
    )
    parser.add_argument(
        "--preview-png",
        choices=("on", "off"),
        default="off",
        help="Export a quantized preview PNG.",
    )
    return parser.parse_args()


def sanitize_symbol(value: str) -> str:
    value = value.strip().lower()
    value = re.sub(r"[^a-z0-9_]+", "_", value)
    value = re.sub(r"_+", "_", value).strip("_")
    if not value:
        return "asset"
    if value[0].isdigit():
        value = f"asset_{value}"
    return value


def get_resample_filter() -> int:
    if hasattr(Image, "Resampling"):
        return int(Image.Resampling.LANCZOS)
    return int(Image.LANCZOS)


def image_to_rgba(src: Image.Image) -> Image.Image:
    if src.mode == "RGBA":
        return src.copy()
    if src.mode in ("LA", "PA"):
        return src.convert("RGBA")
    if src.mode == "P" and "transparency" in src.info:
        return src.convert("RGBA")
    return src.convert("RGB").convert("RGBA")


def build_scaled_canvas(
    rgba: Image.Image,
    width: int,
    height: int,
    scale_mode: str,
    alpha_zero_only: bool,
) -> Tuple[Image.Image, List[bool], bytes]:
    """Return scaled RGB, transparent-mask and scaled alpha bytes."""
    if width <= 0 or height <= 0:
        raise ValueError("width/height must be > 0")

    tw, th = width, height
    sw, sh = rgba.size
    if sw <= 0 or sh <= 0:
        raise ValueError("input image has invalid dimensions")

    resample = get_resample_filter()

    if scale_mode == "stretch":
        scaled_rgba = rgba.resize((tw, th), resample)
    elif scale_mode == "crop":
        scale = max(tw / sw, th / sh)
        rw = max(1, int(round(sw * scale)))
        rh = max(1, int(round(sh * scale)))
        resized_rgba = rgba.resize((rw, rh), resample)
        left = (rw - tw) // 2
        top = (rh - th) // 2
        scaled_rgba = resized_rgba.crop((left, top, left + tw, top + th))
    else:
        # fit-pad
        scale = min(tw / sw, th / sh)
        rw = max(1, int(round(sw * scale)))
        rh = max(1, int(round(sh * scale)))
        resized_rgba = rgba.resize((rw, rh), resample)
        x = (tw - rw) // 2
        y = (th - rh) // 2
        scaled_rgba = Image.new("RGBA", (tw, th), (0, 0, 0, 0))
        scaled_rgba.paste(resized_rgba, (x, y), resized_rgba)

    alpha_px = scaled_rgba.getchannel("A").tobytes()
    if alpha_zero_only:
        transparent_mask = [a == 0 for a in alpha_px]
    else:
        transparent_mask = [a < 128 for a in alpha_px]
    rgb = scaled_rgba.convert("RGB")
    return rgb, transparent_mask, alpha_px


def quantize_image(rgb: Image.Image, num_colors: int, dither_on: bool) -> Image.Image:
    if hasattr(Image, "Quantize"):
        method = Image.Quantize.MEDIANCUT
    else:
        method = Image.MEDIANCUT

    if hasattr(Image, "Dither"):
        dither = Image.Dither.FLOYDSTEINBERG if dither_on else Image.Dither.NONE
    else:
        dither = Image.FLOYDSTEINBERG if dither_on else Image.NONE

    quantized = rgb.quantize(colors=num_colors, method=method, dither=dither)
    return quantized


def quantize_png_reserved_index0(
    rgb: Image.Image,
    transparent_mask: Sequence[bool],
    alpha_px: bytes,
    num_colors: int,
    dither_on: bool,
) -> Image.Image:
    """
    PNG strict mode for reserve-color0:
    - transparent pixels -> index 0
    - non-transparent pixels -> indices 1..num_colors-1
    """
    if num_colors < 2:
        raise ValueError("num_colors must be >= 2 for PNG reserve-color0 mode")

    src_rgb = list(rgb.getdata())
    if len(src_rgb) != len(transparent_mask) or len(alpha_px) != len(transparent_mask):
        raise ValueError("mask/alpha length mismatch for PNG quantization")

    # Bake alpha into color (over black) so semi-transparent shadow/glow
    # becomes real indexed color instead of accidental transparency.
    quant_src: List[Tuple[int, int, int]] = []
    for i, (r, g, b) in enumerate(src_rgb):
        if transparent_mask[i]:
            quant_src.append((0, 0, 0))
            continue
        a = alpha_px[i]
        quant_src.append(
            (
                (r * a + 127) // 255,
                (g * a + 127) // 255,
                (b * a + 127) // 255,
            )
        )

    quant_rgb = Image.new("RGB", rgb.size)
    quant_rgb.putdata(quant_src)
    base = quantize_image(quant_rgb, num_colors - 1, dither_on)
    base_pixels = list(base.getdata())
    out_pixels: List[int] = []
    for i, src_idx in enumerate(base_pixels):
        if transparent_mask[i]:
            out_pixels.append(0)
        else:
            out_pixels.append(src_idx + 1)

    out = Image.new("P", base.size)
    base_pal = base.getpalette()
    if base_pal is None:
        raise RuntimeError("quantized image does not contain a palette")

    needed = (num_colors - 1) * 3
    if len(base_pal) < needed:
        base_pal = base_pal + [0] * (needed - len(base_pal))
    base_pal = base_pal[:needed]

    out_pal = [0, 0, 0] + base_pal
    expected = num_colors * 3
    if len(out_pal) < expected:
        out_pal.extend([0] * (expected - len(out_pal)))
    out.putpalette(out_pal[:expected])
    out.putdata(out_pixels)
    return out


def remap_index_swap(indices: Sequence[int], a: int, b: int) -> List[int]:
    if a == b:
        return list(indices)
    remapped: List[int] = []
    for idx in indices:
        if idx == a:
            remapped.append(b)
        elif idx == b:
            remapped.append(a)
        else:
            remapped.append(idx)
    return remapped


def choose_bg_index(indices: Sequence[int], transparent_mask: Sequence[bool]) -> int:
    masked = [idx for idx, is_bg in zip(indices, transparent_mask) if is_bg]
    if not masked:
        return 0
    return Counter(masked).most_common(1)[0][0]


def enforce_reserved_index0(
    quantized: Image.Image, transparent_mask: Sequence[bool]
) -> Tuple[Image.Image, int]:
    pixels = list(quantized.getdata())
    bg_index = choose_bg_index(pixels, transparent_mask)
    if bg_index != 0:
        pixels = remap_index_swap(pixels, 0, bg_index)

    for i, is_bg in enumerate(transparent_mask):
        if is_bg:
            pixels[i] = 0

    q2 = Image.new("P", quantized.size)
    palette = quantized.getpalette()
    if palette is None:
        raise RuntimeError("quantized image does not contain a palette")

    if bg_index != 0:
        p = palette[:]
        a = 0 * 3
        b = bg_index * 3
        p[a : a + 3], p[b : b + 3] = p[b : b + 3], p[a : a + 3]
        palette = p

    q2.putpalette(palette)
    q2.putdata(pixels)
    return q2, bg_index


def palette_to_rgb_triplets(quantized: Image.Image, num_colors: int) -> List[Tuple[int, int, int]]:
    raw = quantized.getpalette()
    if raw is None:
        raise RuntimeError("quantized image does not contain a palette")
    needed = num_colors * 3
    if len(raw) < needed:
        raw = raw + [0] * (needed - len(raw))
    raw = raw[:needed]
    triplets: List[Tuple[int, int, int]] = []
    for i in range(0, needed, 3):
        triplets.append((raw[i], raw[i + 1], raw[i + 2]))
    return triplets


def rgb8_to_amiga12(rgb: Tuple[int, int, int]) -> int:
    r4 = (rgb[0] * 15 + 127) // 255
    g4 = (rgb[1] * 15 + 127) // 255
    b4 = (rgb[2] * 15 + 127) // 255
    return (r4 << 8) | (g4 << 4) | b4


def chunky_to_planar(indices: Sequence[int], width: int, height: int, bitplanes: int) -> List[bytes]:
    if width % 8 != 0:
        raise ValueError(f"width must be divisible by 8, got {width}")
    row_bytes = width // 8
    planes: List[bytearray] = [bytearray(row_bytes * height) for _ in range(bitplanes)]

    for y in range(height):
        row_base = y * width
        dst_row = y * row_bytes
        for xbyte in range(row_bytes):
            src_base = row_base + xbyte * 8
            px0 = indices[src_base + 0]
            px1 = indices[src_base + 1]
            px2 = indices[src_base + 2]
            px3 = indices[src_base + 3]
            px4 = indices[src_base + 4]
            px5 = indices[src_base + 5]
            px6 = indices[src_base + 6]
            px7 = indices[src_base + 7]

            for bpl in range(bitplanes):
                bit = 1 << bpl
                byte_val = 0
                if px0 & bit:
                    byte_val |= 0x80
                if px1 & bit:
                    byte_val |= 0x40
                if px2 & bit:
                    byte_val |= 0x20
                if px3 & bit:
                    byte_val |= 0x10
                if px4 & bit:
                    byte_val |= 0x08
                if px5 & bit:
                    byte_val |= 0x04
                if px6 & bit:
                    byte_val |= 0x02
                if px7 & bit:
                    byte_val |= 0x01
                planes[bpl][dst_row + xbyte] = byte_val

    return [bytes(p) for p in planes]


def write_palette_asm(
    out_path: Path,
    name: str,
    width: int,
    height: int,
    bitplanes: int,
    palette12: Sequence[int],
) -> None:
    colors = 1 << bitplanes
    lines: List[str] = []
    lines.append(f"; Auto-generated by tools/img2amiga.py")
    lines.append(f"; Asset: {name}")
    lines.append("")
    lines.append(f"        xdef {name}_width")
    lines.append(f"        xdef {name}_height")
    lines.append(f"        xdef {name}_bitplanes")
    lines.append(f"        xdef {name}_colors")
    lines.append(f"        xdef {name}_palette")
    lines.append("")
    lines.append(f"{name}_width:      dc.w {width}")
    lines.append(f"{name}_height:     dc.w {height}")
    lines.append(f"{name}_bitplanes:  dc.w {bitplanes}")
    lines.append(f"{name}_colors:     dc.w {colors}")
    lines.append("")
    lines.append(f"{name}_palette:")

    row: List[str] = []
    for i, col in enumerate(palette12):
        row.append(f"${col:03x}")
        if len(row) == 8 or i == len(palette12) - 1:
            lines.append("        dc.w " + ",".join(row))
            row = []

    lines.append("")
    out_path.write_text("\n".join(lines), encoding="ascii", newline="\n")


def write_meta(
    out_path: Path,
    name: str,
    src_path: Path,
    width: int,
    height: int,
    bitplanes: int,
    reserve_color0: bool,
    bg_swap_index: int,
    layout: str,
    plane_files: Sequence[Path],
    combined_file: Path | None,
    index0_pixels: int,
    index0_nontransparent_pixels: int,
) -> None:
    row_bytes = width // 8
    plane_size = row_bytes * height
    lines = [
        "generator=tools/img2amiga.py",
        f"source={src_path.as_posix()}",
        f"name={name}",
        f"width={width}",
        f"height={height}",
        f"bitplanes={bitplanes}",
        f"colors={1 << bitplanes}",
        f"row_bytes={row_bytes}",
        f"plane_size_bytes={plane_size}",
        f"reserve_color0={'on' if reserve_color0 else 'off'}",
        f"bg_swap_index={bg_swap_index}",
        f"layout={layout}",
        f"index0_pixels={index0_pixels}",
        f"index0_nontransparent_pixels={index0_nontransparent_pixels}",
    ]
    for i, path in enumerate(plane_files):
        lines.append(f"plane{i}_file={path.name}")
    if combined_file is not None:
        lines.append(f"combined_file={combined_file.name}")
    lines.append("")
    out_path.write_text("\n".join(lines), encoding="ascii", newline="\n")


def ensure_outdir(path: Path) -> None:
    path.mkdir(parents=True, exist_ok=True)


def main() -> int:
    args = parse_args()
    in_path: Path = args.input
    if not in_path.exists():
        print(f"error: input file not found: {in_path}", file=sys.stderr)
        return 2
    if args.width <= 0 or args.height <= 0:
        print("error: --width/--height must be > 0", file=sys.stderr)
        return 2
    if args.width % 8 != 0:
        print("error: --width must be divisible by 8 for planar packing", file=sys.stderr)
        return 2

    name = sanitize_symbol(args.name if args.name else in_path.stem)
    outdir: Path = args.outdir
    ensure_outdir(outdir)

    reserve_color0 = args.reserve_color0 == "on"
    dither_on = args.dither == "on"
    strict_png_alpha_index0 = reserve_color0 and in_path.suffix.lower() == ".png"

    with Image.open(in_path) as src_img:
        rgba = image_to_rgba(src_img)
        scaled_rgb, transparent_mask, alpha_px = build_scaled_canvas(
            rgba=rgba,
            width=args.width,
            height=args.height,
            scale_mode=args.scale,
            alpha_zero_only=strict_png_alpha_index0,
        )
        colors = 1 << args.bitplanes
        if strict_png_alpha_index0:
            quantized = quantize_png_reserved_index0(
                scaled_rgb, transparent_mask, alpha_px, colors, dither_on
            )
        else:
            quantized = quantize_image(scaled_rgb, colors, dither_on)

        bg_swap_index = 0
        if reserve_color0 and not strict_png_alpha_index0:
            quantized, bg_swap_index = enforce_reserved_index0(quantized, transparent_mask)

        indices = list(quantized.getdata())
        index0_pixels = sum(1 for idx in indices if idx == 0)
        index0_nontransparent_pixels = sum(
            1
            for idx, is_transparent in zip(indices, transparent_mask)
            if idx == 0 and not is_transparent
        )

        palette_rgb = palette_to_rgb_triplets(quantized, colors)
        palette_12 = [rgb8_to_amiga12(rgb) for rgb in palette_rgb]
        planes = chunky_to_planar(indices, args.width, args.height, args.bitplanes)

        palette_path = outdir / f"{name}_pal.asm"
        write_palette_asm(
            out_path=palette_path,
            name=name,
            width=args.width,
            height=args.height,
            bitplanes=args.bitplanes,
            palette12=palette_12,
        )

        plane_paths: List[Path] = []
        if args.layout in ("planes", "both"):
            for i, data in enumerate(planes):
                p = outdir / f"{name}_bpl{i}.bin"
                p.write_bytes(data)
                plane_paths.append(p)

        combined_path: Path | None = None
        if args.layout in ("combined", "both"):
            combined_path = outdir / f"{name}_planar.bin"
            combined_path.write_bytes(b"".join(planes))

        meta_path = outdir / f"{name}_meta.txt"
        write_meta(
            out_path=meta_path,
            name=name,
            src_path=in_path,
            width=args.width,
            height=args.height,
            bitplanes=args.bitplanes,
            reserve_color0=reserve_color0,
            bg_swap_index=bg_swap_index,
            layout=args.layout,
            plane_files=plane_paths,
            combined_file=combined_path,
            index0_pixels=index0_pixels,
            index0_nontransparent_pixels=index0_nontransparent_pixels,
        )

        if args.preview_png == "on":
            preview_path = outdir / f"{name}_preview.png"
            quantized.save(preview_path, format="PNG")

        print(f"ok: wrote palette asm: {palette_path}")
        if plane_paths:
            print(f"ok: wrote {len(plane_paths)} per-plane files")
        if combined_path is not None:
            print(f"ok: wrote combined planar file: {combined_path}")
        print(f"ok: wrote metadata: {meta_path}")

        if reserve_color0 and index0_nontransparent_pixels > 0:
            print(
                "warn: index 0 is used by non-transparent pixels; these pixels will show COLOR00/bars.",
                file=sys.stderr,
            )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
