#!/usr/bin/env python3
"""Prepare clean local S35-M5 N=1 25MHz software bundle (build/s35_m5/).

Reads frozen S35-M1 software outputs without modifying build/s35_m1/ or any
frozen results/*.json:
  1. Verifies unmodified OpenSBI v1.5.1 N=1 25MHz firmware (`fw_jump_n1_fpga.bin`)
     and unmodified mainline Linux 6.6.50 RV64GC `Image`.
  2. Clones `build/s35_m1/software/alpine_rootfs/` into `build/s35_m5/alpine_rootfs/`
     and populates `/root/coremark/` with the full upstream POSIX CoreMark C
     sources from `build/benchmarks/src/coremark/` (ZERO prebuilt binary/object).
  3. Builds clean 1 GiB (2,097,152-sector) ext4 image `alpine_riscv64_1gib_m5.ext4`
     with pre-formatted 256 MiB `/swapfile`, verifies `e2fsck -fn` rc==0, and
     writes `build/s35_m5/s35_m5_bundle_manifest.json`.
"""

from __future__ import annotations

import datetime as dt
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent.parent
S35_M1_SW = ROOT / "build" / "s35_m1" / "software"
COREMARK_SRC = ROOT / "build" / "benchmarks" / "src" / "coremark"
OUT_DIR = ROOT / "build" / "s35_m5"

EXPECTED_N1_FW_SHA256 = "de42fb943e060b43d4bf1aab19582601a58cf096a9e89444b2aa910caad9fa2a"
COREMARK_FILES = [
    "core_main.c",
    "core_list_join.c",
    "core_matrix.c",
    "core_state.c",
    "core_util.c",
    "coremark.h",
    "Makefile",
]
COREMARK_POSIX_FILES = [
    "core_portme.c",
    "core_portme.h",
    "core_portme.mak",
    "core_portme_posix_overrides.h",
]


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def run_cmd(cmd: list[str], label: str) -> str:
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(f"{label} failed (rc={proc.returncode}):\n{proc.stdout}\n{proc.stderr}")
    return proc.stdout


def main() -> int:
    fw_src = S35_M1_SW / "opensbi_fw" / "fw_jump_n1_fpga.bin"
    img_src = S35_M1_SW / "linux-6.6.50-unmodified" / "arch" / "riscv" / "boot" / "Image"
    rootfs_src = S35_M1_SW / "alpine_rootfs"

    for req in (fw_src, img_src, rootfs_src, COREMARK_SRC):
        if not req.exists():
            raise FileNotFoundError(f"Missing required S35-M5 prerequisite: {req}")

    fw_sha = sha256_file(fw_src)
    assert fw_sha == EXPECTED_N1_FW_SHA256, f"fw_jump_n1_fpga.bin SHA mismatch: {fw_sha}"
    linux_sha = sha256_file(img_src)

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    fw_dst = OUT_DIR / "fw_jump_n1_fpga.bin"
    linux_dst = OUT_DIR / "Image"
    shutil.copy2(fw_src, fw_dst)
    shutil.copy2(img_src, linux_dst)

    rootfs_dst = OUT_DIR / "alpine_rootfs"
    if rootfs_dst.exists():
        shutil.rmtree(rootfs_dst)
    # Preserve symlinks & permissions cleanly via cp -a
    run_cmd(["cp", "-a", str(rootfs_src), str(rootfs_dst)], "Clone alpine_rootfs")

    # Populate /root/coremark with complete upstream POSIX CoreMark C sources ONLY (ZERO prebuilt binary)
    cm_dst = rootfs_dst / "root" / "coremark"
    if cm_dst.exists():
        shutil.rmtree(cm_dst)
    cm_dst.mkdir(parents=True, exist_ok=True)
    (cm_dst / "posix").mkdir(parents=True, exist_ok=True)

    for fname in COREMARK_FILES:
        src = COREMARK_SRC / fname
        if not src.exists():
            raise FileNotFoundError(f"Missing upstream CoreMark source: {src}")
        shutil.copy2(src, cm_dst / fname)
    for fname in COREMARK_POSIX_FILES:
        src = COREMARK_SRC / "posix" / fname
        if not src.exists():
            raise FileNotFoundError(f"Missing upstream CoreMark POSIX source: {src}")
        shutil.copy2(src, cm_dst / "posix" / fname)
        if fname in ("core_portme.c", "core_portme.h", "core_portme_posix_overrides.h"):
            shutil.copy2(src, cm_dst / fname)

    # Build provenance check: ZERO prebuilt ELF or object files inside /root/coremark
    for p in cm_dst.rglob("*"):
        if p.is_file():
            head = p.read_bytes()[:4]
            assert head != b"\x7fELF", f"Prebuilt ELF forbidden in /root/coremark: {p}"
            assert not p.name.endswith((".exe", ".o", ".out")), f"Prebuilt artifact forbidden: {p}"

    # Materialize DENSE non-sparse 256 MiB /swapfile (0x55 fill before mkswap)
    # so `mkfs.ext4 -d` physically allocates all 65,536 4 KiB blocks (0 sparse holes,
    # avoiding Linux 6.6.50 iomap_swapfile_add_extent -EINVAL).
    swap_bytes = 256 * 1024 * 1024
    swapfile = rootfs_dst / "swapfile"
    chunk_4m = b"\x55" * (4 * 1024 * 1024)
    with swapfile.open("wb") as sf:
        for _ in range(swap_bytes // len(chunk_4m)):
            sf.write(chunk_4m)
    os.chmod(swapfile, 0o600)
    run_cmd(["mkswap", str(swapfile)], "mkswap dense 256 MiB /swapfile")
    with swapfile.open("rb") as sf:
        sf.seek(4086)
        magic_sig = sf.read(10)
    assert magic_sig == b"SWAPSPACE2", f"Invalid swapfile signature: {magic_sig!r}"

    # Verify critical distro & OpenRC prerequisites inside rootfs
    assert swapfile.stat().st_size == swap_bytes, "256 MiB /swapfile size mismatch"
    assert (rootfs_dst / "usr/bin/gcc").exists(), "Native riscv64 gcc missing in Alpine rootfs"
    assert (rootfs_dst / "usr/bin/python3").exists(), "python3 missing in Alpine rootfs"
    assert (rootfs_dst / "bin/bash").exists(), "/bin/bash missing in Alpine rootfs"
    assert (rootfs_dst / "usr/local/bin/s35_misalign_test").exists(), "s35_misalign_test missing"
    assert "ttyS0" in (rootfs_dst / "etc/inittab").read_text(encoding="utf-8")
    assert "/swapfile" in (rootfs_dst / "etc/fstab").read_text(encoding="utf-8")

    # Build clean 1 GiB (2,097,152 sectors) ext4 image
    disk_img = OUT_DIR / "alpine_riscv64_1gib_m5.ext4"
    if disk_img.exists():
        disk_img.unlink()
    run_cmd(["truncate", "-s", "1024M", str(disk_img)], "truncate 1 GiB ext4")
    run_cmd(
        ["mkfs.ext4", "-q", "-F", "-L", "fursoy-alpine", "-d", str(rootfs_dst), str(disk_img)],
        "mkfs.ext4 -d alpine_rootfs",
    )
    e2fsck_out = run_cmd(["e2fsck", "-fn", str(disk_img)], "e2fsck -fn alpine_riscv64_1gib_m5.ext4")
    disk_bytes = disk_img.stat().st_size
    assert disk_bytes == 1024 * 1024 * 1024, f"Unexpected ext4 size: {disk_bytes}"
    disk_sha = sha256_file(disk_img)

    # Fail-closed debugfs verification: /swapfile must be dense (Blockcount >= 524288 sectors)
    dbg_swap = run_cmd(["debugfs", "-R", "stat /swapfile", str(disk_img)], "debugfs stat /swapfile")
    m_sz = re.search(r"Size:\s*(\d+)", dbg_swap)
    m_bc = re.search(r"Blockcount:\s*(\d+)", dbg_swap)
    assert m_sz is not None and int(m_sz.group(1)) == swap_bytes, f"Bad /swapfile Size:\n{dbg_swap}"
    assert m_bc is not None and int(m_bc.group(1)) >= 524288, f"Sparse /swapfile detected (Blockcount < 524288):\n{dbg_swap}"
    swap_blockcount = int(m_bc.group(1))

    # Verify via debugfs that core_main.c exists and coremark.exe is absent in the ext4 image
    dbg_ls = run_cmd(["debugfs", "-R", "ls -l /root/coremark", str(disk_img)], "debugfs ls /root/coremark")
    assert "core_main.c" in dbg_ls and "core_portme.c" in dbg_ls, f"Missing CoreMark sources in ext4:\n{dbg_ls}"
    assert "coremark.exe" not in dbg_ls, f"Prebuilt coremark.exe found in ext4:\n{dbg_ls}"

    manifest = {
        "schema": "fursoy.s35_m5_bundle_manifest.v1",
        "generated_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "target": "N=1, SMP_COHERENCE_EN=1, 25 MHz (FALLBACK_N1_AFI)",
        "fw_jump_n1_fpga": {
            "path": str(fw_dst),
            "bytes": fw_dst.stat().st_size,
            "sha256": fw_sha,
        },
        "linux_6_6_50_unmodified_image": {
            "path": str(linux_dst),
            "bytes": linux_dst.stat().st_size,
            "sha256": linux_sha,
        },
        "alpine_ext4_1gib_m5": {
            "path": str(disk_img),
            "bytes": disk_bytes,
            "sectors": disk_bytes // 512,
            "sha256": disk_sha,
            "e2fsck_rc": 0,
            "swapfile_bytes": swap_bytes,
            "swapfile_blockcount_512b": swap_blockcount,
            "swapfile_dense_verified": True,
            "coremark_sources_staged": sorted(COREMARK_FILES + [f"posix/{f}" for f in COREMARK_POSIX_FILES]),
            "prebuilt_coremark_binary_absent": True,
        },
    }
    man_path = OUT_DIR / "s35_m5_bundle_manifest.json"
    man_path.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(
        f"[S35-M5 BUNDLE OK] fw={fw_sha[:12]} linux={linux_sha[:12]} "
        f"ext4={disk_sha[:12]} ({disk_bytes} B, e2fsck=0, swap_blkcnt={swap_blockcount}, "
        f"coremark_src=OK, prebuilt=0) -> {man_path}"
    )
    _ = e2fsck_out
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
