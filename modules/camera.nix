{
  config,
  lib,
  pkgs,
  ...
}:

# The cameras: the RGB webcam (OV02C10) and the IR sensor (HM1092) on CAMSS.
# Kernel drivers and DT come with the kernel and board. The RGB webcam needs
# no configuration beyond dma-buf access (below): libcamera's simple pipeline
# (with the software ISP) drives it and WirePlumber's libcamera monitor
# publishes it as a PipeWire camera, which the camera portal hands to apps
# (GNOME Snapshot, browsers with PipeWire camera support). The IR sensor is
# for face login: through libcamera (irLibcamera below) or the older
# a16-ir-bridge for howdy (howdy.nix).
let
  cfg = config.hardware.asus-zenbook-a16.camera;
in
{
  options.hardware.asus-zenbook-a16.camera = {
    irLibcamera = {
      enable = lib.mkEnableOption ''
        libcamera with auto exposure for the HM1092 IR camera: monochrome
        support in the software ISP (8-bit grey frames, as RGB with equal
        channels), an HM1092 sensor helper and tuning file for its AGC,
        manual exposure/gain on raw streams, and a calibrated tuning file for
        the OV02C10 RGB webcam (pkgs/libcamera-a16). It replaces
        libcamera in the whole system closure (system.replaceDependencies),
        so PipeWire, GStreamer and the Python bindings get it without
        rebuilding them
      '';

      rgbDenoise = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          GPU noise reduction for the OV02C10 RGB webcam: an edge-preserving
          luma and chroma filter pass in the software ISP, its strength
          following a noise model of the sensor at the current analogue
          gain (the tuning file's Denoise section). Only the GPU software
          ISP; the IR camera's monochrome path is unchanged. Sets the default
          `package`; a custom `package` must set it itself (libcamera-a16's
          `denoise` argument).
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        default = pkgs.callPackage ../pkgs/libcamera-a16 { denoise = cfg.irLibcamera.rgbDenoise; };
        defaultText = lib.literalExpression ''
          pkgs.callPackage ../pkgs/libcamera-a16 {
            denoise = config.hardware.asus-zenbook-a16.camera.irLibcamera.rgbDenoise;
          }
        '';
        description = "The patched libcamera; its name must have the length of pkgs.libcamera's.";
      };

      hideFromPipeWire = lib.mkOption {
        type = lib.types.bool;
        default = true;
        description = ''
          Keep WirePlumber from publishing the IR camera. With the
          monochrome software ISP libcamera offers it as a camera, and
          PipeWire would hand apps a grey, unlit image. It also shares the
          one CSID with the RGB webcam, so an app holding it blocks face
          login. Face login uses libcamera (or the raw CAMSS path) directly
          and is unaffected.
        '';
      };
    };

    tools.enable = lib.mkEnableOption ''
      camera debugging tools: libcamera's `cam` (`cam -l`, captures without
      a desktop) and `qcam`, and v4l-utils (`v4l2-ctl`, `media-ctl` for the
      raw CAMSS media graph)
    '';
  };

  config = lib.mkMerge [
    {
      # The software ISP allocates its output buffers from a dma-buf
      # provider (a DMA heap, else /dev/udmabuf); without one libcamera
      # disables debayering and the webcam offers only raw Bayer, which
      # PipeWire cannot map, so its node has no formats and apps see no
      # camera. The DMA heaps are root-only and udmabuf is root:kvm, with
      # an ACL for the user of the active seat session. WirePlumber
      # re-enumerates cameras the moment the seat turns active, before
      # logind has added that ACL, so the ACL alone loses the race on
      # every login. Give the video group udmabuf outright.
      services.udev.extraRules = ''
        SUBSYSTEM=="misc", KERNEL=="udmabuf", GROUP="video", MODE="0660"
      '';
    }
    (lib.mkIf cfg.irLibcamera.enable {
      system.replaceDependencies.replacements = [
        {
          oldDependency = pkgs.libcamera;
          newDependency = cfg.irLibcamera.package;
        }
      ];

      # The libcamera camera ID of the HM1092 is its DT path. A disabled
      # device gets no PipeWire nodes; WirePlumber's libcamera never
      # acquires it.
      services.pipewire.wireplumber.extraConfig."50-a16-hide-ir-camera" =
        lib.mkIf cfg.irLibcamera.hideFromPipeWire
          {
            "monitor.libcamera.rules" = [
              {
                matches = [ { "api.libcamera.path" = "/base/soc@0/cci@ac15000/i2c-bus@0/camera@24"; } ];
                actions.update-props."device.disabled" = true;
              }
            ];
          };
    })
    (lib.mkIf cfg.tools.enable {
      environment.systemPackages = [
        pkgs.libcamera
        pkgs.libcamera-qcam
        pkgs.v4l-utils
      ];
    })
  ];
}
