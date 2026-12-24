{
  config,
  lib,
  modulesPath,
  ...
}:
let
  cfg = config.testMachine;
in
{
  imports = [
    "${modulesPath}/profiles/minimal.nix"
    "${modulesPath}/profiles/qemu-guest.nix"
  ];

  options.testMachine = {
    hostName = lib.mkOption {
      type = lib.types.strMatching "[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?";
      default = "test-machine";
      description = "Lowercase letters, digits and hyphens.";
    };
    diskDevice = lib.mkOption {
      type = lib.types.str;
      default = "/dev/vda";
      description = "Install target disk.";
    };
  };

  config = {
    networking.hostName = cfg.hostName;
    system.stateVersion = "26.05";
    boot.loader.systemd-boot.enable = true;
    boot.loader.efi.canTouchEfiVariables = true;
    disko.devices.disk.main = {
      type = "disk";
      device = cfg.diskDevice;
      content = {
        type = "gpt";
        partitions = {
          ESP = {
            size = "512M";
            type = "EF00";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [ "umask=0077" ];
            };
          };
          root = {
            size = "100%";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/";
            };
          };
        };
      };
    };
  };
}
