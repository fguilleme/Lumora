"""Measure reconstruction against a clean reference on the same selected pixels."""
import argparse
import csv
from pathlib import Path
import cv2 as cv
import numpy as np

MODES = ("baseline", "adaptive", "whole", "auto-shadow", "complete-mask", "source512",
         "lama-only", "pad-0", "pad-4", "pad-8", "pad-16", "pad-32")


def luma(rgb):
    linear = np.where(rgb <= 0.04045, rgb / 12.92, ((rgb + 0.055) / 1.055) ** 2.4)
    return (linear @ np.array((0.2126, 0.7152, 0.0722), np.float32)).astype(np.float32)


def local_ssim(a, b):
    def gaussian(x):
        return cv.GaussianBlur(x, (11, 11), 1.5)
    ma, mb = gaussian(a), gaussian(b)
    va, vb = gaussian(a * a) - ma * ma, gaussian(b * b) - mb * mb
    cab = gaussian(a * b) - ma * mb
    return ((2 * ma * mb + 0.0001) * (2 * cab + 0.0009)
            / ((ma * ma + mb * mb + 0.0001) * (va + vb + 0.0009)))


def rgb(path):
    return cv.imread(str(path))[:, :, ::-1]


def grayscale(path):
    return cv.imread(str(path), cv.IMREAD_GRAYSCALE)


def measure(root):
    for folder in sorted(root.iterdir()):
        if not (folder / "truth.png").is_file():
            continue
        truth_bytes = rgb(folder / "truth.png")
        truth = truth_bytes.astype(np.float32) / 255
        ty = luma(truth)
        source = rgb(folder / "input.png")
        object_mask = grayscale(folder / "object.png") > 127
        shadow = (grayscale(folder / "shadow.png") > 15) & ~object_mask
        target = object_mask | shadow
        estimate = grayscale(folder / "shadow-proposed.png") > 127
        precision = (estimate & shadow).sum() / estimate.sum() if estimate.any() else None
        recall = (estimate & shadow).sum() / shadow.sum() if shadow.any() else None
        boundary = cv.dilate(target.astype(np.uint8), np.ones((13, 13), np.uint8)) > 0
        reference_edges = cv.Canny(truth_bytes, 42, 105) > 0
        perimeter_edges = reference_edges & boundary & target
        high_truth = ty - cv.GaussianBlur(ty, (0, 0), 1.4)
        for mode in MODES:
            path = folder / f"{mode}.png"
            if not path.is_file():
                continue
            repaired_bytes = rgb(path)
            repaired = repaired_bytes.astype(np.float32) / 255
            ry = luma(repaired)
            high_repair = ry - cv.GaussianBlur(ry, (0, 0), 1.4)
            errors = np.abs(ty - ry)
            mse = np.mean((truth[target] - repaired[target]) ** 2)
            coverage_path = folder / f"{mode}-coverage.png"
            # Allow the sub-byte alpha tail in the exported 8-bit matte and count
            # 8-bit channel errors away from its resampling boundary.
            outside_errors = None
            if coverage_path.is_file():
                coverage = grayscale(coverage_path) > 0
                outside = cv.dilate(coverage.astype(np.uint8), np.ones((3, 3), np.uint8)) == 0
                outside_errors = (source[outside] != repaired_bytes[outside]).any(axis=1).sum()
            close_edges = cv.dilate((cv.Canny(repaired_bytes, 42, 105) > 0).astype(np.uint8),
                                    np.ones((5, 5), np.uint8)) > 0
            yield {
                "scene": folder.name,
                "mode": mode,
                "psnr_srgb_db": float(-10 * np.log10(max(1e-12, mse))),
                "ssim_linear_luma": float(local_ssim(ty, ry)[target].mean()),
                "luma_mae": float(errors[target].mean()),
                "shadow_luma_mae": float(errors[shadow].mean()) if shadow.any() else None,
                "high_frequency_energy_ratio": float(np.std(high_repair[target]) / max(1e-6, np.std(high_truth[target]))),
                "edge_recall_within_2px": float(close_edges[perimeter_edges].mean()) if perimeter_edges.any() else None,
                "changed_pixels_outside_1px_guard": outside_errors,
                "shadow_proposal_precision": precision,
                "shadow_proposal_recall": recall,
            }


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("corpus", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    rows = list(measure(args.corpus))
    with args.output.open("w", newline="") as output:
        writer = csv.DictWriter(output, fieldnames=rows[0].keys(), lineterminator="\n")
        writer.writeheader()
        writer.writerows(rows)
