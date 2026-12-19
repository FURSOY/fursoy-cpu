#!/usr/bin/env bash
# =============================================================================
# Fursoy Slice-3.5 S35-M5 EC2 f2.6xlarge Real-FPGA Bring-Up & Soak User-Data
# =============================================================================
# Safety invariants (docs/architecture/slice35-v1.md):
#   1. Hard boot watchdog (`sudo shutdown -h +150`) armed FIRST before any step.
#   2. `trap cleanup EXIT` registered IMMEDIATELY after watchdog — BEFORE env
#      validation — with `set +eu` inside `cleanup()` so S3 artifact upload and
#      `sudo shutdown -h now` (`InstanceInitiatedShutdownBehavior=terminate`)
#      are 100% guaranteed on success OR error.
#   3. Background IMDSv2 Spot 2-minute interruption monitor syncs console logs,
#      heartbeats, and `s35_m5_run_summary.json` to S3 immediately upon reclaim.
#   4. Zero SSH keys or AWS credentials in this script — uses EC2 IAM Instance
#      Profile exclusively.
#
# Required environment overrides (injected via userdata header):
#   S3_BUCKET_URI      e.g. s3://<FURSOY_S3_BUCKET>
#   FURSOY_REPO_URL    s3:// tarball URI for fursoy-cpu
#   S3_BUNDLE_PREFIX   s3://.../s35-m5/bundle (fw_jump_n1_fpga.bin, Image, alpine_riscv64_1gib_m5.ext4.gz)
#   AGFI_ID            target AWS F2 AGFI ID (agfi-...)
# Optional overrides:
#   S3_PREFIX          default s35-m5
#   AFI_ID             optional AWS F2 AFI ID (afi-...)
#   SOAK_MINUTES       default 35
#   WATCHDOG_MINUTES   default 150
# =============================================================================
set -euo pipefail
export HOME="${HOME:-/root}"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

WATCHDOG_MINUTES="${WATCHDOG_MINUTES:-150}"
# 1. Arm hard watchdog FIRST before any network/validation/FPGA step
sudo shutdown -h "+${WATCHDOG_MINUTES}" "Fursoy S35-M5 hard watchdog (${WATCHDOG_MINUTES}m cap)" || true

LOG_FILE="/var/log/fursoy_s35_m5.log"
WORK_ROOT="/opt/fursoy_s35_m5"
FURSOY_DIR="${WORK_ROOT}/fursoy-cpu"
BUNDLE_DIR="${WORK_ROOT}/bundle"
OUT_DIR="${WORK_ROOT}/out"
S3_PREFIX="${S3_PREFIX:-s35-m5}"
SPOT_MON_PID=""

sync_artifacts() {
    local suffix="$1"
    if [[ -z "${S3_BUCKET_URI:-}" ]]; then
        echo "[S35-M5 SYNC] S3_BUCKET_URI unset; skipping S3 upload (${suffix})."
        return 0
    fi
    local dest="${S3_BUCKET_URI%/}/${S3_PREFIX:-s35-m5}/${suffix}"
    echo "[S35-M5 SYNC] Uploading logs & forensics to ${dest}/ ..."
    if [[ -n "${OUT_DIR:-}" && -d "${OUT_DIR}" ]]; then
        aws s3 sync "${OUT_DIR}" "${dest}/out/" --exclude "*.ext4" --exclude "extracted_s35_persist_64m.bin" --no-progress || true
    fi
    if [[ -n "${LOG_FILE:-}" && -f "${LOG_FILE}" ]]; then
        aws s3 cp "${LOG_FILE}" "${dest}/fursoy_s35_m5.log" --no-progress || true
    fi
}

cleanup() {
    local rc=$?
    set +eu
    echo "[S35-M5 CLEANUP] Exit code=${rc} UTC=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    if [[ -n "${SPOT_MON_PID:-}" ]]; then
        kill "${SPOT_MON_PID}" 2>/dev/null || true
    fi
    sync_artifacts "final"
    echo "[S35-M5 CLEANUP] Triggering immediate shutdown (InstanceInitiatedShutdownBehavior=terminate)..."
    sudo shutdown -h now "Fursoy S35-M5 finished (rc=${rc})" || true
}
# 2. Register EXIT trap IMMEDIATELY BEFORE required env var checks
trap cleanup EXIT

exec > >(tee -a "${LOG_FILE}") 2>&1

echo "[S35-M5 USERDATA] Started UTC: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
echo "[S35-M5 USERDATA] Hard watchdog armed: +${WATCHDOG_MINUTES} min"

S3_BUCKET_URI="${S3_BUCKET_URI:?S3_BUCKET_URI must be set}"
FURSOY_REPO_URL="${FURSOY_REPO_URL:?FURSOY_REPO_URL must be set}"
S3_BUNDLE_PREFIX="${S3_BUNDLE_PREFIX:?S3_BUNDLE_PREFIX must be set}"
AWS_FPGA_COMMIT="${AWS_FPGA_COMMIT:-e023d3b325a1c2215f30a16d7865322daa820929}"
AWS_FPGA_DIR="${WORK_ROOT}/aws-fpga"
AGFI_ID="${AGFI_ID:?AGFI_ID must be set}"
AFI_ID="${AFI_ID:-}"
SOAK_MINUTES="${SOAK_MINUTES:-35}"
COREMARK_ITERS="${COREMARK_ITERS:-3000}"
DIAG_PROBE="${DIAG_PROBE:-0}"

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
                    echo "[S35-M5 SPOT MONITOR] 2-minute Spot interruption notice received!"
                    cat /tmp/spot_action.json || true
                    sync_artifacts "spot-interrupt"
                    break
                fi
            fi
            sleep 5
        done
    ) &
    SPOT_MON_PID=$!
    echo "[S35-M5 USERDATA] Spot interruption monitor started (PID=${SPOT_MON_PID})"
}

mkdir -p "${WORK_ROOT}" "${FURSOY_DIR}" "${BUNDLE_DIR}" "${OUT_DIR}"
start_spot_monitor

# 3. Provision host forensics tools (e2fsprogs, gcc/make) & AWS F2 FPGA management tools non-interactively
if ! command -v e2fsck >/dev/null 2>&1 || ! command -v debugfs >/dev/null 2>&1 || ! command -v gcc >/dev/null 2>&1 || ! command -v make >/dev/null 2>&1; then
    echo "[S35-M5] Installing missing host packages (e2fsprogs / build-essential) non-interactively..."
    if command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq e2fsprogs build-essential git
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q e2fsprogs gcc make git
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q e2fsprogs gcc make git
    fi
fi

if ! command -v fpga-load-local-image >/dev/null 2>&1 || ! command -v fpga-describe-local-image >/dev/null 2>&1 || ! command -v fpga-clear-local-image >/dev/null 2>&1; then
    echo "[S35-M5] Building & installing AWS F2 fpga-mgmt-tools non-interactively @ ${AWS_FPGA_COMMIT}..."
    if [[ ! -d "${AWS_FPGA_DIR}/.git" ]]; then
        git clone --branch f2 https://github.com/aws/aws-fpga.git "${AWS_FPGA_DIR}"
    fi
    git -C "${AWS_FPGA_DIR}" checkout --detach "${AWS_FPGA_COMMIT}"
    export AWS_FPGA_REPO_DIR="${AWS_FPGA_DIR}"
    export SDK_DIR="${AWS_FPGA_DIR}/sdk"
    (
        cd "${SDK_DIR}/userspace"
        SDK_BUILD_JOBS=4 bash ./mkall_fpga_mgmt_tools.sh
    )
    bash "${SDK_DIR}/userspace/install_fpga_mgmt_tools.sh"
fi

for tool in fpga-clear-local-image fpga-load-local-image fpga-describe-local-image gcc make e2fsck debugfs python3; do
    if ! command -v "${tool}" >/dev/null 2>&1; then
        echo "[S35-M5 ERROR] Required host tool still missing after provisioning: ${tool}" >&2
        exit 1
    fi
done

# 4. Fetch Fursoy repo tarball & S35-M5 software bundle from S3
echo "[S35-M5] Downloading repo tarball from ${FURSOY_REPO_URL}..."
aws s3 cp "${FURSOY_REPO_URL}" "${WORK_ROOT}/fursoy-src.tar.gz" --no-progress
tar -xzf "${WORK_ROOT}/fursoy-src.tar.gz" -C "${FURSOY_DIR}"

echo "[S35-M5] Downloading software bundle from ${S3_BUNDLE_PREFIX}..."
aws s3 cp "${S3_BUNDLE_PREFIX%/}/fw_jump_n1_fpga.bin" "${BUNDLE_DIR}/fw_jump_n1_fpga.bin" --no-progress
aws s3 cp "${S3_BUNDLE_PREFIX%/}/Image" "${BUNDLE_DIR}/Image" --no-progress
if [[ "${DIAG_PROBE}" != "1" ]]; then
    aws s3 cp "${S3_BUNDLE_PREFIX%/}/alpine_riscv64_1gib_m5.ext4.gz" "${BUNDLE_DIR}/alpine_riscv64_1gib_m5.ext4.gz" --no-progress
    gunzip -f "${BUNDLE_DIR}/alpine_riscv64_1gib_m5.ext4.gz"
fi

# 5. Compile hardened host runtime `fursoy_f2_ctl`
make -C "${FURSOY_DIR}/software/fpga/host" clean all

# 6. Execute either bounded hardware diagnostic probe or full S35-M5 bring-up & soak
if [[ "${DIAG_PROBE}" == "1" ]]; then
    python3 -u "${FURSOY_DIR}/tools/s35_aws/run_s35_m5_fpga.py" \
        --ctl-bin "${FURSOY_DIR}/software/fpga/host/fursoy_f2_ctl" \
        --agfi "${AGFI_ID}" \
        --afi "${AFI_ID}" \
        --slot 0 \
        --fw-bin "${BUNDLE_DIR}/fw_jump_n1_fpga.bin" \
        --linux-image "${BUNDLE_DIR}/Image" \
        --out-dir "${OUT_DIR}" \
        --cpu-hz 25000000 \
        --diag-probe
    echo "[S35-M5 USERDATA] Bounded hardware diagnostic probe finished cleanly."
else
    python3 -u "${FURSOY_DIR}/tools/s35_aws/run_s35_m5_fpga.py" \
        --ctl-bin "${FURSOY_DIR}/software/fpga/host/fursoy_f2_ctl" \
        --agfi "${AGFI_ID}" \
        --afi "${AFI_ID}" \
        --slot 0 \
        --fw-bin "${BUNDLE_DIR}/fw_jump_n1_fpga.bin" \
        --linux-image "${BUNDLE_DIR}/Image" \
        --disk-image "${BUNDLE_DIR}/alpine_riscv64_1gib_m5.ext4" \
        --out-dir "${OUT_DIR}" \
        --cpu-hz 25000000 \
        --soak-minutes "${SOAK_MINUTES}" \
        --heartbeat-minutes 5 \
        --coremark-iters "${COREMARK_ITERS}"
    echo "[S35-M5 USERDATA] Real-FPGA bring-up, native gcc CoreMark, persistence & soak PASSED cleanly."
fi
