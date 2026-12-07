#!/usr/bin/env python3
"""Fursoy Slice-3B Milestone S3B-M3b: Unmodified Upstream OpenSBI v1.5.1 (fw_jump)
+ Mainline Linux 6.6.50 RV64GC SMP (N=2, 4) + VirtIO-blk ext4 + Interactive UART RX Runner.

Builds & verifies:
  - DTB (rv64imafdc_zba_zbb_zicsr_zifencei_zicboz_sstc, CLINT, PLIC, UART IRQ 1, VirtIO-blk IRQ 2)
  - Unmodified upstream OpenSBI v1.5.1 (43cace6) fw_jump.bin with embedded FDT
  - Static RV64GC (-march=rv64gc -mabi=lp64d) s3b_verify + initramfs_s3b.cpio
  - Mainline Linux 6.6.50 RV64GC SMP Image (verifying EF_RISCV_RVC IS SET in vmlinux & s3b_verify)
  - 8 MiB ext4 seed image (mkfs.ext4 -d) + post-boot host e2fsck -fn & debugfs persistence check
  - Verilator Vfursoy_s2_soc (N=2 T=4, N=4 T=2) smoke or full boot with interactive UART RX FIFO
"""

from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import resource
import shutil
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parents[1]
if str(ROOT / "tools") not in sys.path:
    sys.path.insert(0, str(ROOT / "tools"))

from build_initramfs import encode_newc_cpio, parse_newc_cpio  # noqa: E402
from gen_s3b_dts import DEFAULT_BOOTARGS, EXPECTED_ISA, compile_dtb, render_dts  # noqa: E402
from s2_verilator_lib import (  # noqa: E402
    compute_rtl_sha256,
    ensure_soc_lib,
    get_build_jobs,
    link_verilator_tb,
    run_cmd,
)

BUILD_DIR = ROOT / "build/s3b_m3b"
OPENSBI_SRC = ROOT / "build/opensbi-v1.5.1"
OPENSBI_EXPECTED_COMMIT = "43cace6c3671e5172d0df0a8963e552bb04b7b20"

LINUX_VER = "6.6.50"
LINUX_TARBALL = ROOT / f"build/linux-{LINUX_VER}.tar.xz"
LINUX_S3B_DIR = ROOT / f"build/linux-{LINUX_VER}-s3b"
LINUX_S3B_IMAGE = LINUX_S3B_DIR / "arch/riscv/boot/Image"
LINUX_S3B_VMLINUX = LINUX_S3B_DIR / "vmlinux"
DEFCONFIG_SRC = ROOT / "software/linux/fursoy_s3b_defconfig"
PATCH_MISALIGNED = ROOT / "software/linux/patches/0001-riscv-cpufeature-misaligned-unsupported.patch"

S2_INITRAMFS = ROOT / "build/initramfs_s2.cpio"
S3B_INITRAMFS = BUILD_DIR / "initramfs_s3b.cpio"
S3B_INIT_SH = ROOT / "software/initramfs/init_s3b.sh"
S3B_VERIFY_SRC = ROOT / "software/initramfs/s3b_verify.c"
S3B_VERIFY_BIN = BUILD_DIR / "s3b_verify"
EXT4_SEED_IMG = BUILD_DIR / "ext4_seed.img"
TB_CPP = ROOT / "verification/s3b_m3b_linux_tb.cpp"

EXPECTED_SEED_TEXT = "FURSOY_SLICE3B_EXT4_SEED_V1_OK\n"
DEFAULT_THREADS = {2: 4, 4: 2}


def utc_now_iso() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def sha256_file(p: Path) -> str:
    h = hashlib.sha256()
    with p.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def fnv1a64(data: bytes) -> int:
    h = 14695981039346656037
    mask = (1 << 64) - 1
    for b in data:
        h = ((h ^ b) * 1099511628211) & mask
    return h


def expected_persist_payload() -> bytes:
    return bytes(((i * 73) ^ (i >> 5) ^ 0x5A) & 0xFF for i in range(8192))


def read_proc_vmhwm_kib(pid: int) -> int | None:
    try:
        with open(f"/proc/{pid}/status", "r", encoding="utf-8") as f:
            for line in f:
                if line.startswith("VmHWM:"):
                    parts = line.split()
                    if len(parts) >= 2:
                        return int(parts[1])
    except OSError:
        pass
    return None


def verify_elf_rvc_present(elf_path: Path, label: str) -> dict[str, Any]:
    if not elf_path.exists():
        raise RuntimeError(f"Missing ELF for RVC verification ({label}): {elf_path}")
    rc, hdr = run_cmd(["riscv64-linux-gnu-readelf", "-h", "-A", str(elf_path)], timeout_s=60)
    if rc != 0:
        raise RuntimeError(f"readelf failed on {elf_path}:\n{hdr}")
    flags_line = ""
    arch_line = ""
    rvc_set = False
    for line in hdr.splitlines():
        if "Flags:" in line:
            flags_line = line.strip()
            parts = line.split("Flags:")[-1].strip().split()
            rvc_set = bool(int(parts[0].rstrip(","), 16) & 0x1)
        if "Tag_RISCV_arch:" in line:
            arch_line = line.strip()
    if not rvc_set:
        raise RuntimeError(f"{label} ({elf_path}) does NOT have EF_RISCV_RVC set: {flags_line}")
    return {
        "path": str(elf_path.relative_to(ROOT)),
        "sha256": sha256_file(elf_path),
        "elf_flags": flags_line,
        "riscv_arch_tag": arch_line,
        "rvc_present": True,
    }


def verify_opensbi_unmodified() -> dict[str, Any]:
    if not (OPENSBI_SRC / ".git").exists():
        raise RuntimeError(f"Upstream OpenSBI source missing at {OPENSBI_SRC}")
    rc, rev = run_cmd(["git", "-C", str(OPENSBI_SRC), "rev-parse", "HEAD"], timeout_s=30)
    if rc != 0:
        raise RuntimeError(f"git rev-parse failed in {OPENSBI_SRC}:\n{rev}")
    rev = rev.strip()
    if rev != OPENSBI_EXPECTED_COMMIT:
        raise RuntimeError(f"OpenSBI commit mismatch: got {rev}, expected {OPENSBI_EXPECTED_COMMIT}")
    rc, st = run_cmd(["git", "-C", str(OPENSBI_SRC), "status", "--porcelain"], timeout_s=30)
    if rc != 0 or st.strip():
        raise RuntimeError(f"OpenSBI source tree is NOT clean/unmodified:\n{st}")
    return {
        "tag": "v1.5.1",
        "commit": rev,
        "unmodified_clean": True,
    }


def build_dtb(num_harts: int) -> tuple[Path, Path, dict[str, Any]]:
    dts_dir = BUILD_DIR / "dts"
    dts_path = dts_dir / f"fursoy_s3b_n{num_harts}.dts"
    dtb_path = dts_dir / f"fursoy_s3b_n{num_harts}.dtb"
    dts_dir.mkdir(parents=True, exist_ok=True)
    dts_path.write_text(render_dts(num_harts=num_harts, bootargs=DEFAULT_BOOTARGS), encoding="utf-8")
    compile_dtb(dts_path, dtb_path)

    rc, dts_out = run_cmd(["dtc", "-I", "dtb", "-O", "dts", str(dtb_path)], timeout_s=30)
    if rc != 0:
        raise RuntimeError(f"dtc decompile failed for {dtb_path}:\n{dts_out}")
    isas = re.findall(r'riscv,isa\s*=\s*"([^"]+)"', dts_out)
    if len(isas) != num_harts or any(x != EXPECTED_ISA for x in isas):
        raise RuntimeError(f"DTB ISA mismatch: expected {num_harts}x {EXPECTED_ISA!r}, got {isas}")
    info = {
        "dtb_path": str(dtb_path.relative_to(ROOT)),
        "dtb_sha256": sha256_file(dtb_path),
        "cpu_nodes": len(isas),
        "riscv_isa": EXPECTED_ISA,
    }
    return dts_path, dtb_path, info


def build_opensbi_fw_jump(num_harts: int, dtb_path: Path, jobs: int) -> tuple[Path, dict[str, Any]]:
    sbi_meta = verify_opensbi_unmodified()
    out_dir = BUILD_DIR / f"opensbi_n{num_harts}"
    fw_bin = out_dir / "platform/generic/firmware/fw_jump.bin"
    meta_file = out_dir / ".fw_meta.json"
    expected_meta = {
        "opensbi_commit": OPENSBI_EXPECTED_COMMIT,
        "dtb_sha256": sha256_file(dtb_path),
        "fw_text_start": "0x80000000",
        "fw_jump_offset": "0x200000",
        "fw_jump_fdt_offset": "0x2200000",
    }
    if fw_bin.exists() and meta_file.exists():
        try:
            if json.loads(meta_file.read_text(encoding="utf-8")) == expected_meta:
                return fw_bin, {
                    **sbi_meta,
                    "fw_jump_bin": str(fw_bin.relative_to(ROOT)),
                    "fw_jump_bytes": fw_bin.stat().st_size,
                    "fw_jump_sha256": sha256_file(fw_bin),
                    "cached": True,
                }
        except (OSError, json.JSONDecodeError):
            pass

    shutil.rmtree(out_dir, ignore_errors=True)
    out_dir.mkdir(parents=True, exist_ok=True)
    cmd = [
        "make",
        "-C",
        str(OPENSBI_SRC),
        f"O={out_dir}",
        "CROSS_COMPILE=riscv64-linux-gnu-",
        "PLATFORM=generic",
        "FW_TEXT_START=0x80000000",
        "FW_JUMP_OFFSET=0x200000",
        "FW_JUMP_FDT_OFFSET=0x2200000",
        f"FW_FDT_PATH={dtb_path}",
        f"-j{jobs}",
    ]
    print(f"[S3B-M3b N={num_harts}] Building unmodified upstream OpenSBI v1.5.1 fw_jump.bin...", flush=True)
    t0 = time.monotonic()
    rc, out = run_cmd(cmd, timeout_s=300)
    if rc != 0 or not fw_bin.exists():
        raise RuntimeError(f"OpenSBI v1.5.1 build failed:\n{out[-3000:]}")
    dt_s = time.monotonic() - t0
    meta_file.write_text(json.dumps(expected_meta, indent=2) + "\n", encoding="utf-8")
    print(f"[S3B-M3b N={num_harts}] Built {fw_bin.name} ({fw_bin.stat().st_size} B) in {dt_s:.1f}s", flush=True)
    return fw_bin, {
        **sbi_meta,
        "fw_jump_bin": str(fw_bin.relative_to(ROOT)),
        "fw_jump_bytes": fw_bin.stat().st_size,
        "fw_jump_sha256": sha256_file(fw_bin),
        "cached": False,
    }


def compile_s3b_verify() -> tuple[Path, dict[str, Any]]:
    BUILD_DIR.mkdir(parents=True, exist_ok=True)
    cmd = [
        "riscv64-linux-gnu-gcc",
        "-std=c11",
        "-O2",
        "-Wall",
        "-Wextra",
        "-Werror",
        "-march=rv64gc",
        "-mabi=lp64d",
        "-static",
        str(S3B_VERIFY_SRC),
        "-o",
        str(S3B_VERIFY_BIN),
    ]
    rc, out = run_cmd(cmd, timeout_s=120)
    if rc != 0:
        raise RuntimeError(f"Failed to compile s3b_verify.c:\n{out}")
    elf_info = verify_elf_rvc_present(S3B_VERIFY_BIN, "s3b_verify")
    return S3B_VERIFY_BIN, elf_info


def ensure_s3b_initramfs() -> tuple[Path, dict[str, Any]]:
    if not S2_INITRAMFS.exists():
        raise RuntimeError(f"Base initramfs {S2_INITRAMFS} missing (run tools/build_initramfs.py --mode s2 first)")
    s3b_bin, elf_info = compile_s3b_verify()
    entries = parse_newc_cpio(S2_INITRAMFS.read_bytes())

    init_bytes = S3B_INIT_SH.read_bytes()
    s3b_bin_bytes = s3b_bin.read_bytes()

    new_entries: list[dict[str, Any]] = []
    has_mnt = False
    replaced_init = False
    replaced_s3b_bin = False
    for e in entries:
        if e["name"] == "init":
            e = dict(e)
            e["mode"] = 0o100755
            e["data"] = init_bytes
            replaced_init = True
        elif e["name"] == "bin/s3b_verify":
            e = dict(e)
            e["mode"] = 0o100755
            e["data"] = s3b_bin_bytes
            replaced_s3b_bin = True
        elif e["name"] == "mnt":
            has_mnt = True
        new_entries.append(e)

    if not replaced_init:
        new_entries.append({"name": "init", "mode": 0o100755, "nlink": 1, "data": init_bytes})
    if not replaced_s3b_bin:
        new_entries.append({"name": "bin/s3b_verify", "mode": 0o100755, "nlink": 1, "data": s3b_bin_bytes})
    if not has_mnt:
        new_entries.append({"name": "mnt", "mode": 0o040755, "nlink": 2, "data": b""})

    S3B_INITRAMFS.parent.mkdir(parents=True, exist_ok=True)
    S3B_INITRAMFS.write_bytes(encode_newc_cpio(new_entries))
    return S3B_INITRAMFS, elf_info


def ensure_s3b_kernel(jobs: int, rebuild: bool = False) -> tuple[Path, dict[str, Any]]:
    initramfs, verify_elf_info = ensure_s3b_initramfs()
    meta_path = LINUX_S3B_DIR / ".fursoy_s3b_meta.json"
    expected_meta = {
        "defconfig_sha256": sha256_file(DEFCONFIG_SRC),
        "patch_sha256": sha256_file(PATCH_MISALIGNED),
        "initramfs_sha256": sha256_file(initramfs),
    }

    if not rebuild and LINUX_S3B_IMAGE.exists() and LINUX_S3B_VMLINUX.exists() and meta_path.exists():
        try:
            if json.loads(meta_path.read_text(encoding="utf-8")) == expected_meta:
                print(
                    f"[KERNEL-S3B] Reusing fresh RV64GC SMP Image: {LINUX_S3B_IMAGE} "
                    f"({LINUX_S3B_IMAGE.stat().st_size} bytes)",
                    flush=True,
                )
                return LINUX_S3B_IMAGE, {
                    "vmlinux": verify_elf_rvc_present(LINUX_S3B_VMLINUX, "vmlinux"),
                    "s3b_verify": verify_elf_info,
                    "kernel_image_sha256": sha256_file(LINUX_S3B_IMAGE),
                    "kernel_image_bytes": LINUX_S3B_IMAGE.stat().st_size,
                    "config_checks": verify_kernel_config(),
                }
        except (OSError, json.JSONDecodeError):
            pass

    if not (LINUX_S3B_DIR / "Makefile").exists():
        if not LINUX_TARBALL.exists():
            raise RuntimeError(f"Missing Linux tarball: {LINUX_TARBALL}")
        print(f"[KERNEL-S3B] Extracting {LINUX_TARBALL.name} into {LINUX_S3B_DIR}...", flush=True)
        LINUX_S3B_DIR.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            ["tar", "-xJf", str(LINUX_TARBALL), "--strip-components=1", "-C", str(LINUX_S3B_DIR)],
            check=True,
        )

    cpufeat = LINUX_S3B_DIR / "arch/riscv/kernel/cpufeature.c"
    if "RISCV_HWPROBE_MISALIGNED_UNSUPPORTED" not in cpufeat.read_text(encoding="utf-8"):
        print(f"[KERNEL-S3B] Applying {PATCH_MISALIGNED.name}...", flush=True)
        subprocess.run(["patch", "-p1", "-i", str(PATCH_MISALIGNED)], cwd=LINUX_S3B_DIR, check=True)

    (LINUX_S3B_DIR / "usr/initramfs_data.cpio").write_bytes(initramfs.read_bytes())
    (LINUX_S3B_DIR / ".config").write_bytes(DEFCONFIG_SRC.read_bytes())

    env = os.environ.copy()
    env["ARCH"] = "riscv"
    env["CROSS_COMPILE"] = "riscv64-linux-gnu-"

    print("[KERNEL-S3B] Running make olddefconfig...", flush=True)
    subprocess.run(["make", "olddefconfig"], cwd=LINUX_S3B_DIR, env=env, check=True)
    cfg_checks = verify_kernel_config()

    print(f"[KERNEL-S3B] Building Linux {LINUX_VER} RV64GC SMP Image (-j{jobs})...", flush=True)
    t0 = time.monotonic()
    subprocess.run(["make", f"-j{jobs}", "Image"], cwd=LINUX_S3B_DIR, env=env, check=True)
    dt_s = time.monotonic() - t0
    if not LINUX_S3B_IMAGE.exists() or not LINUX_S3B_VMLINUX.exists():
        raise RuntimeError("Linux 6.6.50 RV64GC Image/vmlinux missing after build")

    vmlinux_info = verify_elf_rvc_present(LINUX_S3B_VMLINUX, "vmlinux")
    meta_path.write_text(json.dumps(expected_meta, indent=2) + "\n", encoding="utf-8")
    print(
        f"[KERNEL-S3B] Built {LINUX_S3B_IMAGE} ({LINUX_S3B_IMAGE.stat().st_size} B) in {dt_s:.1f}s "
        f"flags={vmlinux_info['elf_flags']}",
        flush=True,
    )
    return LINUX_S3B_IMAGE, {
        "vmlinux": vmlinux_info,
        "s3b_verify": verify_elf_info,
        "kernel_image_sha256": sha256_file(LINUX_S3B_IMAGE),
        "kernel_image_bytes": LINUX_S3B_IMAGE.stat().st_size,
        "config_checks": cfg_checks,
    }


def verify_kernel_config() -> dict[str, bool]:
    txt = (LINUX_S3B_DIR / ".config").read_text(encoding="utf-8")
    checks = {
        "CONFIG_RISCV_ISA_C": "CONFIG_RISCV_ISA_C=y" in txt,
        "CONFIG_FPU": "CONFIG_FPU=y" in txt,
        "CONFIG_RISCV_ISA_ZBB": "CONFIG_RISCV_ISA_ZBB=y" in txt,
        "CONFIG_RISCV_ISA_ZICBOZ": "CONFIG_RISCV_ISA_ZICBOZ=y" in txt,
        "CONFIG_RISCV_ISA_V_disabled": "CONFIG_RISCV_ISA_V=y" not in txt,
        "CONFIG_SMP": "CONFIG_SMP=y" in txt,
        "CONFIG_NR_CPUS_4": "CONFIG_NR_CPUS=4" in txt,
        "CONFIG_RISCV_SBI": "CONFIG_RISCV_SBI=y" in txt,
        "CONFIG_RISCV_TIMER": "CONFIG_RISCV_TIMER=y" in txt,
        "CONFIG_SIFIVE_PLIC": "CONFIG_SIFIVE_PLIC=y" in txt,
        "CONFIG_SERIAL_8250": "CONFIG_SERIAL_8250=y" in txt,
        "CONFIG_SERIAL_8250_CONSOLE": "CONFIG_SERIAL_8250_CONSOLE=y" in txt,
        "CONFIG_VIRTIO_MMIO": "CONFIG_VIRTIO_MMIO=y" in txt,
        "CONFIG_VIRTIO_BLK": "CONFIG_VIRTIO_BLK=y" in txt,
        "CONFIG_EXT4_FS": "CONFIG_EXT4_FS=y" in txt,
    }
    bad = [k for k, v in checks.items() if not v]
    if bad:
        raise RuntimeError(f"Linux S3B .config missing required options: {bad}")
    return checks


def build_ext4_seed_image(size_mib: int = 8) -> tuple[Path, dict[str, Any]]:
    seed_dir = BUILD_DIR / "ext4_seed_dir"
    shutil.rmtree(seed_dir, ignore_errors=True)
    seed_dir.mkdir(parents=True, exist_ok=True)
    (seed_dir / "seed.txt").write_text(EXPECTED_SEED_TEXT, encoding="utf-8")

    EXT4_SEED_IMG.parent.mkdir(parents=True, exist_ok=True)
    if EXT4_SEED_IMG.exists():
        EXT4_SEED_IMG.unlink()
    with EXT4_SEED_IMG.open("wb") as f:
        f.truncate(size_mib * 1024 * 1024)

    rc, out = run_cmd(
        ["mkfs.ext4", "-q", "-F", "-b", "4096", "-L", "FURSOY_S3B", "-d", str(seed_dir), str(EXT4_SEED_IMG)],
        timeout_s=60,
    )
    if rc != 0:
        raise RuntimeError(f"mkfs.ext4 failed:\n{out}")

    rc, fsck_out = run_cmd(["e2fsck", "-fn", str(EXT4_SEED_IMG)], timeout_s=60)
    if rc != 0:
        raise RuntimeError(f"Seed ext4 image failed e2fsck -fn:\n{fsck_out}")

    return EXT4_SEED_IMG, {
        "path": str(EXT4_SEED_IMG.relative_to(ROOT)),
        "size_bytes": EXT4_SEED_IMG.stat().st_size,
        "sectors": EXT4_SEED_IMG.stat().st_size // 512,
        "sha256": sha256_file(EXT4_SEED_IMG),
        "e2fsck_clean": True,
    }


def verify_ext4_disk_out(disk_out: Path) -> dict[str, Any]:
    if not disk_out.exists():
        return {"passed": False, "error": f"missing {disk_out}"}
    rc_fsck, fsck_out = run_cmd(["e2fsck", "-fn", str(disk_out)], timeout_s=60)
    dump_file = disk_out.parent / "host_dumped_persist.bin"
    if dump_file.exists():
        dump_file.unlink()
    rc_dbg, dbg_out = run_cmd(
        ["debugfs", "-R", f"dump /fursoy_persist.bin {dump_file}", str(disk_out)],
        timeout_s=60,
    )
    expected = expected_persist_payload()
    exp_ck = fnv1a64(expected)
    got_bytes = dump_file.read_bytes() if dump_file.exists() else b""
    got_ck = fnv1a64(got_bytes) if got_bytes else 0
    payload_match = (len(got_bytes) == len(expected)) and (got_bytes == expected) and (got_ck == exp_ck)
    return {
        "passed": (rc_fsck == 0) and (rc_dbg == 0) and payload_match,
        "e2fsck_rc": rc_fsck,
        "debugfs_rc": rc_dbg,
        "persist_bytes": len(got_bytes),
        "expected_bytes": len(expected),
        "persist_fnv1a64": f"0x{got_ck:016x}",
        "expected_fnv1a64": f"0x{exp_ck:016x}",
        "payload_exact_match": payload_match,
        "disk_out_sha256": sha256_file(disk_out),
        "e2fsck_tail": fsck_out.strip()[-300:],
        "debugfs_tail": dbg_out.strip()[-200:],
    }


def extract_last_json(output: str) -> dict[str, Any]:
    m = re.search(r"\{\s*\n\s*\"status\":.*\}\s*$", output, flags=re.S)
    if m:
        return json.loads(m.group(0))
    start = output.rfind("\n{")
    if start == -1:
        start = output.find("{")
    else:
        start += 1
    end = output.rfind("}")
    if start == -1 or end == -1 or end <= start:
        raise ValueError(f"No JSON object found in TB output:\n{output[-1500:]}")
    return json.loads(output[start : end + 1])


def run_config(
    num_harts: int,
    threads: int,
    max_cycles: int,
    smoke_mode: bool,
    jobs: int,
    kernel_img: Path,
    seed_img: Path,
    build_only: bool,
) -> dict[str, Any]:
    cfg_dir = BUILD_DIR / f"n{num_harts}"
    cfg_dir.mkdir(parents=True, exist_ok=True)

    _, dtb_path, dtb_info = build_dtb(num_harts)
    fw_bin, sbi_info = build_opensbi_fw_jump(num_harts, dtb_path, jobs=jobs)

    soc_mdir, soc_lib, global_objs, soc_s, rebuilt = ensure_soc_lib(
        num_harts=num_harts,
        jobs=jobs,
        threads=threads,
        smp_coherence_en=1,
        log_path=cfg_dir / f"soc_build_n{num_harts}_t{threads}.log",
    )
    exe_path, link_s = link_verilator_tb(
        num_harts=num_harts,
        tb_cpp=TB_CPP,
        soc_mdir=soc_mdir,
        soc_lib=soc_lib,
        global_objs=global_objs,
        exe_path=cfg_dir / f"Vs3b_m3b_linux_n{num_harts}_t{threads}",
        threads=threads,
    )
    print(
        f"[S3B-M3b N={num_harts}] Ready: exe={exe_path.name} soc_rebuilt={rebuilt} "
        f"soc_s={soc_s:.1f} link_s={link_s:.1f} dtb_isa={dtb_info['riscv_isa']}",
        flush=True,
    )
    if build_only:
        return {
            "num_harts": num_harts,
            "verilator_threads": threads,
            "status": "built",
            "dtb": dtb_info,
            "opensbi": sbi_info,
            "binary": str(exe_path.relative_to(ROOT)),
        }

    tag = "smoke" if smoke_mode else "full"
    console_log = cfg_dir / f"console_n{num_harts}_{tag}.log"
    disk_out = cfg_dir / f"ext4_out_n{num_harts}_{tag}.img"
    cmd = [
        str(exe_path),
        str(fw_bin),
        str(kernel_img),
        str(seed_img),
        str(disk_out),
        str(max_cycles),
        str(console_log),
        "1" if smoke_mode else "0",
    ]
    print(f"[S3B-M3b N={num_harts}] Launching ({tag}): {' '.join(cmd)}", flush=True)
    started_at = utc_now_iso()
    t0 = time.monotonic()

    proc = subprocess.Popen(
        cmd,
        cwd=ROOT,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        errors="replace",
        bufsize=1,
    )
    assert proc.stdout is not None and proc.stderr is not None

    stdout_chunks: list[str] = []

    def _read_stdout() -> None:
        assert proc.stdout is not None
        for ln in proc.stdout:
            stdout_chunks.append(ln)
            s = ln.rstrip("\n")
            if any(
                tok in s
                for tok in (
                    "OpenSBI v",
                    "Boot HART PMP",
                    "Domain0 Region",
                    "Boot HART ISA",
                    "Boot HART Features",
                    "Linux version",
                    "riscv_timer",
                    "sstc",
                    "virtio_blk",
                    "vda:",
                    "Brought up ",
                    "Run /init",
                    "[SMP_",
                    "[S3B_",
                    "[UART_RX_",
                    "EXT4-fs",
                    "Kernel panic",
                    "Oops:",
                    "unhandled signal",
                    "SIGILL",
                )
            ):
                print(f"[N={num_harts} UART] {s}", flush=True)

    th_out = threading.Thread(target=_read_stdout, daemon=True)
    th_out.start()

    peak_vmhwm_kib = 0
    for err_ln in proc.stderr:
        s = err_ln.rstrip("\n")
        if "[S3B-M3b TB]" in s or "ERROR" in s or "WATCHDOG" in s:
            m_c = re.search(r"cyc=(\d+)", s)
            if not m_c or (int(m_c.group(1)) % 1000000 == 0):
                print(f"[N={num_harts} TB] {s}", flush=True)
        vm = read_proc_vmhwm_kib(proc.pid)
        if vm is not None and vm > peak_vmhwm_kib:
            peak_vmhwm_kib = vm

    th_out.join()
    rc = proc.wait()
    wall_s = time.monotonic() - t0
    finished_at = utc_now_iso()
    child_rss = int(resource.getrusage(resource.RUSAGE_CHILDREN).ru_maxrss)
    peak_rss_kib = peak_vmhwm_kib if peak_vmhwm_kib > 0 else child_rss

    full_stdout = "".join(stdout_chunks)
    tb_json = extract_last_json(full_stdout)
    con_text = console_log.read_text(encoding="utf-8", errors="replace") if console_log.exists() else full_stdout

    markers = {
        "opensbi_banner": "OpenSBI v1.5.1" in con_text,
        "opensbi_pmp": "Boot HART PMP Count       : 16" in con_text and "Domain0 Region00" in con_text,
        "opensbi_sstc_feature": "sstc" in con_text,
        "linux_banner": "Linux version 6.6.50" in con_text,
        "brought_up_cpus": f"Brought up 1 node, {num_harts} CPUs" in con_text,
        "smp_cpuinfo_pass": f"[SMP_CPUINFO_PASS] online={num_harts}" in con_text,
        "s3b_isa_pass": "[S3B_ISA_PASS]" in con_text,
        "s3b_zicboz_pass": "[S3B_ZICBOZ_PASS]" in con_text,
        "s3b_ext4_seed_pass": "[S3B_EXT4_SEED_PASS]" in con_text,
        "s3b_ext4_write_pass": "[S3B_EXT4_WRITE_PASS]" in con_text,
        "s3b_ext4_persist_pass": "[S3B_EXT4_PERSIST_PASS]" in con_text,
        "uart_rx_echo_pass": "[UART_RX_ECHO_PASS] FURSOY_RX_PING_42" in con_text,
        "smp_affinity_pass": "[SMP_AFFINITY_PASS]" in con_text,
        "smp_pthreads_pass": f"[SMP_PTHREADS_PASS] cpus={num_harts}" in con_text,
        "smp_fpu_preempt_pass": "[SMP_FPU_PREEMPT_PASS]" in con_text,
        "s3b_m3b_linux_all_pass": "[S3B_M3B_LINUX_ALL_PASS]" in con_text,
    }

    fatal_patterns = {
        "kernel_panic": bool(tb_json.get("seen_kernel_panic")) or ("Kernel panic" in con_text),
        "oops_or_bug": bool(tb_json.get("seen_oops")) or ("Oops:" in con_text) or ("Unable to handle kernel" in con_text),
        "rcu_stall": bool(tb_json.get("seen_rcu_stall")) or ("rcu_sched self-detected stall" in con_text),
        "ext4_error": bool(tb_json.get("seen_ext4_error")) or ("EXT4-fs error" in con_text),
        "userspace_fail": bool(tb_json.get("seen_userspace_fail"))
        or ("FURSOY_USERSPACE_FAIL" in con_text)
        or ("[S3B_M3B_LINUX_FAIL]" in con_text)
        or ("[SMP_TEST_FAIL]" in con_text),
        "unhandled_signal": bool(re.search(r"unhandled signal|SIGILL|SIGSEGV|Illegal instruction|Segmentation fault", con_text)),
        "watchdog_triggered": bool(tb_json.get("watchdog_triggered")),
        "blk_errors": int(tb_json.get("blk_errors", 0)) > 0,
    }

    host_ext4 = {"skipped_smoke": True} if smoke_mode else verify_ext4_disk_out(disk_out)

    fpu_metrics: dict[str, Any] = {}
    m_fpu = re.search(
        r"\[SMP_FPU_PREEMPT_PASS\] threads=(\d+) cpus=(\d+) rounds=(\d+) migrations=(\d+) regs_checked=(\d+) frm_modes=(\d+)",
        con_text,
    )
    if m_fpu:
        fpu_metrics = {
            "threads": int(m_fpu.group(1)),
            "cpus": int(m_fpu.group(2)),
            "rounds": int(m_fpu.group(3)),
            "migrations": int(m_fpu.group(4)),
            "regs_checked": int(m_fpu.group(5)),
            "frm_modes": int(m_fpu.group(6)),
        }

    m_isa = re.search(r"\[S3B_ISA_PASS\]\s*(.+)", con_text)
    cpuinfo_isa = m_isa.group(1).strip() if m_isa else ""

    no_fatals = not any(fatal_patterns.values())
    if smoke_mode:
        passed = (
            rc == 0
            and no_fatals
            and markers["opensbi_banner"]
            and markers["opensbi_pmp"]
            and markers["linux_banner"]
        )
    else:
        passed = (
            rc == 0
            and no_fatals
            and all(markers.values())
            and bool(host_ext4.get("passed"))
            and int(tb_json.get("uart_rx_bytes", 0)) == 18
            and int(tb_json.get("blk_rd_beats", 0)) > 0
            and int(tb_json.get("blk_wr_beats", 0)) > 0
            and int(tb_json.get("virtio_irq_rises", 0)) > 0
            and int(tb_json.get("uart_irq_rises", 0)) > 0
        )

    res: dict[str, Any] = {
        "num_harts": num_harts,
        "mode": tag,
        "verilator_threads": threads,
        "status": "pass" if passed else "fail",
        "exit_code": rc,
        "started_at_utc": started_at,
        "finished_at_utc": finished_at,
        "wall_sec": round(wall_s, 2),
        "peak_rss_mib": round(peak_rss_kib / 1024.0, 1),
        "dtb": dtb_info,
        "opensbi": sbi_info,
        "console_log": str(console_log.relative_to(ROOT)),
        "disk_out": str(disk_out.relative_to(ROOT)),
        "cpuinfo_isa": cpuinfo_isa,
        "markers": markers,
        "fatal_patterns": fatal_patterns,
        "fpu_preempt_metrics": fpu_metrics,
        "host_ext4_verification": host_ext4,
        "tb": tb_json,
    }
    res_path = cfg_dir / f"result_{tag}.json"
    res_path.write_text(json.dumps(res, indent=2) + "\n", encoding="utf-8")
    print(
        f"[S3B-M3b N={num_harts}] {tag.upper()} {'PASS' if passed else 'FAIL'} "
        f"cycles={tb_json.get('cycles')} wall={wall_s:.1f}s rate={tb_json.get('cycles_per_sec')} cyc/s "
        f"blk_rd={tb_json.get('blk_rd_beats')} blk_wr={tb_json.get('blk_wr_beats')} "
        f"rx={tb_json.get('uart_rx_bytes')}B host_ext4={host_ext4.get('passed')}",
        flush=True,
    )
    return res


def main() -> int:
    parser = argparse.ArgumentParser(description="Fursoy S3B-M3b OpenSBI + RV64GC SMP Linux + ext4 Runner")
    parser.add_argument("--num-harts", default="2,4", help="Comma-separated hart counts (default: 2,4)")
    parser.add_argument("--max-cycles", type=int, default=150_000_000)
    parser.add_argument("--smoke-cycles", type=int, default=None, help="Run fast smoke boot of C cycles")
    parser.add_argument("--build-only", action="store_true")
    parser.add_argument("--rebuild-kernel", action="store_true")
    parser.add_argument("--report", type=Path, default=BUILD_DIR / "s3b_m3b_linux_report.json")
    args = parser.parse_args()

    harts_list = [int(x.strip()) for x in args.num_harts.split(",") if x.strip()]
    jobs = get_build_jobs()
    rtl_sha = compute_rtl_sha256()

    kernel_img, kernel_info = ensure_s3b_kernel(jobs=jobs, rebuild=args.rebuild_kernel)
    seed_img, seed_info = build_ext4_seed_image(size_mib=8)

    smoke_mode = args.smoke_cycles is not None
    cap_cycles = args.smoke_cycles if smoke_mode else args.max_cycles

    runs: dict[str, Any] = {}
    all_ok = True
    for nh in harts_list:
        threads = int(os.environ["FURSOY_VERILATOR_THREADS"]) if os.environ.get("FURSOY_VERILATOR_THREADS") else DEFAULT_THREADS.get(nh, 2)
        r = run_config(
            num_harts=nh,
            threads=threads,
            max_cycles=cap_cycles,
            smoke_mode=smoke_mode,
            jobs=jobs,
            kernel_img=kernel_img,
            seed_img=seed_img,
            build_only=args.build_only,
        )
        runs[f"n{nh}"] = r
        if not args.build_only and r["status"] != "pass":
            all_ok = False
            break

    report = {
        "milestone": "S3B-M3b",
        "generated_at_utc": utc_now_iso(),
        "rtl_sha256": rtl_sha,
        "mode": "build_only" if args.build_only else ("smoke" if smoke_mode else "full"),
        "status": "built" if args.build_only else ("pass" if all_ok else "fail"),
        "kernel": kernel_info,
        "ext4_seed": seed_info,
        "runs": runs,
    }
    args.report.parent.mkdir(parents=True, exist_ok=True)
    args.report.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"[S3B-M3b] Report written to {args.report} (status={report['status']})", flush=True)
    return 0 if (args.build_only or all_ok) else 1


if __name__ == "__main__":
    raise SystemExit(main())
