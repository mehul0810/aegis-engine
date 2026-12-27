#!/usr/bin/env python3
"""Render a dependency-free SVG from the frozen held-out HDR benchmark report."""

from __future__ import annotations

import argparse
import hashlib
import html
import json
import math
import runpy
import struct
from pathlib import Path


WIDTH = 64
HEIGHT = 32
FIXTURES = {
    "heldout-sun-slit": "e7f5c34c073dd8a2ed83eb7a5ec249d1cf6c36bd1893f03c8fadcf8a2dbce8d1",
    "heldout-gallery-panels": "7457c47bab9f2f1f303793fcd01700f596be05b13b7e932ada0f81798b944239",
}
ROUGHNESSES = [0.08, 0.12, 0.20, 0.35]
PROPOSALS = ["ndf-mis", "visible-normal-mis"]


def pixels_for(name: str) -> list[tuple[float, float, float]]:
    pixels = []
    for y in range(HEIGHT):
        t = y / (HEIGHT - 1)
        for x in range(WIDTH):
            if name == "heldout-sun-slit":
                c = [0.018 * (1 - t) + 0.065 * t,
                     0.024 * (1 - t) + 0.048 * t,
                     0.055 * (1 - t) + 0.032 * t]
                if 12 <= x <= 16 and 13 <= y <= 19:
                    c = [1.5, 0.55, 0.18]
                if 45 <= x <= 46 and 5 <= y <= 6:
                    c = [32, 24, 12]
                if x == 7 and 4 <= y <= 5:
                    c = [8, 20, 32]
            elif name == "heldout-gallery-panels":
                c = [0.025, 0.03, 0.05] if y < 16 else [0.04, 0.03, 0.025]
                if 8 <= x <= 11 and 7 <= y <= 14:
                    c = [24, 14, 8]
                if 42 <= x <= 44 and 18 <= y <= 23:
                    c = [3, 16, 28]
                if 54 <= x <= 57 and 5 <= y <= 8:
                    c = [30, 4, 1]
            else:
                raise ValueError(f"unexpected fixture: {name}")
            pixels.append(tuple(c))
    return pixels


def fixture_hash(pixels: list[tuple[float, float, float]]) -> str:
    data = bytearray(struct.pack("<QQ", WIDTH, HEIGHT))
    for pixel in pixels:
        for channel in pixel:
            data.extend(struct.pack("<d", channel))
    return hashlib.sha256(data).hexdigest()


def display_color(pixel: tuple[float, float, float]) -> str:
    channels = []
    for value in pixel:
        mapped = value / (1.0 + value)
        encoded = round(255 * mapped ** (1.0 / 2.2))
        channels.append(max(0, min(255, encoded)))
    return "#" + "".join(f"{channel:02x}" for channel in channels)


def verify_outcome(outcome: dict, reference: list[float]) -> bool:
    radiance = outcome.get("radiance")
    if not isinstance(radiance, list) or len(radiance) != 3:
        raise ValueError("candidate radiance is incomplete")
    errors = [abs(float(radiance[i]) - float(reference[i])) for i in range(3)]
    relative = [errors[i] / max(1e-5, abs(float(reference[i]))) for i in range(3)]
    passed = all(errors[i] <= max(0.01, 0.03 * abs(float(reference[i]))) for i in range(3))
    if outcome.get("passed") is not passed:
        raise ValueError("candidate pass flag disagrees with the frozen tolerance")
    if (not math.isclose(float(outcome.get("maximumAbsoluteError", float("nan"))), max(errors), rel_tol=1e-12, abs_tol=1e-12)
            or not math.isclose(float(outcome.get("maximumRelativeError", float("nan"))), max(relative), rel_tol=1e-12, abs_tol=1e-12)):
        raise ValueError("candidate error metrics disagree with the radiance/reference values")
    return passed


def svg_text(x: float, y: float, value: str, size: int = 14, color: str = "#edf1f7", weight: str = "normal") -> str:
    return (f'<text x="{x}" y="{y}" fill="{color}" font-size="{size}" '
            f'font-weight="{weight}">{html.escape(value)}</text>')


def render(report: dict) -> str:
    if report.get("fixtureDimensions") != [WIDTH, HEIGHT] or report.get("fixtures") != list(FIXTURES):
        raise ValueError("report fixture dimensions or order changed")
    digests = {item["name"]: item["sha256LittleEndianFloat64RGB"] for item in report.get("fixtureDigests", [])}
    if digests != FIXTURES:
        raise ValueError("report does not contain the frozen held-out fixture hashes")
    fixture_pixels = {name: pixels_for(name) for name in FIXTURES}
    if {name: fixture_hash(pixels) for name, pixels in fixture_pixels.items()} != FIXTURES:
        raise ValueError("renderer fixture copy does not match the frozen hashes")
    cases = {(item["fixture"], item["view"], item["roughness"]): item
             for item in report.get("measurements", [])}
    if len(cases) != 48:
        raise ValueError("report must contain the frozen 48-case matrix")

    parts = [
        '<svg xmlns="http://www.w3.org/2000/svg" width="1480" height="1280" viewBox="0 0 1480 1280">',
        '<rect width="1480" height="1280" fill="#111925"/>',
        svg_text(48, 42, "Held-out arbitrary-HDR specular reference", 26, weight="bold"),
        svg_text(48, 68, "Original synthetic lat-long inputs (tone-mapped for inspection) and per-case shifted-sequence misses", 14, "#b7c1cf"),
    ]

    map_xs = [48, 768]
    for (name, pixels), x in zip(fixture_pixels.items(), map_xs):
        parts.append(svg_text(x, 96, name, 17, weight="bold"))
        cell_w, cell_h = 10, 5
        for y in range(HEIGHT):
            for col in range(WIDTH):
                color = display_color(pixels[y * WIDTH + col])
                parts.append(f'<rect x="{x + col * cell_w}" y="{108 + y * cell_h}" width="{cell_w + 0.1}" height="{cell_h + 0.1}" fill="{color}"/>')
        parts.append(f'<rect x="{x}" y="108" width="{WIDTH * cell_w}" height="{HEIGHT * cell_h}" fill="none" stroke="#607086" stroke-width="1"/>')

    miss_colors = ["#167758", "#448858", "#758b51", "#a0834b", "#b96c48", "#bb4f5d"]

    def miss_color(misses: int) -> str:
        if misses == 0:
            return miss_colors[0]
        return miss_colors[min(5, 1 + (misses - 1) * 4 // 7)]

    panel_positions = [(48, 330), (768, 330), (48, 700), (768, 700)]
    panel_specs = [("ndf-mis", 512), ("visible-normal-mis", 512),
                   ("ndf-mis", 1024), ("visible-normal-mis", 1024)]
    for (proposal, count), (x, y) in zip(panel_specs, panel_positions):
        title = "NDF-GGX + alias MIS" if proposal == "ndf-mis" else "Visible-normal GGX + alias MIS"
        parts.append(f'<rect x="{x}" y="{y}" width="664" height="340" rx="8" fill="#192434" stroke="#35455a"/>')
        parts.append(svg_text(x + 18, y + 28, f"{title} · {count} samples/proposal", 17, weight="bold"))
        parts.append(svg_text(x + 145, y + 50, "roughness", 11, "#aeb9c8"))
        label_x = x + 104
        cell_x = x + 172
        cell_y = y + 73
        cell_w, cell_h, gap_x, gap_y = 47, 18, 6, 4
        for index, roughness in enumerate(ROUGHNESSES):
            parts.append(svg_text(cell_x + index * (cell_w + gap_x), y + 69,
                                  f"{roughness:.2f}", 11, "#dbe2eb"))
        for fixture_index, fixture in enumerate(FIXTURES):
            for view_index in range(6):
                row = fixture_index * 6 + view_index
                row_y = cell_y + row * (cell_h + gap_y)
                short_name = "sun" if fixture_index == 0 else "gallery"
                parts.append(svg_text(label_x, row_y + 13, f"{short_name} / v{view_index}", 10, "#b7c1cf"))
                for roughness_index, roughness in enumerate(ROUGHNESSES):
                    case = cases[(fixture, f"heldout-view-{view_index}", roughness)]
                    measurement = next(item for item in case["candidates"][proposal]
                                       if item["samplesPerProposal"] == count)
                    outcomes = measurement.get("sequenceOutcomes", [])
                    if len(outcomes) != 8:
                        raise ValueError("candidate sequences are incomplete")
                    passing = sum(verify_outcome(outcome, case["reference"]) for outcome in outcomes)
                    misses = 8 - passing
                    rect_x = cell_x + roughness_index * (cell_w + gap_x)
                    parts.append(f'<rect x="{rect_x}" y="{row_y}" width="{cell_w}" height="{cell_h}" rx="3" fill="{miss_color(misses)}"/>')
                    parts.append(svg_text(rect_x + 9, row_y + 13, f"{misses}/8", 10, "#ffffff", "bold"))

    ndf_512 = next(item for item in report["summaries"] if item["proposal"] == "ndf-mis" and item["samplesPerProposal"] == 512)
    vndf_512 = next(item for item in report["summaries"] if item["proposal"] == "visible-normal-mis" and item["samplesPerProposal"] == 512)
    ndf_1024 = next(item for item in report["summaries"] if item["proposal"] == "ndf-mis" and item["samplesPerProposal"] == 1024)
    vndf_1024 = next(item for item in report["summaries"] if item["proposal"] == "visible-normal-mis" and item["samplesPerProposal"] == 1024)
    parts.append(svg_text(48, 1100, "Each cell shows shifted sequences missing the frozen per-channel tolerance (8 shifts per map/view/roughness case).", 14, "#d1d9e3"))
    parts.append(svg_text(48, 1126, f"At 512/proposal: NDF {ndf_512['sequenceVariantMisses']}/384 misses; visible-normal {vndf_512['sequenceVariantMisses']}/384.", 14))
    parts.append(svg_text(48, 1152, f"At 1,024/proposal: NDF {ndf_1024['sequenceVariantMisses']}/384 misses; visible-normal {vndf_1024['sequenceVariantMisses']}/384. Neither candidate meets the numerical gate.", 14))
    parts.append(svg_text(48, 1190, "Reference: double-precision outgoing-hemisphere GGX midpoint quadrature; 48/48 final-tier pairs converged.", 12, "#aeb9c8"))
    parts.append(svg_text(48, 1214, "Metal timing is a compute-only 320×180 probe using CPU-precomputed directions/PDFs; see PERFORMANCE.md for device, ranges, and exclusions.", 12, "#aeb9c8"))
    parts.append('</svg>')
    return "\n".join(parts) + "\n"


def render_tent(reports: list[dict]) -> str:
    # Reuse the executable's independent checker so a failing or incomplete
    # approximation cannot be turned into a passing comparison figure.
    validator = runpy.run_path(str(Path(__file__).with_name("test-ibl-hdr-heldout.py")))
    flags = ["--tent", "--tent-moving", "--tent-seam"]
    parts = [
        '<svg xmlns="http://www.w3.org/2000/svg" width="1416" height="1080" viewBox="0 0 1416 1080" '
        'role="img" aria-labelledby="title explanation" font-family="Helvetica,Arial,sans-serif">',
        '<title id="title">Specular radiance under six HDR environments</title>',
        '<desc id="explanation">Four roughnesses per view. Within each swatch the left half is '
        'the converged integral and the right is the worst of eight Metal samples. Each turquoise bar '
        'is the largest fraction of the permitted per-channel error used by a shift.</desc>',
        '<rect width="1416" height="1080" fill="#0d1825"/>',
        svg_text(44, 42, "Specular radiance under six HDR environments", 28, weight="bold"),
        svg_text(44, 73, "Left shows the reference. Right shows the Metal sample closest to the error limit. "
                 "The bar shows the share of that limit used.", 16, "#c8d6e3"),
        svg_text(44, 99, "1,024 samples per proposal    /    160 views and materials    /    8 shifts per case    /    "
                 "1,280 GPU comparisons", 15, "#72dac5", "bold")
    ]
    for group, (mode, report) in enumerate(zip(flags, reports, strict=True)):
        validator["verify_report"](report, mode)
        fixtures, poses = validator["fixture_matrix"](mode)
        for col, fixture in enumerate(fixtures):
            x, y = 44 + col * 674, 121 + group * 298
            profile = next(p for p in report["metalProfile"]["profiles"]
                           if p["fixture"] == fixture and p["samplesPerProposal"] == 1024)
            pixels = profile["tent"]["shiftedValues"]
            rows = {(r["view"], r["roughness"]): r["reference"] for r in report["measurements"]
                    if r["fixture"] == fixture}
            parts.append(f'<rect x="{x}" y="{y}" width="654" height="282" rx="8" fill="#182939"/>')
            parts.append(svg_text(x + 18, y + 33, fixture.replace("-", " ").title(), 20, weight="bold"))
            parts.append(svg_text(x + 18, y + 64, "Roughness", 13, "#c8d6e3"))
            step = 536 // len(poses)
            peak = 0.0
            for i, view in enumerate(poses):
                left = x + 108 + i * step
                parts.append(svg_text(left, y + 64, f"View {i + 1}", 13, "#c8d6e3"))
                for j, r in enumerate(ROUGHNESSES):
                    top = y + 78 + j * 49
                    if not i:
                        parts.append(svg_text(x + 18, top + 20, f"{r:.2f}", 15))
                    truth = rows[(view, r)]

                    def error(rgb):
                        return max(abs(a - b) / max(0.01, 0.03 * abs(b)) for a, b in zip(rgb, truth))

                    gpu = max((frame[4 * i + j] for frame in pixels), key=error)
                    fraction = error(gpu)
                    peak = max(peak, fraction)
                    half = (step - 10) // 2
                    for side, rgb in enumerate((truth, gpu)):
                        parts.append(f'<rect x="{left + side * (half + 1)}" y="{top}" width="{half}" '
                                     f'height="28" fill="{display_color(rgb)}"/>')
                    for ratio, color in ((1, "#374d5d"), (fraction, "#72dac5")):
                        parts.append(f'<rect x="{left}" y="{top + 32}" width="{(2 * half + 1) * ratio:.2f}" '
                                     f'height="4" fill="{color}"/>')
            parts.append(svg_text(x + 490, y + 33, f"Peak {peak:.1%} of limit", 15, "#72dac5"))
    parts.append(svg_text(44, 1039, "Compared in linear RGB before display mapping. Per-channel limit is the larger of "
                          "0.01 and 3% of the reference. Camera order follows each report.", 15, "#c8d6e3"))
    parts.append(svg_text(44, 1064, "The samples use fixed synthetic maps. Scene rendering, frame pacing and "
                          "display quality require separate measurements.", 14, "#9fb5c8"))
    return "\n".join(parts + ["</svg>", ""])


def read_report(path: Path) -> dict:
    if len(str(path)) > 4096:
        raise SystemExit("paths must not exceed 4,096 characters")
    with path.open("rb") as stream:
        data = stream.read(8 * 1024**2 + 1)
    if len(data) > 8 * 1024**2:
        raise SystemExit("report exceeds 8 MiB")
    return json.loads(data)


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("report", type=Path, help="JSON from --ibl-hdr-heldout-report")
    parser.add_argument("output", type=Path, help="destination SVG path")
    parser.add_argument("--tent", nargs=2, type=Path, metavar=("MOVING", "SEAM"),
                        help="draw all three tent reports, using the original matrix as report")
    args = parser.parse_args()
    if len(str(args.report)) > 4096 or len(str(args.output)) > 4096:
        raise SystemExit("paths must not exceed 4,096 characters")
    report = read_report(args.report)
    svg = render_tent([report, *(read_report(path) for path in args.tent)]) if args.tent else render(report)
    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(svg, encoding="utf-8")
    print(f"Wrote {args.output} ({len(svg.encode('utf-8'))} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
