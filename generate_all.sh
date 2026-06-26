#!/usr/bin/env bash
#
# Build everything from scratch: download the external inputs, generate the
# brain mask, and run the full classification + priors pipeline end to end.
#
# Downloads:
#   voxel_count.csv             - Allen ontology (3,317 structures)
#   annotation_full.nii.gz      - Allen label volume (structure ids per voxel)
#   mni_icbm152_t1_tal_nlin_sym_09b_hires.nii.gz
#                               - MNI ICBM152 2009b hires T1 (the mask is
#                                 derived from this with SynthStrip)
#
# Generates:
#   *_synthstrip_mask.nii.gz    - brain mask (SynthStrip)
#   tissue_map*.lut             - ontology -> tissue lookup tables
#   classify.nii.gz             - 9-class tissue segmentation
#   prior01..08.nii.gz          - probabilistic priors for ANTs Atropos
#   classify_{4,3}class.nii.gz + prior_{4,3}class_0N.nii.gz
#                               - coarser CSF/GM/WM(/DeepGM) schemes
#   classify_cbmerge.nii.gz + prior_cbmerge_0N.nii.gz
#                               - 9-class with cerebellar GM+WM merged
#
# map.csv (the 9 tissue classes) ships in this repo and is NOT downloaded.
#
# Idempotent: existing inputs and mask are skipped; the pipeline stages always
# re-run (regenerating the outputs is the point). Force a fresh download/mask by
# deleting the target first.
#
# Requirements: curl, unzip, gzip, uv, and SynthStrip (only if the mask is not
# already present). Override the SynthStrip command via SYNTHSTRIP=... .
# Python deps (SimpleITK, numpy) are declared in requirements.txt and pulled in
# per stage by `uv run --with-requirements`; no venv is managed by this script.
#
# Sources:
#   https://community.brain-map.org/t/allen-human-reference-atlas-3d-2020-new/405
#   https://download.alleninstitute.org/informatics-archive/allen_human_reference_atlas_3d_2020/version_1/
#   http://www.bic.mni.mcgill.ca/~vfonov/icbm/2009/
#   https://surfer.nmr.mgh.harvard.edu/docs/synthstrip/

set -euo pipefail

ALLEN="https://download.alleninstitute.org/informatics-archive/allen_human_reference_atlas_3d_2020/version_1"
MNI_ZIP_URL="http://www.bic.mni.mcgill.ca/~vfonov/icbm/2009/mni_icbm152_nlin_sym_09b_nifti.zip"
T1="mni_icbm152_t1_tal_nlin_sym_09b_hires.nii.gz"
MASK="mni_icbm152_t1_tal_nlin_sym_09b_hires_synthstrip_mask.nii.gz"
SYNTHSTRIP="${SYNTHSTRIP:-synthstrip}"

# resolve to the directory of this script so it works from anywhere
cd "$(dirname "$(readlink -f "$0")")"

for dep in curl unzip gzip uv; do
    command -v "$dep" >/dev/null 2>&1 || { echo "ERROR: '$dep' not found on PATH" >&2; exit 1; }
done

fetch() {  # url  dest
    local url="$1" dest="$2"
    if [[ -s "$dest" ]]; then
        echo "skip   $dest (already present)"
        return
    fi
    echo "get    $dest"
    curl -fL --retry 3 --connect-timeout 30 -o "$dest.part" "$url"
    mv "$dest.part" "$dest"
}

# --- Allen ontology + label volume ---------------------------------------
fetch "$ALLEN/examples/voxel_count/voxel_count.csv" "voxel_count.csv"
fetch "$ALLEN/annotation_full.nii.gz"               "annotation_full.nii.gz"

# --- MNI ICBM152 2009b hires T1 (zip -> extract -> gzip) ------------------
if [[ -s "$T1" ]]; then
    echo "skip   $T1 (already present)"
else
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    echo "get    $(basename "$MNI_ZIP_URL")"
    curl -fL --retry 3 --connect-timeout 30 -o "$tmp/mni.zip" "$MNI_ZIP_URL"
    unzip -q -o "$tmp/mni.zip" -d "$tmp"
    # the hires T1 inside the archive (uncompressed .nii) -> gzip to repo
    src="$(find "$tmp" -iname 'mni_icbm152_t1_tal_nlin_sym_09b_hires.nii' -print -quit)"
    [[ -n "$src" ]] || { echo "ERROR: hires T1 not found in archive" >&2; exit 1; }
    echo "pack   $T1"
    gzip -c "$src" > "$T1.part"
    mv "$T1.part" "$T1"
fi

# --- brain mask (SynthStrip) ---------------------------------------------
if [[ -s "$MASK" ]]; then
    echo "skip   $MASK (already present)"
elif command -v "$SYNTHSTRIP" >/dev/null 2>&1; then
    echo "strip  $MASK"
    "$SYNTHSTRIP" -i "$T1" -m "$MASK"
else
    echo "ERROR: '$SYNTHSTRIP' not found and $MASK is missing." >&2
    echo "       Install SynthStrip (https://surfer.nmr.mgh.harvard.edu/docs/synthstrip/)," >&2
    echo "       set SYNTHSTRIP=<cmd>, or supply the mask file, then re-run." >&2
    exit 1
fi

# --- pipeline (uv resolves deps from requirements.txt per run) -----------
run() { uv run --with-requirements requirements.txt python "$@"; }

echo "=== stage 1: classify_tissue.py (build LUTs) ==="
run classify_tissue.py
echo "=== stage 2: apply_classification.py (relabel + CSF fill) ==="
run apply_classification.py
echo "=== stage 3: make_priors.py (probabilistic priors) ==="
run make_priors.py
echo "=== stage 4: make_coarse.py (4-class, 3-class, cbmerge schemes) ==="
run make_coarse.py

echo
echo "Done. Final outputs:"
ls -1 tissue_map.lut tissue_map_annotated.lut classify.nii.gz prior0[1-8].nii.gz \
      classify_4class.nii.gz prior_4class_0[1-4].nii.gz \
      classify_3class.nii.gz prior_3class_0[1-3].nii.gz \
      classify_cbmerge.nii.gz prior_cbmerge_0[1-7].nii.gz 2>/dev/null \
    | sed 's/^/  /'
