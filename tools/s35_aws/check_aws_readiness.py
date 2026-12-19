#!/usr/bin/env python3
"""Fursoy Slice-3.5 AWS Cloud Readiness & Spot Pricing Audit (Read-Only).

Performs zero mutating AWS calls (no EC2 launch, no S3 creation).
If `aws` CLI and credentials are configured locally, queries:
  1. `aws sts get-caller-identity` (account & IAM principal)
  2. Live Spot prices (`describe-spot-price-history`) for `r7i.4xlarge`, `r7i.8xlarge`, `f2.6xlarge`
  3. Active EC2 instances (`describe-instances`, confirming 0 stray running instances)
  4. Relevant EC2 Spot vCPU service quotas (`service-quotas get-service-quota`)
  5. Configured AWS Budgets (`budgets describe-budgets`)

If `aws` CLI or credentials are not yet configured locally, prints the
pre-flight AWS account setup checklist and exits cleanly with status 0.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import shutil
import subprocess
import sys
from typing import Any

TARGET_INSTANCE_TYPES = ["r7i.4xlarge", "r7i.8xlarge", "f2.6xlarge"]
# AWS Service Quotas codes for EC2 Spot vCPUs:
#   L-34B43A08 = All Standard (A, C, D, H, I, M, R, T, Z) Spot Instance Requests
#   L-88CF9481 = All F Spot Instance Requests (F1/F2)
SPOT_QUOTA_CODES = [
    ("L-34B43A08", "All Standard Spot Instance Requests (vCPUs, covers r7i)"),
    ("L-88CF9481", "All F Spot Instance Requests (vCPUs, covers f2)"),
]


def run_ro(cmd: list[str]) -> tuple[int, str, str]:
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    return proc.returncode, proc.stdout.strip(), proc.stderr.strip()


def print_setup_checklist(reason: str, region: str) -> None:
    print("=" * 78)
    print("FURSOY SLICE-3.5 AWS READINESS CHECK (READ-ONLY)")
    print("=" * 78)
    print(f"Status: NOT CONFIGURED LOCALLY ({reason})")
    print()
    print("Actionable AWS Pre-Flight Setup Checklist:")
    print("  1. Install AWS CLI v2 inside Ubuntu WSL2:")
    print("       curl -fsSL https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip -o /tmp/awscliv2.zip")
    print("       unzip -q /tmp/awscliv2.zip -d /tmp && sudo /tmp/aws/install")
    print("  2. Configure IAM credentials (`aws configure`) for a least-privilege IAM user")
    print(f"     in region `{region}` (or us-east-1 / us-west-2 where F2 + FPGA Developer AMI exist).")
    print("     NEVER copy ~/.aws or SSH keys onto EC2; create an EC2 IAM Instance Profile instead.")
    print("  3. Create AWS Budgets alert thresholds on the account before launching compute.")
    print("  4. Verify EC2 Spot vCPU Service Quotas in target region:")
    print("       - Standard Spot (L-34B43A08): >= 16 vCPUs (for r7i.4xlarge synth) or >= 32 (r7i.8xlarge P&R)")
    print("       - F-Series Spot (L-88CF9481): >= 24 vCPUs (for f2.6xlarge bring-up)")
    print("  5. Create private S3 bucket (same region as EC2/F2) for DCP checkpoints & AFI ingestion:")
    print(f"       s3://<FURSOY_S3_BUCKET>-{region}")
    print("  6. Subscribe to the 'FPGA Developer AMI - Ubuntu' (or Rocky Linux) on AWS Marketplace.")
    print("  7. Re-run `python3 -u tools/s35_aws/check_aws_readiness.py` to verify live Spot prices & quotas.")
    print("=" * 78)


def main() -> int:
    ap = argparse.ArgumentParser(description="Read-only AWS readiness & Spot price checker.")
    ap.add_argument("--region", default="us-east-1", help="AWS region to query (default: us-east-1)")
    ap.add_argument("--json-out", default="", help="Optional path to save read-only audit JSON")
    args = ap.parse_args()

    aws_bin = shutil.which("aws")
    if not aws_bin:
        print_setup_checklist("`aws` CLI not installed in PATH", args.region)
        return 0

    rc, out, err = run_ro([aws_bin, "sts", "get-caller-identity", "--output", "json"])
    if rc != 0:
        first_err = err.splitlines()[0] if err else "no valid credentials"
        print_setup_checklist(f"`aws sts get-caller-identity` failed: {first_err}", args.region)
        return 0

    ident: dict[str, Any] = json.loads(out)
    account_id = ident.get("Account", "unknown")
    arn = ident.get("Arn", "unknown")

    print("=" * 78)
    print("FURSOY SLICE-3.5 AWS READINESS CHECK (READ-ONLY)")
    print("=" * 78)
    print(f"Account : {account_id}")
    print(f"Identity: {arn}")
    print(f"Region  : {args.region}")

    audit: dict[str, Any] = {
        "checked_utc": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "region": args.region,
        "account_id": account_id,
        "spot_prices_usd_hr": {},
        "running_instances": [],
        "spot_quotas": {},
        "budgets": [],
    }

    # 1. Live Spot prices (last 6 hours)
    start_time = (dt.datetime.now(dt.timezone.utc) - dt.timedelta(hours=6)).strftime("%Y-%m-%dT%H:%M:%SZ")
    print("\n[1] Live Spot Prices (Linux/UNIX, USD/hr):")
    for itype in TARGET_INSTANCE_TYPES:
        rc, out, err = run_ro([
            aws_bin, "ec2", "describe-spot-price-history",
            "--region", args.region,
            "--instance-types", itype,
            "--product-descriptions", "Linux/UNIX",
            "--start-time", start_time,
            "--output", "json",
        ])
        if rc != 0:
            print(f"  - {itype:12s}: query failed ({err.splitlines()[0] if err else 'error'})")
            continue
        hist = json.loads(out).get("SpotPriceHistory", [])
        latest_by_az: dict[str, tuple[str, float]] = {}
        for item in hist:
            az = item["AvailabilityZone"]
            ts = item["Timestamp"]
            price = float(item["SpotPrice"])
            if az not in latest_by_az or ts > latest_by_az[az][0]:
                latest_by_az[az] = (ts, price)
        if not latest_by_az:
            print(f"  - {itype:12s}: no Spot history returned in {args.region}")
            continue
        cheapest_az, (_, cheapest_px) = min(latest_by_az.items(), key=lambda kv: kv[1][1])
        audit["spot_prices_usd_hr"][itype] = {
            "cheapest_az": cheapest_az,
            "cheapest_usd_hr": cheapest_px,
            "all_az": {az: px for az, (_, px) in sorted(latest_by_az.items())},
        }
        az_str = ", ".join(f"{az}=${px:.4f}" for az, (_, px) in sorted(latest_by_az.items()))
        print(f"  - {itype:12s}: min=${cheapest_px:.4f}/hr ({cheapest_az}) | {az_str}")

    # 2. Active EC2 instances check
    print("\n[2] Running/Pending EC2 Instances:")
    rc, out, err = run_ro([
        aws_bin, "ec2", "describe-instances",
        "--region", args.region,
        "--filters", "Name=instance-state-name,Values=pending,running,stopping",
        "--output", "json",
    ])
    if rc == 0:
        insts = []
        for res in json.loads(out).get("Reservations", []):
            for inst in res.get("Instances", []):
                insts.append({
                    "id": inst.get("InstanceId"),
                    "type": inst.get("InstanceType"),
                    "state": inst.get("State", {}).get("Name"),
                })
        audit["running_instances"] = insts
        print(f"  - Active count: {len(insts)}" + (" (CLEAN)" if not insts else f" -> {insts}"))
    else:
        print(f"  - Query failed ({err.splitlines()[0] if err else 'error'})")

    # 3. Service Quotas
    print("\n[3] EC2 Spot vCPU Quotas:")
    for code, desc in SPOT_QUOTA_CODES:
        rc, out, err = run_ro([
            aws_bin, "service-quotas", "get-service-quota",
            "--region", args.region,
            "--service-code", "ec2",
            "--quota-code", code,
            "--output", "json",
        ])
        if rc == 0:
            val = json.loads(out).get("Quota", {}).get("Value", "unknown")
            audit["spot_quotas"][code] = val
            print(f"  - {code} ({desc}): {val} vCPUs")
        else:
            print(f"  - {code} ({desc}): query failed ({err.splitlines()[0] if err else 'permission/unavailable'})")

    # 4. AWS Budgets
    print("\n[4] AWS Budgets:")
    rc, out, err = run_ro([
        aws_bin, "budgets", "describe-budgets",
        "--account-id", account_id,
        "--output", "json",
    ])
    if rc == 0:
        budgets = json.loads(out).get("Budgets", [])
        for b in budgets:
            bname = b.get("BudgetName", "?")
            limit = b.get("BudgetLimit", {})
            actual = b.get("CalculatedSpend", {}).get("ActualSpend", {})
            audit["budgets"].append({"name": bname, "limit": limit, "actual": actual})
            print(f"  - {bname}: limit={limit.get('Amount')} {limit.get('Unit')}, "
                  f"actual={actual.get('Amount', '0')} {actual.get('Unit', 'USD')}")
        if not budgets:
            print("  - NONE configured yet (recommend setting account budget alerts before launch).")
    else:
        print(f"  - Query failed ({err.splitlines()[0] if err else 'budgets:ViewBudget not granted'})")

    if args.json_out:
        with open(args.json_out, "w", encoding="utf-8") as fh:
            json.dump(audit, fh, indent=2)
            fh.write("\n")

    print("=" * 78)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
