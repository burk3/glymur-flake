{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.hardware.asus-zenbook-a16.irEmitter;
  dir = ../dts;
  stages = {
    probe = {
      file = dir + "/ir-emitter-probe.dts";
      led = null;
      torchMicroamp = 50000;
    };
    first-light = {
      file = dir + "/ir-emitter.dts";
      led = "ir:flash";
      torchMicroamp = 100000;
    };
    target = {
      file = dir + "/ir-emitter-target.dts";
      led = "ir:flash";
      torchMicroamp = 200000;
    };
  };
  stage = if cfg.stage == null then null else stages.${cfg.stage};
  # The first-light LED node plus flash-leds on the HM1092 (same currents).
  # It #includes ir-emitter.dts, so it is taken from a copy of the whole
  # directory, not copied on its own.
  v4l2FlashFile = "${dir}/ir-emitter-v4l2-flash.dts";
  kernelConfig = config.boot.kernelPackages.kernel.config;
  # The flash sub-device is named after the LED class device.
  flashRules = pkgs.writeTextDir "lib/udev/rules.d/72-a16-ir-flash.rules" ''
    # The IR emitter's V4L2 flash sub-device: root only. 70-uaccess.rules
    # tags every video4linux node for the seat user; drop the tag before
    # 73-seat-late.rules turns it into an ACL, so torch on/off (no hardware
    # timer in torch mode) stays with the privileged face-login code.
    SUBSYSTEM=="video4linux", KERNEL=="v4l-subdev*", ATTR{name}=="ir:flash", GROUP="root", MODE="0600", TAG-="uaccess"
  '';
in
{
  options.hardware.asus-zenbook-a16.irEmitter = {
    stage = lib.mkOption {
      type = lib.types.nullOr (lib.types.enum (lib.attrNames stages));
      default = null;
      description = ''
        Which approved IR emitter overlay to apply: `probe` (stage 1, one
        LED per channel), `first-light` (stage 2) or `target` (stage 3).
        null leaves the flash module disabled, as in the base DT.
      '';
    };

    led = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      readOnly = true;
      default = if stage == null then null else stage.led;
      description = "/sys/class/leds name of the ganged IR LED (null: none, or the probe stage's per-channel LEDs).";
    };

    v4l2Flash = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Also describe the emitter as the HM1092's flash LED (`flash-leds`),
        so it appears in the CAMSS media graph as a V4L2 flash sub-device
        ("ir:flash", ancillary link from the sensor) that userspace can
        find from the IR camera and drive with the V4L2 flash controls.
        Same LED node and currents as stage `first-light`, which it
        requires. /sys/class/leds/ir:flash keeps working while nobody holds
        the sub-device open. The sub-device node is made root-only.
      '';
    };

    torchMaxMicroamp = lib.mkOption {
      type = lib.types.nullOr lib.types.int;
      readOnly = true;
      default = if stage == null then null else stage.torchMicroamp;
      description = "Torch current at max_brightness (the overlay's led-max-microamp).";
    };
  };

  config = lib.mkIf (cfg.stage != null) {
    assertions = [
      {
        assertion = cfg.v4l2Flash -> cfg.stage == "first-light";
        message = "hardware.asus-zenbook-a16.irEmitter.v4l2Flash carries the first-light LED node; set irEmitter.stage = \"first-light\".";
      }
      {
        # Without it leds-qcom-flash registers no flash sub-device, the
        # HM1092 waits for it forever and neither camera comes up.
        assertion =
          cfg.v4l2Flash
          -> (kernelConfig.isEnabled "V4L2_FLASH_LED_CLASS" && kernelConfig.isEnabled "LEDS_QCOM_FLASH");
        message = "hardware.asus-zenbook-a16.irEmitter.v4l2Flash needs CONFIG_V4L2_FLASH_LED_CLASS and CONFIG_LEDS_QCOM_FLASH.";
      }
    ];

    hardware.deviceTree.overlays = [
      (
        if cfg.v4l2Flash then
          {
            name = "ir-emitter-v4l2-flash";
            dtsFile = v4l2FlashFile;
          }
        else
          {
            name = "ir-emitter-${cfg.stage}";
            dtsFile = stage.file;
          }
      )
    ];

    services.udev.packages = lib.mkIf cfg.v4l2Flash [ flashRules ];
  };
}
