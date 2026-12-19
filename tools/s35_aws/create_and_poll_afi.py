#!/usr/bin/env python3
"""Submit an AWS EC2 F2 AFI build (`create-fpga-image`) and poll until `available`.

Can be invoked either:
  1. Locally immediately after the P&R instance uploads `${BUILD_TAG}.Developer_CL.tar`
     to S3 and terminates (avoids keeping EC2 compute running during AWS
     backend AFI ingestion), OR
  2. Directly from EC2 (`CREATE_AFI=1` in `run_s35_m3_build_afi.sh`) when the
     EC2 IAM role includes `ec2:CreateFpgaImage` and `ec2:DescribeFpgaImages`.

Writes `s35_m3_afi_manifest.json` containing `FpgaImageId` (`afi-...`),
`FpgaImageGlobalId` (`agfi-...`), `State`, input S3 URI, and UTC timestamps,
and optionally syncs the manifest to S3.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import subprocess
import sys
import time
from pathlib import Path


def utc_now() -> str:
    return dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def run_aws_json(args: list[str]) -> dict:
    cmd = ["aws", *args, "--output", "json"]
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise RuntimeError(
            f"AWS CLI failed (rc={proc.returncode}): {' '.join(cmd)}\n"
            f"STDOUT: {proc.stdout.strip()}\nSTDERR: {proc.stderr.strip()}"
        )
    return json.loads(proc.stdout)


def main() -> int:
    ap = argparse.ArgumentParser(description="Create and poll an AWS EC2 F2 AFI")
    ap.add_argument("--s3-bucket", required=True, help="S3 bucket holding Developer_CL.tar")
    ap.add_argument("--dcp-key", required=True, help="S3 key of <tag>.Developer_CL.tar")
    ap.add_argument("--logs-key", required=True, help="S3 key prefix for AWS AFI build logs")
    ap.add_argument("--region", default="us-east-1")
    ap.add_argument("--name", required=True, help="AFI name")
    ap.add_argument("--description", default="Fursoy Slice-3.5 FPGA AFI")
    ap.add_argument("--poll-interval-sec", type=int, default=60)
    ap.add_argument("--timeout-min", type=int, default=180)
    ap.add_argument("--no-poll", action="store_true", help="Submit create-fpga-image and exit without polling")
    ap.add_argument("--out-json", required=True, type=Path)
    ap.add_argument("--s3-manifest-uri", default="", help="Optional s3://... destination for manifest JSON")
    args = ap.parse_args()

    submitted_utc = utc_now()
    print(f"[AFI] Submitting aws ec2 create-fpga-image at {submitted_utc}...")
    create_resp = run_aws_json([
        "ec2", "create-fpga-image",
        "--region", args.region,
        "--name", args.name,
        "--description", args.description,
        "--input-storage-location", f"Bucket={args.s3_bucket},Key={args.dcp_key}",
        "--logs-storage-location", f"Bucket={args.s3_bucket},Key={args.logs_key}",
    ])

    afi_id = create_resp["FpgaImageId"]
    agfi_id = create_resp["FpgaImageGlobalId"]
    print(f"[AFI] Submitted: FpgaImageId={afi_id} FpgaImageGlobalId={agfi_id}")

    state_obj: dict = {"Code": "pending"}
    shell_version = ""
    pci_id: dict = {}
    completed_utc = ""

    if not args.no_poll:
        deadline = time.monotonic() + args.timeout_min * 60
        while True:
            desc = run_aws_json([
                "ec2", "describe-fpga-images",
                "--region", args.region,
                "--fpga-image-ids", afi_id,
            ])
            images = desc.get("FpgaImages", [])
            if not images:
                raise RuntimeError(f"describe-fpga-images returned 0 images for {afi_id}")
            img = images[0]
            state_obj = img.get("State", {})
            code = state_obj.get("Code", "unknown")
            msg = state_obj.get("Message", "")
            shell_version = img.get("ShellVersion", "")
            pci_id = img.get("PciId", {})
            print(f"[AFI] {utc_now()} | {afi_id} | State={code}" + (f" ({msg})" if msg else ""), flush=True)

            if code == "available":
                completed_utc = utc_now()
                break
            if code in ("failed", "unavailable"):
                completed_utc = utc_now()
                break
            if time.monotonic() >= deadline:
                raise TimeoutError(f"Timed out after {args.timeout_min} min waiting for {afi_id} (last state={code})")
            time.sleep(max(10, args.poll_interval_sec))

    manifest = {
        "schema": "fursoy.s35_m3_afi_manifest.v1",
        "region": args.region,
        "name": args.name,
        "description": args.description,
        "fpga_image_id": afi_id,
        "fpga_image_global_id": agfi_id,
        "input_dcp_s3_uri": f"s3://{args.s3_bucket}/{args.dcp_key}",
        "logs_s3_uri": f"s3://{args.s3_bucket}/{args.logs_key}",
        "submitted_utc": submitted_utc,
        "completed_utc": completed_utc,
        "state": state_obj,
        "shell_version": shell_version,
        "pci_id": pci_id,
    }

    args.out_json.parent.mkdir(parents=True, exist_ok=True)
    args.out_json.write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")
    print(f"[AFI] Wrote manifest -> {args.out_json}")

    if args.s3_manifest_uri:
        cp_cmd = ["aws", "s3", "cp", str(args.out_json), args.s3_manifest_uri, "--no-progress"]
        cp_proc = subprocess.run(cp_cmd, capture_output=True, text=True, check=False)
        if cp_proc.returncode != 0:
            raise RuntimeError(f"Failed syncing manifest to {args.s3_manifest_uri}: {cp_proc.stderr.strip()}")
        print(f"[AFI] Synced manifest -> {args.s3_manifest_uri}")

    if not args.no_poll and state_obj.get("Code") != "available":
        print(f"[AFI ERROR] AFI generation ended in state={state_obj}", file=sys.stderr)
        return 1

    print(f"[AFI PASS] {afi_id} / {agfi_id} ready.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
