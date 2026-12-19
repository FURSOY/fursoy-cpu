#!/usr/bin/env bash
# =============================================================================
# Fursoy Slice-3.5 S35-M2 EC2 Spot Cloud-Init / User-Data Runner
# =============================================================================
# Safety invariants (docs/architecture/slice35-v1.md):
#   1. Hard boot watchdog (`sudo shutdown -h +120`) armed FIRST before any step.
#   2. `trap cleanup EXIT` registered IMMEDIATELY after watchdog — BEFORE env
#      validation — so any misconfigured launch terminates promptly.
#   3. Launch with `--instance-initiated-shutdown-behavior terminate` so every
#      `shutdown -h` terminates the instance immediately.
#   4. Background IMDSv2 Spot 2-minute interruption monitor syncs `.dcp`/logs to
#      S3 immediately upon interruption notice.
#   5. Explicit `git-lfs` pre-check before `hdk_setup.sh`.
#   6. Zero SSH keys or AWS credentials in this script — uses EC2 IAM Instance
#      Profile exclusively.
#
# Required environment overrides (injected via wrapper or userdata header):
#   S3_BUCKET_URI      e.g. s3://<FURSOY_S3_BUCKET>/s35-m2
#   FURSOY_REPO_URL    git HTTPS URL (or s3:// tarball URI) for fursoy-cpu
#   FURSOY_GIT_REF     exact commit SHA to build (never unpinned main)
# Optional overrides:
#   FURSOY_NUM_HARTS   default 1 (S35-M2 quick synth + N=2 fit gate)
#   FURSOY_CPU_CLK_DIV default 40.0 (25 MHz)
#   WATCHDOG_MINUTES   default 120 (hard kill cap)
# =============================================================================
set -euo pipefail

WATCHDOG_MINUTES="${WATCHDOG_MINUTES:-120}"
# 1. Arm hard watchdog FIRST before any network/validation/build step
sudo shutdown -h "+${WATCHDOG_MINUTES}" "Fursoy S35-M2 hard watchdog (${WATCHDOG_MINUTES}m cap)" || true

LOG_FILE="/var/log/fursoy_s35_m2.log"
WORK_ROOT="/opt/fursoy_s35"
FURSOY_DIR="${WORK_ROOT}/fursoy-cpu"
AWS_FPGA_DIR="${WORK_ROOT}/aws-fpga"
SYNTH_OUT_DIR="${WORK_ROOT}/s35_m2_synth"
SPOT_MON_PID=""

sync_artifacts() {
    local suffix="$1"
    if [[ -z "${S3_BUCKET_URI:-}" ]]; then
        echo "[S35-M2 SYNC] S3_BUCKET_URI unset; skipping S3 upload (${suffix})."
        return 0
    fi
    echo "[S35-M2 SYNC] Uploading artifacts to ${S3_BUCKET_URI%/}/${suffix}/ ..."
    if [[ -d "${SYNTH_OUT_DIR}" ]]; then
        aws s3 sync "${SYNTH_OUT_DIR}" "${S3_BUCKET_URI%/}/${suffix}/" --no-progress || true
    fi
    if [[ -f "${LOG_FILE}" ]]; then
        aws s3 cp "${LOG_FILE}" "${S3_BUCKET_URI%/}/${suffix}/fursoy_s35_m2.log" --no-progress || true
    fi
}

cleanup() {
    local rc=$?
    echo "[S35-M2 CLEANUP] Exit code=${rc} UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -n "${SPOT_MON_PID}" ]]; then
        kill "${SPOT_MON_PID}" 2>/dev/null || true
    fi
    sync_artifacts "s35-m2-final"
    echo "[S35-M2 CLEANUP] Triggering immediate shutdown (InstanceInitiatedShutdownBehavior=terminate)..."
    sudo shutdown -h now "Fursoy S35-M2 finished (rc=${rc})" || true
}
# 2. Register EXIT trap IMMEDIATELY BEFORE required env var checks
trap cleanup EXIT

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "[S35-M2 USERDATA] Started UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "[S35-M2 USERDATA] Hard watchdog armed: +${WATCHDOG_MINUTES} min"

S3_BUCKET_URI="${S3_BUCKET_URI:?S3_BUCKET_URI must be set}"
FURSOY_REPO_URL="${FURSOY_REPO_URL:?FURSOY_REPO_URL must be set}"
FURSOY_GIT_REF="${FURSOY_GIT_REF:?FURSOY_GIT_REF must be set}"
AWS_FPGA_COMMIT="${AWS_FPGA_COMMIT:-e023d3b325a1c2215f30a16d7865322daa820929}"
FURSOY_NUM_HARTS="${FURSOY_NUM_HARTS:-1}"
FURSOY_CPU_CLK_DIV="${FURSOY_CPU_CLK_DIV:-40.0}"

# Background IMDSv2 Spot 2-minute interruption monitor
start_spot_monitor() {
    (
        while true; do
            token="$(curl -sS -m 2 -X PUT "http://169.254.169.254/latest/api/token" \
                -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || true)"
            if [[ -n "${token}" ]]; then
                http_code="$(curl -sS -m 2 -o /tmp/spot_action.json -w "%{http_code}" \
                    -H "X-aws-ec2-metadata-token: ${token}" \
                    "http://169.254.169.254/latest/meta-data/spot/instance-action" 2>/dev/null || echo "000")"
                if [[ "${http_code}" == "200" ]]; then
                    echo "[S35-M2 SPOT MONITOR] 2-minute Spot interruption notice received!"
                    cat /tmp/spot_action.json || true
                    sync_artifacts "s35-m2-spot-interrupt"
                    break
                fi
            fi
            sleep 5
        done
    ) &
    SPOT_MON_PID=$!
    echo "[S35-M2 USERDATA] Spot interruption monitor started (PID=${SPOT_MON_PID})"
}

mkdir -p "${WORK_ROOT}" "${SYNTH_OUT_DIR}"
start_spot_monitor

# 3. Verify git-lfs is installed before fetching AWS F2 HDK / sourcing hdk_setup.sh
if ! command -v git-lfs >/dev/null 2>&1 && ! git lfs version >/dev/null 2>&1; then
    echo "[S35-M2 ERROR] git-lfs not found in PATH. Required by AWS F2 HDK IP checkpoints." >&2
    echo "[S35-M2 HINT]  Install git-lfs on the AMI (e.g., sudo apt-get install -y git-lfs || sudo dnf install -y git-lfs) and re-run." >&2
    exit 1
fi
git lfs install --skip-repo || true

# 4. Fetch pinned Fursoy repo (supports s3:// tarball or git URL)
if [[ "${FURSOY_REPO_URL}" == s3://* ]]; then
    echo "[S35-M2] Downloading source tarball from ${FURSOY_REPO_URL}..."
    aws s3 cp "${FURSOY_REPO_URL}" "${WORK_ROOT}/fursoy-src.tar.gz" --no-progress
    mkdir -p "${FURSOY_DIR}"
    tar -xzf "${WORK_ROOT}/fursoy-src.tar.gz" -C "${FURSOY_DIR}"
else
    echo "[S35-M2] Cloning ${FURSOY_REPO_URL} @ ${FURSOY_GIT_REF}..."
    git clone "${FURSOY_REPO_URL}" "${FURSOY_DIR}"
    git -C "${FURSOY_DIR}" checkout --detach "${FURSOY_GIT_REF}"
fi

# 5. Fetch or verify pinned AWS F2 HDK commit
if [[ ! -d "${AWS_FPGA_DIR}/.git" ]]; then
    echo "[S35-M2] Cloning aws/aws-fpga (branch f2) @ ${AWS_FPGA_COMMIT}..."
    git clone --branch f2 https://github.com/aws/aws-fpga.git "${AWS_FPGA_DIR}"
fi
git -C "${AWS_FPGA_DIR}" checkout --detach "${AWS_FPGA_COMMIT}"

# 6. Source Xilinx Vivado (AWS FPGA Developer AMI standard path) + AWS F2 HDK
set +u
if [[ -f /opt/Xilinx/Vivado/2024.1/settings64.sh ]]; then
    source /opt/Xilinx/Vivado/2024.1/settings64.sh
elif [[ -f /tools/Xilinx/Vivado/2024.1/settings64.sh ]]; then
    source /tools/Xilinx/Vivado/2024.1/settings64.sh
else
    VIVADO_SETTINGS="$(find /opt /tools -maxdepth 4 -name settings64.sh 2>/dev/null | head -n 1 || true)"
    if [[ -n "${VIVADO_SETTINGS}" ]]; then
        source "${VIVADO_SETTINGS}"
    fi
fi
pushd "${AWS_FPGA_DIR}" >/dev/null
source "${AWS_FPGA_DIR}/hdk_setup.sh"
popd >/dev/null
set -u

# 7. Run S35-M2 Quick N=1 Synth + BRAM + CDC Gate + Fit Analysis
export FURSOY_REPO_DIR="${FURSOY_DIR}"
export FURSOY_NUM_HARTS
export FURSOY_CPU_CLK_DIV
export FURSOY_SYNTH_OUT_DIR="${SYNTH_OUT_DIR}"
export S3_BUCKET_URI

bash "${FURSOY_DIR}/fpga/aws_f2/build/scripts/run_s35_m2_quick_synth.sh"

echo "[S35-M2 USERDATA] Synthesis & fit analysis succeeded cleanly."
