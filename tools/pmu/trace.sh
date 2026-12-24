#!/bin/bash
# trace.sh NEW_DIR: record NVIDIA's Linux driver 580.178.04 while it starts, idles and unloads. Run as root on the laptop, on Linux,
# from a text console: no desktop or other program may use the MX250. docs/pmu-files.md has the whole procedure.
set -euo pipefail
O=${1:?usage: trace.sh NEW_DIR}; [ "$(id -u)" = 0 ] || { echo "run as root" >&2; exit 1; }
[ ! -e "$O" ] || { echo "$O exists" >&2; exit 1; }
v=$(modinfo -F version nvidia); [ "$v" = 580.178.04 ] || { echo "the nvidia module is $v, not 580.178.04" >&2; exit 1; }
for m in nouveau nvidia; do ! grep -q "^$m " /proc/modules || { echo "$m is loaded: unload it first" >&2; exit 1; }; done
T=/sys/kernel/tracing; [ -e $T/current_tracer ] || mount -t tracefs nodev $T
grep -qw mmiotrace $T/available_tracers || { echo "this kernel has no mmiotrace (CONFIG_MMIOTRACE)" >&2; exit 1; }
mkdir -p "$O"
echo 262144 > $T/buffer_size_kb
echo mmiotrace > $T/current_tracer          # takes all CPUs but one offline until it ends
cat $T/trace_pipe > "$O/mmiotrace.txt" & reader=$!
finish() { for m in nvidia_uvm nvidia_drm nvidia_modeset nvidia; do rmmod $m 2>/dev/null || true; done; sleep 2; echo nop > $T/current_tracer; sleep 1; kill $reader 2>/dev/null || true; }
trap finish EXIT
sleep 1
modprobe nvidia NVreg_DynamicPowerManagement=0
nvidia-smi -pm 1 > /dev/null                # keeps the driver awake, so that it lowers the clocks instead of leaving
sleep 60
nvidia-smi --query-gpu=pstate,clocks.sm,clocks.mem --format=csv,noheader | tee "$O/state.txt"   # want P8 and 405 MHz
nvidia-smi -pm 0 > /dev/null
trap - EXIT; finish
ls -l "$O/mmiotrace.txt"
