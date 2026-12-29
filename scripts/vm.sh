#!/usr/bin/env bash
# Run one command in a fresh test VM. Never reuse an earlier run's disks or exit code.
set -euo pipefail

VM_TIMEOUT="${VM_TIMEOUT:-45m}"
VM_PROFILE="${VM_PROFILE:-vm}"
REPO="$(cd "$(dirname "$0")/.." && pwd)"
[[ $# -eq 1 ]] || {
  echo "usage: vm.sh '<shell command>'" >&2
  exit 2
}

export AGENTFS_REPO="$REPO"
mkdir -p "$REPO/.vm/runs"
AGENTFS_JOB="$(mktemp -d "$REPO/.vm/runs/run-XXXXXXXX")"
export AGENTFS_JOB
cd "$AGENTFS_JOB"
echo "vm: $AGENTFS_JOB" >&2
printf '%s\n' "$1" >./command
printf '%s\n' "${VM_USER:-dev}" >user
nix build "$REPO#$VM_PROFILE" --out-link "$AGENTFS_JOB/result"

# Keep both disposable images in the new job directory. Without USE_TMPDIR
# the NixOS launcher changes to a second temporary directory before creating them.
USE_TMPDIR=1 TMPDIR="$AGENTFS_JOB" timeout --kill-after=10 "$VM_TIMEOUT" ./result/bin/run-agentfs-vm \
  </dev/null >console.log 2>&1 &
vm=$!
trap 'kill "$vm" 2>/dev/null || true' INT TERM EXIT
(
  # Match changes in host load to the guest's UTC trial log.
  printf 'utc,cpus,load1,load5,load15\n' >&3
  cpus=$(nproc)
  while kill -0 "$vm" 2>/dev/null; do
    now=$(date -u +%FT%TZ)
    read -r one five fifteen _ </proc/loadavg
    printf '%s,%s,%s,%s,%s\n' "$now" "$cpus" "$one" "$five" "$fifteen" >&3
    printf 'vm %s %s ' "$vm" "${now:11:8}"
    if [[ -s output.log ]]; then
      tail -c 240 output.log | tr '\r' '\n' | tail -n 1
    else
      printf 'booting'
    fi
    echo
    sleep 30
  done
) >&2 3>host-load.csv &
heartbeat=$!
code=0
wait "$vm" || code=$?
trap - INT TERM EXIT
kill "$heartbeat" 2>/dev/null || true
wait "$heartbeat" 2>/dev/null || true
[[ ! -e output.log ]] || cat output.log

# Only the ephemeral disks in this invocation's new directory can be removed.
rm -f -- empty0.qcow2 empty1.qcow2
if [[ "$code" != 0 || ! -s exit-code ]]; then
  echo "vm: incomplete (QEMU exit $code), see $AGENTFS_JOB/console.log" >&2
  exit 1
fi
exit "$(cat exit-code)"
