#!/bin/sh
# Fursoy Slice-3B Milestone S3B-M3b RV64GC SMP + OpenSBI + VirtIO-blk ext4 + UART RX Userspace Init
exec 0</dev/console 1>/dev/console 2>/dev/console
export PATH=/bin:/sbin:/usr/bin:/usr/sbin

echo "===================================================="
echo "[INIT] Fursoy Slice-3B RV64GC SMP Linux active!"
echo "===================================================="
echo "FURSOY_USERSPACE_BEGIN"

fail() {
    echo "FURSOY_USERSPACE_FAIL: $1"
    echo "[S3B_M3B_LINUX_FAIL] $1"
    while true; do sleep 10; done
}

# Steps 01..05 in a single RV64GC static process (cpuinfo/ISA, Zicboz, ext4 rw/remount, UART RX, /proc/interrupts)
/bin/s3b_verify --all || fail "s3b_verify failed"

# Step 06: SMP affinity + pthreads + C11 stdatomic + oversubscribed CONFIG_FPU=y preemption stress
echo "[S3B 06] Running /bin/s2_smp_test (affinity + pthreads + stdatomic + FPU preemption)"
/bin/s2_smp_test || fail "s2_smp_test failed"

echo "FURSOY_USERSPACE_PASS"
echo "===================================================="
echo "[S3B_M3B_LINUX_ALL_PASS]"
echo "===================================================="

sync
while true; do
    sleep 10
done
