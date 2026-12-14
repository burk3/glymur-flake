{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.asus-zenbook-a16.cpuIdle;

  # One CPU of each cluster. A cluster powers down only when all six of its
  # CPUs are in state1, so this keeps all three up.
  setState1 = pkgs.writeShellScript "a16-cluster-idle" ''
    set -eu
    for cpu in 0 6 12; do
      f=/sys/devices/system/cpu/cpu$cpu/cpuidle/state1/disable
      echo "$1" > "$f"
      [ "$(${pkgs.coreutils}/bin/cat "$f")" = "$1" ]
    done
  '';
in
{
  options.hardware.asus-zenbook-a16.cpuIdle.keepClustersPowered = lib.mkOption {
    type = lib.types.bool;
    default = false;
    description = ''
      Keep the CPU clusters from powering down while the laptop is awake,
      by disabling the deepest idle state on CPUs 0, 6 and 12. A
      workaround for silent resets when a cluster powers down (bead
      snapx2ee-bringup-dvwn). Costs about 0.3 W at idle. The state is
      enabled again for system suspend, so that suspend power stays the
      same.
    '';
  };

  config = lib.mkIf cfg.keepClustersPowered {
    systemd.services.a16-keep-clusters-powered = {
      description = "Keep CPU clusters from powering down while awake";
      wantedBy = [ "sysinit.target" ];
      before = [ "sysinit.target" ];
      unitConfig.DefaultDependencies = false;
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        ExecStart = "${setState1} 1";
        ExecStop = "${setState1} 0";
      };
    };

    environment.etc."systemd/system-sleep/a16-cluster-idle".source =
      pkgs.writeShellScript "a16-cluster-idle-sleep" ''
        case "$1" in
          pre) exec ${setState1} 0 ;;
          post) exec ${setState1} 1 ;;
        esac
      '';
  };
}
