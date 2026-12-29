# Test VM: boots, formats its two test disks, runs one command from the
# shared repo and powers off. scripts/vm.sh starts it.
{
  tools,
  env,
  clients,
}:
{
  config,
  lib,
  pkgs,
  ...
}:
{
  system.stateVersion = lib.trivial.release;
  networking.hostName = "agentfs";
  boot.kernelPackages = pkgs.linuxPackages_6_18;
  boot.supportedFilesystems = [
    "btrfs"
    "xfs"
  ];
  boot.kernelParams = [
    "quiet"
    "systemd.show_status=false"
  ];
  boot.kernelModules = lib.optionals clients [
    "fuse"
    "vhost_vsock"
  ];
  documentation.enable = false;

  virtualisation = {
    graphics = false;
    cores = 8;
    memorySize = if clients then 12288 else 8192; # MiB
    qemu.options = lib.optionals clients [ "-cpu host" ];
    diskImage = null; # root file system in memory, nothing kept between runs
    emptyDiskImages =
      map
        (fs: {
          size = 24576; # MiB per filesystem
          driveConfig.deviceExtraOpts.serial = "agentfs-${fs}";
        })
        [
          "btrfs"
          "xfs"
        ];
    sharedDirectories.repo = {
      source = "$AGENTFS_REPO"; # expanded by the start script
      target = "/repo";
      writable = true;
    };
    sharedDirectories.job = {
      source = "$AGENTFS_JOB";
      target = "/job";
      writable = true;
    };
  };

  # Same uid as the usual first user, so files written to /repo stay owned by it
  users.users.dev = {
    isNormalUser = true;
    uid = 1000;
    extraGroups = [ "wheel" ];
  };
  security.sudo.wheelNeedsPassword = false; # lets a run test scripts/volume.sh

  systemd.services.agentfs-run = {
    wantedBy = [ "multi-user.target" ];
    after = [ "multi-user.target" ];
    path = tools ++ [
      pkgs.bash
      pkgs.gawk
      pkgs.getent
      pkgs.kmod
      pkgs.systemd
      "/run/wrappers" # sudo
    ];
    environment = env // {
      HOME = "/root";
    };
    serviceConfig = {
      Type = "oneshot";
      StandardOutput = "journal+console";
      StandardError = "journal+console";
      TimeoutStartSec = "infinity";
    };
    script = ''
      # Power off however the run ends, so a failure cannot leave the VM up
      trap 'sync; systemctl poweroff --no-block' EXIT
      code=0
      bash /repo/scripts/vm-guest.sh || code=$?
      echo "$code" > /job/exit-code
    '';
  };
}
