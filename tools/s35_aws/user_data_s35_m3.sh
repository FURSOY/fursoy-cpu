#!/usr/bin/env bash
# =============================================================================
# Fursoy Slice-3.5 S35-M3/M4 EC2 Spot Cloud-Init / User-Data Runner (Full P&R)
# =============================================================================
# Safety invariants (docs/architecture/slice35-v1.md):
#   1. Hard boot watchdog (`sudo shutdown -h +300`) armed FIRST before any step.
#   2. `trap cleanup EXIT` registered IMMEDIATELY after watchdog — BEFORE env
#      validation — so any misconfigured launch terminates promptly.
#   3. Launch with `--instance-initiated-shutdown-behavior terminate` and
#      `DeleteOnTermination=true` on the >= 250 GiB gp3 root volume.
#   4. Background IMDSv2 Spot 2-minute interruption monitor syncs checkpoints,
#      reports, and logs to S3 immediately upon Spot reclaim notice.
#   5. Explicit `git-lfs` pre-check before sourcing `hdk_setup.sh`.
#   6. Zero SSH keys or AWS credentials in this script — uses EC2 IAM Instance
#      Profile exclusively.
#
# Required environment overrides (injected via wrapper or userdata header):
#   S3_BUCKET_URI      e.g. s3://<FURSOY_S3_BUCKET>
#   FURSOY_REPO_URL    s3:// tarball URI (or git HTTPS URL) for fursoy-cpu
#   FURSOY_GIT_REF     exact commit SHA to build (never unpinned main)
# Optional overrides:
#   BUILD_TAG          fixed tag so resumes reuse cached S3 post_synth.dcp
#   S3_PREFIX          default s35-m3
#   FURSOY_NUM_HARTS   default 1 (N=1 SMP_COHERENCE_EN=1 target)
#   FURSOY_CPU_CLK_DIV default 40.0 (25 MHz; 50.0=20 MHz, 60.0=16.67 MHz)
#   CREATE_AFI         default 0 (submit/poll AFI locally after instance stops)
#   WATCHDOG_MINUTES   default 300 (5h hard kill cap)
# =============================================================================
set -euo pipefail
export HOME="${HOME:-/root}"

WATCHDOG_MINUTES="${WATCHDOG_MINUTES:-300}"
# 1. Arm hard watchdog FIRST before any network/validation/build step
sudo shutdown -h "+${WATCHDOG_MINUTES}" "Fursoy S35-M3 hard watchdog (${WATCHDOG_MINUTES}m cap)" || true

LOG_FILE="/var/log/fursoy_s35_m3.log"
WORK_ROOT="/opt/fursoy_s35"
FURSOY_DIR="${WORK_ROOT}/fursoy-cpu"
AWS_FPGA_DIR="${WORK_ROOT}/aws-fpga"
CL_BUILD_DIR="${WORK_ROOT}/cl_fursoy"
S3_PREFIX="${S3_PREFIX:-s35-m3}"
SPOT_MON_PID=""

sync_artifacts() {
    local suffix="$1"
    if [[ -z "${S3_BUCKET_URI:-}" ]]; then
        echo "[S35-M3 SYNC] S3_BUCKET_URI unset; skipping S3 upload (${suffix})."
        return 0
    fi
    local dest="${S3_BUCKET_URI%/}/${S3_PREFIX:-s35-m3}/${suffix}"
    echo "[S35-M3 SYNC] Uploading checkpoints/reports/logs to ${dest}/ ..."
    if [[ -n "${CL_BUILD_DIR:-}" && -d "${CL_BUILD_DIR}/build/checkpoints" ]]; then
        aws s3 sync "${CL_BUILD_DIR}/build/checkpoints" "${dest}/checkpoints/" --no-progress || true
    fi
    if [[ -n "${CL_BUILD_DIR:-}" && -d "${CL_BUILD_DIR}/build/reports" ]]; then
        aws s3 sync "${CL_BUILD_DIR}/build/reports" "${dest}/reports/" --no-progress || true
    fi
    if [[ -n "${LOG_FILE:-}" && -f "${LOG_FILE}" ]]; then
        aws s3 cp "${LOG_FILE}" "${dest}/fursoy_s35_m3.log" --no-progress || true
    fi
}

cleanup() {
    local rc=$?
    set +eu
    echo "[S35-M3 CLEANUP] Exit code=${rc} UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -n "${SPOT_MON_PID:-}" ]]; then
        kill "${SPOT_MON_PID}" 2>/dev/null || true
    fi
    sync_artifacts "final"
    echo "[S35-M3 CLEANUP] Triggering immediate shutdown (InstanceInitiatedShutdownBehavior=terminate)..."
    sudo shutdown -h now "Fursoy S35-M3 finished (rc=${rc})" || true
}
# 2. Register EXIT trap IMMEDIATELY BEFORE required env var checks
trap cleanup EXIT

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "[S35-M3 USERDATA] Started UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "[S35-M3 USERDATA] Hard watchdog armed: +${WATCHDOG_MINUTES} min"

S3_BUCKET_URI="${S3_BUCKET_URI:?S3_BUCKET_URI must be set}"
FURSOY_REPO_URL="${FURSOY_REPO_URL:?FURSOY_REPO_URL must be set}"
FURSOY_GIT_REF="${FURSOY_GIT_REF:?FURSOY_GIT_REF must be set}"
AWS_FPGA_COMMIT="${AWS_FPGA_COMMIT:-e023d3b325a1c2215f30a16d7865322daa820929}"
FURSOY_NUM_HARTS="${FURSOY_NUM_HARTS:-1}"
FURSOY_CPU_CLK_DIV="${FURSOY_CPU_CLK_DIV:-40.0}"
BUILD_TAG="${BUILD_TAG:-$(date -u +%Y_%m_%d-%H%M%S)}"
CREATE_AFI="${CREATE_AFI:-0}"
RESUME_FROM_S3="${RESUME_FROM_S3:-1}"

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
                    echo "[S35-M3 SPOT MONITOR] 2-minute Spot interruption notice received!"
                    cat /tmp/spot_action.json || true
                    sync_artifacts "spot-interrupt"
                    break
                fi
            fi
            sleep 5
        done
    ) &
    SPOT_MON_PID=$!
    echo "[S35-M3 USERDATA] Spot interruption monitor started (PID=${SPOT_MON_PID})"
}

mkdir -p "${WORK_ROOT}"
start_spot_monitor

# 3. Verify git-lfs is installed before fetching AWS F2 HDK / sourcing hdk_setup.sh
if ! command -v git-lfs >/dev/null 2>&1 && ! git lfs version >/dev/null 2>&1; then
    echo "[S35-M3 ERROR] git-lfs not found in PATH. Required by AWS F2 HDK IP checkpoints." >&2
    exit 1
fi
git lfs install --skip-repo || true

# 4. Fetch pinned Fursoy repo (supports s3:// tarball or git URL)
if [[ "${FURSOY_REPO_URL}" == s3://* ]]; then
    echo "[S35-M3] Downloading source tarball from ${FURSOY_REPO_URL}..."
    aws s3 cp "${FURSOY_REPO_URL}" "${WORK_ROOT}/fursoy-src.tar.gz" --no-progress
    mkdir -p "${FURSOY_DIR}"
    tar -xzf "${WORK_ROOT}/fursoy-src.tar.gz" -C "${FURSOY_DIR}"
else
    echo "[S35-M3] Cloning ${FURSOY_REPO_URL} @ ${FURSOY_GIT_REF}..."
    git clone "${FURSOY_REPO_URL}" "${FURSOY_DIR}"
    git -C "${FURSOY_DIR}" checkout --detach "${FURSOY_GIT_REF}"
fi

# 5. Fetch or verify pinned AWS F2 HDK commit
if [[ ! -d "${AWS_FPGA_DIR}/.git" ]]; then
    echo "[S35-M3] Cloning aws/aws-fpga (branch f2) @ ${AWS_FPGA_COMMIT}..."
    git clone --branch f2 https://github.com/aws/aws-fpga.git "${AWS_FPGA_DIR}"
fi
git -C "${AWS_FPGA_DIR}" checkout --detach "${AWS_FPGA_COMMIT}"

# 6. Source Xilinx Vivado + AWS F2 HDK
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

# 7. Run S35-M3/M4 Full AWS F2 Small-Shell P&R + Hard Gates + Developer_CL.tar
export WORK_ROOT
export FURSOY_REPO_DIR="${FURSOY_DIR}"
export FURSOY_NUM_HARTS
export FURSOY_CPU_CLK_DIV
export BUILD_TAG
export S3_BUCKET_URI
export S3_PREFIX
export RESUME_FROM_S3
export CREATE_AFI

bash "${FURSOY_DIR}/fpga/aws_f2/build/scripts/run_s35_m3_build_afi.sh"

echo "[S35-M3 USERDATA] Full-HDK P&R and Developer_CL.tar packaging succeeded cleanly."
