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
printf 'before restart' | request create note
old="$(ctl show --property=MainPID --value "$unit")"
[[ "$old" -gt 1 ]]
ctl kill --kill-whom=main --signal=SIGKILL "$unit"
wait_ready
new="$(ctl show --property=MainPID --value "$unit")"
[[ "$new" -gt 1 && "$new" != "$old" ]]
[[ "$(request read note)" == "before restart" ]]
echo "Recovered note after restart ($old -> $new)"
ctl stop "$unit"
[[ ! -e "$socket" ]]
echo "Socket removed on stop"
