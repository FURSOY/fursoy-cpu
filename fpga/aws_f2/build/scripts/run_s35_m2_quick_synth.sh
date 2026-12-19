#!/usr/bin/env bash
# =============================================================================
# Fursoy Slice-3.5 S35-M2 Quick N=1 Vivado Synth + BRAM + CDC Gate Runner
# =============================================================================
# Runs fast N=1 (SMP_COHERENCE_EN=1) synthesis ONLY (~30-45 min on r7i.4xlarge
# Spot; skips redundant N=1 P&R/AFI when N=2 fits!), syncs synth_opt.dcp +
# reports to S3, and runs analyze_s35_m2_fit.py for immediate N=2 go/no-go.
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
export FURSOY_REPO_DIR="${FURSOY_REPO_DIR:-$(cd "${SCRIPT_DIR}/../../../.." && pwd)}"
export FURSOY_NUM_HARTS="${FURSOY_NUM_HARTS:-1}"
export FURSOY_CPU_CLK_DIV="${FURSOY_CPU_CLK_DIV:-40.0}"
export FURSOY_EN_DDR="${FURSOY_EN_DDR:-1}"
export FURSOY_QUICK_SYNTH_ONLY="1"
export FURSOY_SYNTH_OUT_DIR="${FURSOY_SYNTH_OUT_DIR:-${FURSOY_REPO_DIR}/build/s35_m2_synth}"
S3_BUCKET_URI="${S3_BUCKET_URI:-}"

mkdir -p "${FURSOY_SYNTH_OUT_DIR}"

echo "[S35-M2] Repo: ${FURSOY_REPO_DIR}"
echo "[S35-M2] N=${FURSOY_NUM_HARTS}, CPU_CLK_DIV=${FURSOY_CPU_CLK_DIV}, EN_DDR=${FURSOY_EN_DDR}"
echo "[S35-M2] Output dir: ${FURSOY_SYNTH_OUT_DIR}"

if ! command -v vivado >/dev/null 2>&1; then
    echo "[S35-M2 ERROR] vivado not found in PATH. Source Xilinx settings64.sh & aws-fpga hdk_setup.sh first." >&2
    exit 1
fi

vivado -mode batch \
       -log "${FURSOY_SYNTH_OUT_DIR}/vivado_synth.log" \
       -journal "${FURSOY_SYNTH_OUT_DIR}/vivado_synth.jou" \
       -source "${SCRIPT_DIR}/synth_cl_fursoy.tcl"

python3 -u "${SCRIPT_DIR}/analyze_s35_m2_fit.py" \
    --synth-dir "${FURSOY_SYNTH_OUT_DIR}" \
    --out-json "${FURSOY_SYNTH_OUT_DIR}/s35-m2-synth.json"

if [[ -n "${S3_BUCKET_URI}" ]]; then
    echo "[S35-M2] Syncing synth_opt.dcp + reports to ${S3_BUCKET_URI}..."
    aws s3 sync "${FURSOY_SYNTH_OUT_DIR}" "${S3_BUCKET_URI%/}/s35-m2-synth/" --no-progress
    aws s3 ls "${S3_BUCKET_URI%/}/s35-m2-synth/synth_opt.dcp"
fi

echo "[S35-M2] Quick synthesis gate complete."
