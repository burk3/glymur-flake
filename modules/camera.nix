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
  # pkgs.libcamera is already libcamera-a16 (overlays.libcamera-a16 applied
  # to this system's nixpkgs). Reads only pkgs, which comes from nixpkgs.*;
  # nothing in this module may feed back into those options.
  overlaid = pkgs.libcamera ? a16;
in
{
  options.hardware.asus-zenbook-a16.camera = {
    irLibcamera = {
      enable = lib.mkEnableOption ''
        libcamera with auto exposure for the HM1092 IR camera: monochrome
        support in the software ISP (8-bit grey frames, as RGB with equal
        channels), an HM1092 sensor helper and tuning file for its AGC,
        manual exposure/gain on raw streams, and a calibrated tuning file for
        the OV02C10 RGB webcam (pkgs/libcamera-a16).

        Two ways to get it into the system. Without the overlay it replaces
        libcamera in the whole system closure (system.replaceDependencies),
        so PipeWire, GStreamer and the Python bindings get it without
        rebuilding them; that works out each path's references with
        import-from-derivation (IFD), so it fails to evaluate where IFD is
        off (Hydra, allow-import-from-derivation = false). With
        glymur-flake's overlays.libcamera-a16 in this host's
        nixpkgs.overlays, pkgs.libcamera is already the patched one and no
        replacement is added: no IFD, but libcamera's dependents (PipeWire,
        WirePlumber, GStreamer plugins, ...) are rebuilt on aarch64 after
        every nixpkgs bump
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
          `package` on the replaceDependencies path only; a custom `package`
          must set it itself (libcamera-a16's `denoise` argument). With
          overlays.libcamera-a16 the overlay decides (on by default; turn it
          off with `libcamera = prev.libcamera.override { denoise = false; }`
          in an overlay after it) and this option has no effect.
        '';
      };

      package = lib.mkOption {
        type = lib.types.package;
        default =
          if overlaid then
            pkgs.libcamera
          else
            pkgs.callPackage ../pkgs/libcamera-a16 { denoise = cfg.irLibcamera.rgbDenoise; };
        defaultText = lib.literalExpression ''
          if pkgs.libcamera ? a16 then
            pkgs.libcamera # overlays.libcamera-a16
          else
            pkgs.callPackage ../pkgs/libcamera-a16 {
              denoise = config.hardware.asus-zenbook-a16.camera.irLibcamera.rgbDenoise;
            }
        '';
        description = ''
          The patched libcamera. Without overlays.libcamera-a16 it replaces
          pkgs.libcamera in the closure, and its name must have the length of
          pkgs.libcamera's. With the overlay it is pkgs.libcamera, and setting
          it to something else has no effect (a warning says so).
        '';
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
      # With overlays.libcamera-a16 the patched libcamera is already in the
      # closure; replaceDependencies would need IFD for nothing.
      system.replaceDependencies.replacements = lib.mkIf (!overlaid) [
        {
          oldDependency = pkgs.libcamera;
          newDependency = cfg.irLibcamera.package;
        }
      ];

      warnings =
        lib.optional (overlaid && cfg.irLibcamera.package.outPath != pkgs.libcamera.outPath) ''
          hardware.asus-zenbook-a16.camera.irLibcamera.package differs from
          pkgs.libcamera, but overlays.libcamera-a16 is applied, so the system
          uses pkgs.libcamera. Change libcamera in an overlay instead.
        ''
        ++ lib.optional (overlaid && !cfg.irLibcamera.rgbDenoise && pkgs.libcamera.a16.denoise) ''
          hardware.asus-zenbook-a16.camera.irLibcamera.rgbDenoise = false has
          no effect with overlays.libcamera-a16; override the overlay's
          libcamera with { denoise = false; } instead.
        '';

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
