#!/usr/bin/env bash
# =============================================================================
# Fursoy Slice-3.5 S35-M3/M4 Full AWS F2 HDK P&R + AFI Build Driver (N=1, 25 MHz)
# =============================================================================
# Executes the complete staged AWS F2 `small_shell` build flow per frozen
# `docs/architecture/slice35-v1.md` (v1.1-FROZEN) & `S35-M2` decision (`FALLBACK_N1_AFI`):
#   1. Stages `${WORK_ROOT}/cl_fursoy` so `realpath($CL_DIR)` basename is `cl_fursoy`
#      (strictly required by upstream `aws_build_dcp_from_cl.py:324-327`).
#   2. Copies upstream `aws_build_dcp_from_cl.py`, `build_all.tcl`, and
#      `build_level_1_cl.tcl` from `${HDK_SHELL_DIR}/build/scripts/`.
#   3. Stage 1 (`SynthCL`, S3-resumable): synthesizes `cl_fursoy` (N=1, 25 MHz,
#      zero-`rtl/**` edits), enforces post-synth BRAM (68/68) + Fursoy CDC (0
#      Critical/Unsafe/Unknown) gates, and syncs `post_synth.dcp` to S3.
#   4. Stage 2 (`ImplCL`): runs AWS F2 `small_shell` link/opt/place/phys_opt/route
#      while syncing intermediate `.dcp` checkpoints to S3 as they complete.
#   5. Stage 3 (Post-Route Hard Gates): ABORTS loudly if `*.post_route.VIOLATED.dcp`
#      exists; runs `post_route_audit.tcl` (WNS>=0, WHS>=0, 0 unrouted/DRC errors,
#      68/68 SRAMs in BRAM) + fail-closed post-route Fursoy CDC gate.
#   6. Stage 4 (Package + S3 Upload + Optional AFI): runs `aws_build_dcp_from_cl.py
#      --flow BuildAll --package-only` with explicit clock recipes (A1/B2/C0/H2),
#      uploads `${BUILD_TAG}.Developer_CL.tar` to S3, and optionally invokes
#      `tools/s35_aws/create_and_poll_afi.py` when `CREATE_AFI=1` (default `0` on
#      EC2 so the build instance shuts down immediately instead of billing during
#      45-90 min AWS AFI ingestion!).
# =============================================================================
set -euo pipefail
export HOME="${HOME:-/root}"

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
FURSOY_REPO_DIR="${FURSOY_REPO_DIR:-$(cd "${SCRIPT_DIR}/../../../.." && pwd)}"
WORK_ROOT="${WORK_ROOT:-/opt/fursoy_s35}"
CL_NAME="cl_fursoy"
CL_DIR="${WORK_ROOT}/${CL_NAME}"

FURSOY_NUM_HARTS="${FURSOY_NUM_HARTS:-1}"
FURSOY_CPU_CLK_DIV="${FURSOY_CPU_CLK_DIV:-40.0}"   # 100 MHz * 10 / 40.0 = 25.0 MHz (50.0=20MHz, 60.0=16.67MHz)
FURSOY_EN_DDR="${FURSOY_EN_DDR:-1}"
BUILD_TAG="${BUILD_TAG:-$(date -u +%Y_%m_%d-%H%M%S)}"
PLACE_DIRECTIVE="${PLACE_DIRECTIVE:-SSI_SpreadLogic_high}"
PHY_OPT_DIRECTIVE="${PHY_OPT_DIRECTIVE:-AggressiveExplore}"
ROUTE_DIRECTIVE="${ROUTE_DIRECTIVE:-AggressiveExplore}"
S3_BUCKET_URI="${S3_BUCKET_URI:-}"
S3_PREFIX="${S3_PREFIX:-s35-m3}"
RESUME_FROM_S3="${RESUME_FROM_S3:-1}"
CREATE_AFI="${CREATE_AFI:-0}"
AWS_REGION="${AWS_REGION:-us-east-1}"

if [[ -z "${HDK_SHELL_DIR:-}" || -z "${HDK_SHELL_DESIGN_DIR:-}" || -z "${HDK_IP_SRC_DIR:-}" ]]; then
    echo "ERROR: HDK_SHELL_DIR / HDK_SHELL_DESIGN_DIR / HDK_IP_SRC_DIR not set." >&2
    echo "Source aws-fpga/hdk_setup.sh before running run_s35_m3_build_afi.sh." >&2
    exit 1
fi
if ! command -v vivado >/dev/null 2>&1; then
    echo "ERROR: vivado not found in PATH. Source Vivado settings64.sh first." >&2
    exit 1
fi

S3_BASE=""
if [[ -n "${S3_BUCKET_URI}" ]]; then
    S3_BASE="${S3_BUCKET_URI%/}/${S3_PREFIX}"
fi

sync_to_s3() {
    local local_path="$1"
    local remote_rel="$2"
    if [[ -z "${S3_BASE}" ]]; then
        return 0
    fi
    if [[ -d "${local_path}" ]]; then
        aws s3 sync "${local_path}" "${S3_BASE}/${remote_rel}" --no-progress || true
    elif [[ -f "${local_path}" ]]; then
        aws s3 cp "${local_path}" "${S3_BASE}/${remote_rel}" --no-progress || true
    fi
}

echo "=== Fursoy Slice-3.5 S35-M3/M4 Full AWS F2 Small-Shell AFI Build ==="
echo "  FURSOY_REPO_DIR    = ${FURSOY_REPO_DIR}"
echo "  CL_DIR (staged)    = ${CL_DIR}"
echo "  BUILD_TAG          = ${BUILD_TAG}"
echo "  FURSOY_NUM_HARTS   = ${FURSOY_NUM_HARTS}"
echo "  FURSOY_CPU_CLK_DIV = ${FURSOY_CPU_CLK_DIV} (25 MHz @ 40.0; 20 MHz @ 50.0; 16.67 MHz @ 60.0)"
echo "  FURSOY_EN_DDR      = ${FURSOY_EN_DDR}"
echo "  DIRECTIVES         = place=${PLACE_DIRECTIVE}, phys_opt=${PHY_OPT_DIRECTIVE}, route=${ROUTE_DIRECTIVE}"
echo "  S3_BASE            = ${S3_BASE:-<disabled>}"
echo "  CREATE_AFI         = ${CREATE_AFI}"

# -----------------------------------------------------------------------------
# 1. Stage `${WORK_ROOT}/cl_fursoy` Matching Upstream AWS F2 HDK Layout
# -----------------------------------------------------------------------------
mkdir -p "${CL_DIR}"
cp -a "${FURSOY_REPO_DIR}/fpga/aws_f2/." "${CL_DIR}/"
mkdir -p "${CL_DIR}/build/checkpoints" \
         "${CL_DIR}/build/reports" \
         "${CL_DIR}/build/src_post_encryption"

for hdk_script in aws_build_dcp_from_cl.py build_all.tcl build_level_1_cl.tcl; do
    src_script="${HDK_SHELL_DIR}/build/scripts/${hdk_script}"
    if [[ ! -f "${src_script}" ]]; then
        echo "ERROR: Missing upstream AWS F2 HDK script: ${src_script}" >&2
        exit 1
    fi
    cp -f "${src_script}" "${CL_DIR}/build/scripts/${hdk_script}"
done

export CL_DIR
export FURSOY_REPO_DIR
export FURSOY_NUM_HARTS
export FURSOY_CPU_CLK_DIV
export FURSOY_EN_DDR
export FURSOY_QUICK_SYNTH_ONLY=0

POST_SYNTH_DCP="${CL_DIR}/build/checkpoints/${CL_NAME}.${BUILD_TAG}.post_synth.dcp"
POST_ROUTE_DCP="${CL_DIR}/build/checkpoints/${CL_NAME}.${BUILD_TAG}.post_route.dcp"
POST_ROUTE_VIOLATED_DCP="${CL_DIR}/build/checkpoints/${CL_NAME}.${BUILD_TAG}.post_route.VIOLATED.dcp"
TAR_PATH="${CL_DIR}/build/checkpoints/${BUILD_TAG}.Developer_CL.tar"

# -----------------------------------------------------------------------------
# 2. Stage 1 — SynthCL (S3-Resumable) + Post-Synth BRAM & Fursoy CDC Gate
# -----------------------------------------------------------------------------
SKIP_SYNTH=0
if [[ "${RESUME_FROM_S3}" == "1" && -n "${S3_BASE}" ]]; then
    if aws s3 ls "${S3_BASE}/checkpoints/${CL_NAME}.${BUILD_TAG}.post_synth.dcp" >/dev/null 2>&1; then
        echo "[S35-M3 STAGE 1] Found cached post_synth.dcp on S3 for tag ${BUILD_TAG}; resuming directly at ImplCL..."
        aws s3 cp "${S3_BASE}/checkpoints/${CL_NAME}.${BUILD_TAG}.post_synth.dcp" "${POST_SYNTH_DCP}" --no-progress
        SKIP_SYNTH=1
    fi
fi

if [[ "${SKIP_SYNTH}" == "0" ]]; then
    echo "[S35-M3 STAGE 1] Running AWS F2 SynthCL (N=${FURSOY_NUM_HARTS}, div=${FURSOY_CPU_CLK_DIV})..."
    (
        cd "${CL_DIR}/build/scripts"
        python3 aws_build_dcp_from_cl.py \
            --cl "${CL_NAME}" \
            --mode small_shell \
            --flow SynthCL \
            --no-encrypt \
            -t "${BUILD_TAG}"
    )

    if [[ ! -f "${POST_SYNTH_DCP}" ]]; then
        echo "ERROR: Expected post-synth checkpoint not found: ${POST_SYNTH_DCP}" >&2
        exit 1
    fi

    echo "[S35-M3 STAGE 1] Running fail-closed post-synth BRAM & Fursoy CDC gate..."
    python3 "${FURSOY_REPO_DIR}/fpga/aws_f2/build/scripts/analyze_s35_m2_fit.py" \
        --synth-dir "${CL_DIR}/build/reports" \
        --out-json "${CL_DIR}/build/reports/s35_m3_post_synth_gate.json"

    python3 - "${CL_DIR}/build/reports/s35_m3_post_synth_gate.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
g = data["gates"]
print(f"  [POST-SYNTH GATES] util={g['utilization_parsed']} bram={g['zero_bram_to_ff_fallback']} cdc={g['zero_critical_unsafe_unknown_cdc']}")
if not (g["utilization_parsed"] and g["zero_bram_to_ff_fallback"] and g["zero_critical_unsafe_unknown_cdc"]):
    raise SystemExit("ERROR: Post-synth BRAM or Fursoy CDC gate FAILED! Aborting before ImplCL.")
PY

    echo "[S35-M3 STAGE 1] Syncing post_synth.dcp & reports to S3..."
    sync_to_s3 "${POST_SYNTH_DCP}" "checkpoints/${CL_NAME}.${BUILD_TAG}.post_synth.dcp"
    sync_to_s3 "${CL_DIR}/build/reports" "reports/post_synth/"
    sync_to_s3 "${CL_DIR}/build/scripts/${BUILD_TAG}.vivado.log" "logs/${BUILD_TAG}.synth.vivado.log"
fi

# -----------------------------------------------------------------------------
# 3. Stage 2 — ImplCL (Link / Opt / Place / PhysOpt / Route) + Live S3 .dcp Sync
# -----------------------------------------------------------------------------
DCP_SYNC_PID=""
start_dcp_watcher() {
    if [[ -z "${S3_BASE}" ]]; then
        return 0
    fi
    (
        declare -A synced=()
        while true; do
            for stage in post_link post_opt post_place post_phys_opt post_route post_route.VIOLATED; do
                f="${CL_DIR}/build/checkpoints/${CL_NAME}.${BUILD_TAG}.${stage}.dcp"
                if [[ -f "${f}" && -z "${synced[${stage}]:-}" ]]; then
                    sz1="$(stat -c %s "${f}" 2>/dev/null || echo 0)"
                    sleep 10
                    sz2="$(stat -c %s "${f}" 2>/dev/null || echo 0)"
                    if [[ "${sz1}" -gt 0 && "${sz1}" == "${sz2}" ]]; then
                        echo "[S35-M3 DCP SYNC] Uploading stable ${stage}.dcp (${sz2} bytes) to S3..."
                        aws s3 cp "${f}" "${S3_BASE}/checkpoints/${CL_NAME}.${BUILD_TAG}.${stage}.dcp" --no-progress || true
                        aws s3 sync "${CL_DIR}/build/reports" "${S3_BASE}/reports/impl_live/" --no-progress || true
                        synced["${stage}"]=1
                    fi
                fi
            done
            sleep 30
        done
    ) &
    DCP_SYNC_PID=$!
    echo "[S35-M3 STAGE 2] Background .dcp S3 checkpoint syncer started (PID=${DCP_SYNC_PID})"
}

stop_dcp_watcher() {
    if [[ -n "${DCP_SYNC_PID}" ]]; then
        kill "${DCP_SYNC_PID}" 2>/dev/null || true
        wait "${DCP_SYNC_PID}" 2>/dev/null || true
        DCP_SYNC_PID=""
    fi
}
trap stop_dcp_watcher EXIT

start_dcp_watcher
echo "[S35-M3 STAGE 2] Running AWS F2 ImplCL (small_shell, tag=${BUILD_TAG})..."
(
    cd "${CL_DIR}/build/scripts"
    python3 aws_build_dcp_from_cl.py \
        --cl "${CL_NAME}" \
        --mode small_shell \
        --flow ImplCL \
        --no-encrypt \
        -p "${PLACE_DIRECTIVE}" \
        -o "${PHY_OPT_DIRECTIVE}" \
        -r "${ROUTE_DIRECTIVE}" \
        -t "${BUILD_TAG}"
)
stop_dcp_watcher

sync_to_s3 "${CL_DIR}/build/reports" "reports/post_impl/"
sync_to_s3 "${CL_DIR}/build/scripts/${BUILD_TAG}.vivado.log" "logs/${BUILD_TAG}.impl.vivado.log"

# -----------------------------------------------------------------------------
# 4. Stage 3 — Hard Post-Route Gate (Reject .VIOLATED.dcp, Audit Timing/Route/DRC/CDC/BRAM)
# -----------------------------------------------------------------------------
if [[ -f "${POST_ROUTE_VIOLATED_DCP}" ]]; then
    echo "ERROR: Timing-violated checkpoint detected: ${POST_ROUTE_VIOLATED_DCP}" >&2
    echo "Refusing to package violated DCP. Inspect post_route_timing.rpt on S3 (consider 20 MHz / 16.67 MHz fallback floor)." >&2
    sync_to_s3 "${POST_ROUTE_VIOLATED_DCP}" "checkpoints/${CL_NAME}.${BUILD_TAG}.post_route.VIOLATED.dcp"
    exit 1
fi
if [[ ! -f "${POST_ROUTE_DCP}" ]]; then
    echo "ERROR: Clean post-route checkpoint missing: ${POST_ROUTE_DCP}" >&2
    exit 1
fi

AUDIT_DIR="${CL_DIR}/build/reports/post_route_audit"
mkdir -p "${AUDIT_DIR}"
echo "[S35-M3 STAGE 3] Running post_route_audit.tcl hard gates on ${POST_ROUTE_DCP}..."
vivado -mode batch \
    -source "${CL_DIR}/build/scripts/post_route_audit.tcl" \
    -log "${AUDIT_DIR}/post_route_audit.log" \
    -journal "${AUDIT_DIR}/post_route_audit.jou" \
    -tclargs "${POST_ROUTE_DCP}" "${AUDIT_DIR}" "${FURSOY_NUM_HARTS}"

echo "[S35-M3 STAGE 3] Running fail-closed post-route Fursoy CDC & BRAM parser..."
python3 "${FURSOY_REPO_DIR}/fpga/aws_f2/build/scripts/analyze_s35_m2_fit.py" \
    --synth-dir "${AUDIT_DIR}" \
    --out-json "${AUDIT_DIR}/s35_m3_post_route_gate.json"

python3 - "${AUDIT_DIR}/s35_m3_post_route_gate.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1], encoding="utf-8"))
g = data["gates"]
print(f"  [POST-ROUTE GATES] bram={g['zero_bram_to_ff_fallback']} cdc={g['zero_critical_unsafe_unknown_cdc']}")
if not (g["zero_bram_to_ff_fallback"] and g["zero_critical_unsafe_unknown_cdc"]):
    raise SystemExit("ERROR: Post-route BRAM or Fursoy CDC gate FAILED! Refusing to package AFI.")
PY

sync_to_s3 "${POST_ROUTE_DCP}" "checkpoints/${CL_NAME}.${BUILD_TAG}.post_route.dcp"
sync_to_s3 "${AUDIT_DIR}" "reports/post_route_audit/"

# -----------------------------------------------------------------------------
# 5. Stage 4 — Package `${BUILD_TAG}.Developer_CL.tar` + S3 Upload + Optional AFI
# -----------------------------------------------------------------------------
echo "[S35-M3 STAGE 4] Packaging Developer_CL.tar via aws_build_dcp_from_cl.py --package-only..."
(
    cd "${CL_DIR}/build/scripts"
    python3 aws_build_dcp_from_cl.py \
        --cl "${CL_NAME}" \
        --mode small_shell \
        --flow BuildAll \
        --package-only \
        --clock_recipe_a A1 \
        --clock_recipe_b B2 \
        --clock_recipe_c C0 \
        --clock_recipe_hbm H2 \
        -t "${BUILD_TAG}"
)

if [[ ! -f "${TAR_PATH}" ]]; then
    echo "ERROR: Expected Developer_CL.tar missing after --package-only: ${TAR_PATH}" >&2
    exit 1
fi

TAR_SHA256="$(sha256sum "${TAR_PATH}" | awk '{print $1}')"
echo "  [PACKAGE OK] ${TAR_PATH} (sha256=${TAR_SHA256})"
printf "BUILD_TAG=%s\nTAR_NAME=%s.Developer_CL.tar\nTAR_SHA256=%s\nNUM_HARTS=%s\nCPU_CLK_DIV=%s\n" \
    "${BUILD_TAG}" "${BUILD_TAG}" "${TAR_SHA256}" "${FURSOY_NUM_HARTS}" "${FURSOY_CPU_CLK_DIV}" \
    > "${AUDIT_DIR}/developer_cl_tar_manifest.txt"

sync_to_s3 "${TAR_PATH}" "afi-dcp/${BUILD_TAG}.Developer_CL.tar"
sync_to_s3 "${AUDIT_DIR}/developer_cl_tar_manifest.txt" "afi-dcp/${BUILD_TAG}.manifest_sha256.txt"

if [[ "${CREATE_AFI}" == "1" ]]; then
    if [[ -z "${S3_BUCKET_URI}" ]]; then
        echo "ERROR: CREATE_AFI=1 requires S3_BUCKET_URI to be set." >&2
        exit 1
    fi
    S3_BUCKET_NAME="${S3_BUCKET_URI#s3://}"
    S3_BUCKET_NAME="${S3_BUCKET_NAME%%/*}"
    S3_SUBPREFIX="${S3_BUCKET_URI#s3://${S3_BUCKET_NAME}}"
    S3_SUBPREFIX="${S3_SUBPREFIX#/}"
    S3_SUBPREFIX="${S3_SUBPREFIX%/}"
    if [[ -n "${S3_SUBPREFIX}" ]]; then
        DCP_KEY="${S3_SUBPREFIX}/${S3_PREFIX}/afi-dcp/${BUILD_TAG}.Developer_CL.tar"
        LOGS_KEY="${S3_SUBPREFIX}/${S3_PREFIX}/afi-logs/"
    else
        DCP_KEY="${S3_PREFIX}/afi-dcp/${BUILD_TAG}.Developer_CL.tar"
        LOGS_KEY="${S3_PREFIX}/afi-logs/"
    fi
    echo "[S35-M3 STAGE 4] Submitting & polling AWS AFI creation via create_and_poll_afi.py..."
    python3 "${FURSOY_REPO_DIR}/tools/s35_aws/create_and_poll_afi.py" \
        --s3-bucket "${S3_BUCKET_NAME}" \
        --dcp-key "${DCP_KEY}" \
        --logs-key "${LOGS_KEY}" \
        --region "${AWS_REGION}" \
        --name "fursoy-s35-n${FURSOY_NUM_HARTS}-${BUILD_TAG}" \
        --description "Fursoy Slice-3.5 N=${FURSOY_NUM_HARTS} div=${FURSOY_CPU_CLK_DIV} small_shell" \
        --out-json "${AUDIT_DIR}/s35_m3_afi_manifest.json" \
        --s3-manifest-uri "${S3_BASE}/afi-dcp/s35_m3_afi_manifest.json"
fi

echo "=== Fursoy S35-M3/M4 Full-HDK P&R & Package Complete (tag=${BUILD_TAG}) ==="
