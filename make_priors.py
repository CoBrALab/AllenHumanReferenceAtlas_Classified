#!/usr/bin/env python3
"""Build probabilistic tissue priors from classify.nii.gz for ANTs Atropos.

For each tissue class 1-8 we make a binary mask, blur it with a 2 mm FWHM
Gaussian (so hard label boundaries become soft probabilities), then normalize
across the 8 classes so the priors form a per-voxel probability distribution.

Outputs prior01.nii.gz .. prior08.nii.gz (float32, values 0..1), where priorNN
corresponds to tissue class NN, Atropos-ready as `-p prior%02d.nii.gz -k 8`.
"""
import math

import numpy as np
import SimpleITK as sitk

SRC = "classify.nii.gz"
FWHM = 2.0  # mm
EPS = 1e-4  # support threshold; below this (Gaussian tails in background) -> 0

NAMES = {0: "background", 1: "cerebrospinalFluid", 2: "grayMatter",
         3: "whiteMatter", 4: "ventricle", 5: "cerebellarGrayMatter",
         6: "cerebellarWhiteMatter", 7: "brainStem", 8: "deepGrayMatter"}

CLASSES = range(1, 9)  # priors for tissue classes 1..8


def main():
    sigma = FWHM / (2.0 * math.sqrt(2.0 * math.log(2.0)))  # mm
    img = sitk.ReadImage(SRC)
    arr = sitk.GetArrayFromImage(img)
    print(f"read {SRC}: size={img.GetSize()} spacing={img.GetSpacing()} "
          f"FWHM={FWHM}mm -> sigma={sigma:.4f}mm")

    # smooth each class mask in physical space (sigma in mm, spacing-aware)
    smoothed = {}
    for c in CLASSES:
        mask = (arr == c).astype(np.float32)
        mimg = sitk.GetImageFromArray(mask)
        mimg.CopyInformation(img)
        # DiscreteGaussian (non-negative separable kernel) keeps the smoothed
        # mask in [0,1]; the recursive/IIR Gaussian overshoots negative and
        # breaks the normalization ratio near the support boundary.
        simg = sitk.DiscreteGaussian(mimg, variance=sigma ** 2,
                                     useImageSpacing=True)
        smoothed[c] = np.clip(sitk.GetArrayFromImage(simg), 0.0, None)

    # normalize across classes where there is real support
    total = np.zeros_like(arr, dtype=np.float32)
    for c in CLASSES:
        total += smoothed[c]
    support = total > EPS

    print(f"\n{'file':<18}{'tissue':<24}{'peak':>8}{'nonzero vox':>14}")
    for c in CLASSES:
        prior = np.zeros_like(total)
        prior[support] = smoothed[c][support] / total[support]
        prior = prior.astype(np.float32)

        out = sitk.GetImageFromArray(prior)
        out.CopyInformation(img)
        path = f"prior{c:02d}.nii.gz"
        sitk.WriteImage(out, path)

        nz = int(np.count_nonzero(prior))
        flag = "  <- ALL-ZERO (empty class)" if nz == 0 else ""
        print(f"  {path:<16}{NAMES[c]:<24}{prior.max():>8.4f}{nz:>14}{flag}")

    # verification: priors sum to 1 in support, 0 elsewhere
    s = np.zeros_like(total)
    for c in CLASSES:
        p = sitk.GetArrayFromImage(sitk.ReadImage(f"prior{c:02d}.nii.gz"))
        s += p
    in_support = s[support]
    bg = s[~support]
    print(f"\nsum-in-support: min={in_support.min():.6f} max={in_support.max():.6f} "
          f"(expect ~1.0)")
    print(f"sum-outside-support: max={bg.max():.6f} (expect 0.0)")
    # range check is the real guard: Sum/total==1 is identity, but each prior
    # must independently lie in [0,1] (broken by negative smoothing overshoot).
    gmin, gmax = float("inf"), float("-inf")
    for c in CLASSES:
        p = sitk.GetArrayFromImage(sitk.ReadImage(f"prior{c:02d}.nii.gz"))
        gmin, gmax = min(gmin, float(p.min())), max(gmax, float(p.max()))
    print(f"per-prior value range: [{gmin:.6f}, {gmax:.6f}] (expect within [0,1])")
    ok = (abs(in_support.min() - 1.0) < 1e-4 and abs(in_support.max() - 1.0) < 1e-4
          and bg.max() == 0.0 and gmin >= -1e-6 and gmax <= 1.0 + 1e-6)
    print(f"normalization: {'CONSISTENT' if ok else 'INVESTIGATE'}")


if __name__ == "__main__":
    main()
