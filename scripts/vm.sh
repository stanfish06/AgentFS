#!/usr/bin/env bash
# Run one shell command from the repo in the test VM, as an ordinary user.
# VM_USER=root scripts/vm.sh '...' runs it as root.
# Prints the command's output at the end and exits with its code.
# .vm/output.log has the output while it runs, .vm/console.log the boot messages.
set -euo pipefail

VM_TIMEOUT="${VM_TIMEOUT:-45m}" # the VM is stopped after this long, in case a test hangs

REPO="$(cd "$(dirname "$0")/.." && pwd)"
[[ $# -eq 1 ]] || {
  echo "usage: vm.sh '<shell command>'" >&2
  exit 2
}

export AGENTFS_REPO="$REPO"
mkdir -p "$REPO/.vm"
rm -f "$REPO/.vm/exit-code" "$REPO/.vm/output.log"
printf '%s\n' "$1" >"$REPO/.vm/command"
printf '%s\n' "${VM_USER:-dev}" >"$REPO/.vm/user"

nix build "$REPO#vm" --out-link "$REPO/.vm/result"
cd "$REPO/.vm" # disk images are created in the working directory
timeout --kill-after=10 "$VM_TIMEOUT" "$REPO/.vm/result/bin/run-agentfs-vm" \
  </dev/null >"$REPO/.vm/console.log" 2>&1 || true
rm -f "$REPO"/.vm/empty*.qcow2
[[ ! -e "$REPO/.vm/output.log" ]] || cat "$REPO/.vm/output.log"

[[ -s "$REPO/.vm/exit-code" ]] || {
  echo "vm: stopped before the command finished, see .vm/console.log" >&2
  exit 1
}
exit "$(cat "$REPO/.vm/exit-code")"
