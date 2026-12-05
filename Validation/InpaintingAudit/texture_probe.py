"""Evaluate conservative donor-detail transfer offline, without altering Lumora."""
import argparse
from pathlib import Path
import cv2 as cv
import numpy as np
from metrics import luma


def image(path):
    return cv.imread(str(path))[:, :, ::-1].astype(np.float32) / 255


def mask(path):
    return cv.imread(str(path), cv.IMREAD_GRAYSCALE) > 127


def evaluate(folder, photo):
    patch = folder / "complete-mask.png"
    if not patch.exists():
        return
    original = image(folder / ("input.jpg" if photo else "input.png"))
    rendered = image(patch)
    if photo:
        coverage = mask(folder / "object.png") | mask(folder / "manual-shadow.png")
    else:
        coverage = mask(folder / "complete-mask-coverage.png")
    height, width = coverage.shape
    scale = min(1, 360 / max(width, height))
    size = (round(width * scale), round(height * scale))
    small_mask = cv.resize(coverage.astype(np.uint8), size, interpolation=cv.INTER_NEAREST)
    distance = cv.distanceTransform(1 - small_mask, cv.DIST_L2, 5)
    ring = ((distance >= 3) & (distance <= 9)).astype(np.uint8)
    x, y, w, h = cv.boundingRect(ring)
    if not ring.any():
        return
    region = np.s_[y:y+h, x:x+w]
    lum = luma(cv.resize(original, size, interpolation=cv.INTER_AREA))
    smooth = cv.GaussianBlur(lum, (0, 0), 2)
    detail = lum - smooth
    similarity = cv.matchTemplate(detail, detail[region], cv.TM_CCORR_NORMED, mask=ring[region])
    ring_template = ring[region].astype(np.float32)
    mean = cv.matchTemplate(smooth, ring_template, cv.TM_CCORR) / ring.sum()
    overlap = cv.matchTemplate(small_mask.astype(np.float32), small_mask[region].astype(np.float32), cv.TM_CCORR)
    same_exposure = abs(mean - smooth[ring > 0].mean()) < 0.065
    similarity[~np.isfinite(similarity) | ~same_exposure | (overlap >= 1)] = -1
    row, col = np.unravel_index(similarity.argmax(), similarity.shape)
    score = similarity[row, col]
    if score < 0.72 or np.std(detail[ring > 0]) < 0.014:
        print(f"{folder.name},{score:.3f},no donor")
        return
    dx, dy = (col - x) / scale, (row - y) / scale
    donor = cv.warpAffine(original, np.float32([[1, 0, -dx], [0, 1, -dy]]),
                          (width, height), borderMode=cv.BORDER_REFLECT_101)
    sigma = 2 / scale
    donor_detail = donor - cv.GaussianBlur(donor, (0, 0), sigma)
    model_detail = rendered - cv.GaussianBlur(rendered, (0, 0), sigma)
    weight = np.minimum(1, cv.distanceTransform(coverage.astype(np.uint8), cv.DIST_L2, 5) * scale / 5)
    result = np.clip(rendered + 0.72 * (donor_detail - model_detail) * weight[:, :, None], 0, 1)
    if not photo:
        reference = image(folder / "truth.png")
        mse = np.mean((result[coverage] - reference[coverage]) ** 2)
        baseline = np.mean((rendered[coverage] - reference[coverage]) ** 2)
        print(f"{folder.name},{score:.3f},MSE ratio {mse / baseline:.3f}")
    else:
        print(f"{folder.name},{score:.3f},no ground truth")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("corpus", type=Path)
    parser.add_argument("--photos", type=Path)
    args = parser.parse_args()
    for path in sorted(args.corpus.iterdir()):
        evaluate(path, False)
    if args.photos:
        for path in sorted(args.photos.iterdir()):
            evaluate(path, True)
