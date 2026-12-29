#!/usr/bin/env bash
# Exercise the documented user service inside the disposable NixOS machine.
set -euo pipefail
[[ $PWD == /repo && $EUID == 0 && -f /job/command && -b /dev/disk/by-id/virtio-agentfs-xfs ]] || exit 2
home=/home/dev
runtime=/run/user/1000
unit=agentfs-files@demo.service
binary="$home/.local/bin/agentfs-files"
socket="$runtime/agentfs-files-demo/files.sock"
as_dev() {
  runuser -u dev -- env HOME="$home" XDG_RUNTIME_DIR="$runtime" "$@"
}
ctl() {
  as_dev systemctl --user "$@"
}
request() {
  as_dev "$binary" --socket "$socket" "$@"
}
wait_ready() {
  for _ in {1..150}; do
    if [[ -S "$socket" ]] && request list . >/dev/null 2>&1; then
      return
    fi
    sleep 0.1
  done
  ctl status "$unit" || true
  journalctl --no-pager -n 30 "_SYSTEMD_USER_UNIT=$unit"
  return 1
}
as_dev mkdir -p "$home"/{.local/bin,.config/systemd/user,.local/share/agentfs/views/demo}
as_dev install -m 755 zig-out/bin/agentfs-files "$binary"
as_dev install -m 644 fileapi/agentfs-files@.service "$home/.config/systemd/user/"
systemctl start user@1000.service
ctl daemon-reload
ctl enable --now "$unit"
wait_ready
echo "Started private socket for demo"
revision() {
  python3 -c 'import json,sys; print(json.load(sys.stdin)["revision"])'
}
base="$(printf 'first' | request create note | revision)"
saved="$(printf 'before restart' | request replace note --revision "$base" | revision)"
[[ -n "$saved" && "$base" != "$saved" ]]
old="$(ctl show --property=MainPID --value "$unit")"
[[ "$old" -gt 1 ]]
ctl kill --kill-whom=main --signal=SIGKILL "$unit"
wait_ready
new="$(ctl show --property=MainPID --value "$unit")"
[[ "$new" -gt 1 && "$new" != "$old" ]]
[[ "$(request read note --revision "$saved")" == "before restart" ]]
# The caller lost a reply and retried after the service came back.
if response="$(printf 'retry' | request replace note --revision "$base" 2>&1)"; then
  echo 'Applied an obsolete revision after restart' >&2
  exit 1
fi
[[ "$response" == *"412 Precondition Failed"* && "$response" == *"stale_revision"* ]]
printf 'after restart' | request replace note --revision "$saved"
[[ "$(request read note)" == "after restart" ]]
echo "Recovered note, rejected an obsolete revision and accepted a fresh one ($old -> $new)"
ctl stop "$unit"
[[ ! -e "$socket" ]]
echo "Socket removed on stop"

# A managed instance may start after a reboot before its bind mount exists.
unit=agentfs-files@managed.service
socket="$runtime/agentfs-files-managed/files.sock"
view="$home/.local/share/agentfs/views/managed"
drop="$home/.config/systemd/user/$unit.d"
as_dev mkdir -p "$drop" "$view"
as_dev install -m 644 fileapi/managed.conf "$drop/"
ctl daemon-reload
ctl start "$unit"
if ctl is-active --quiet "$unit" || [[ -e "$socket" ]]; then
  echo "Started a managed instance on a bare directory" >&2
  exit 1
fi
for disk in /store /xfs; do
  store="$disk/managed"
  export AGENTFS_SOCKET="/run/agentfs-${disk#/}.sock"
  mkdir "$store"
  zig-out/bin/agentfs serve --store "$store" --socket "$AGENTFS_SOCKET" &
  daemon=$!
  trap 'kill "$daemon" 2>/dev/null || true' EXIT
  for _ in {1..100}; do
    if [[ -S "$AGENTFS_SOCKET" ]]; then break; fi
    sleep 0.05
  done
  zig-out/bin/agentfs create demo --uid "$(id -u dev)" --gid "$(id -g dev)" --build target
  views="$store/workspaces/demo/views"
  mount --bind "$views/main" "$view"
  ctl start "$unit"
  wait_ready
  printf '%s' "$disk" | request create note
  [[ "$(cat "$views/main/note")" == "$disk" ]]
  ctl stop "$unit"
  umount "$view"
  [[ ! -e "$view/note" ]]
  zig-out/bin/agentfs checkpoint demo main
  zig-out/bin/agentfs restore demo main@1 saved
  [[ "$(cat "$views/saved/note")" == "$disk" ]]
  kill "$daemon"
  wait "$daemon"
  trap - EXIT
  echo "Restored the file service edit on $disk"
done
