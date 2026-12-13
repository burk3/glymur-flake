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
  ir = cfg.irLibcamera;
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

        It reaches the desktop through WirePlumber, the one process that
        loads libcamera for PipeWire cameras (its libcamera monitor, through
        PipeWire's SPA plugin): services.pipewire.wireplumber.package is
        built against a PipeWire that is built against this libcamera. Only
        those two are rebuilt; pkgs.libcamera and pkgs.pipewire are left
        alone, so nothing else is, and no import-from-derivation is needed.
        The PipeWire daemon and its clients keep nixpkgs' PipeWire; they
        never load libcamera.

        Anything else that should use it (a face login daemon, GStreamer's
        libcamerasrc, the Python bindings) must be given
        `irLibcamera.package` itself, e.g.
        `foo.override { libcamera = config.hardware.asus-zenbook-a16.camera.irLibcamera.package; }`.
        With `camera.tools.enable`, `cam` and `qcam` are this libcamera's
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
        description = ''
          The patched libcamera. WirePlumber's PipeWire is built against it;
          read it from here to build other libcamera users against it.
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
      # WirePlumber finds SPA plugins in the PipeWire it is linked to, and
      # libspa-libcamera is the only thing in a NixOS closure that links
      # libcamera. Not an overlay on libcamera or pipewire: that rebuilds
      # everything above them (GTK, the desktop). Not
      # system.replaceDependencies: that is import-from-derivation.
      services.pipewire.wireplumber.package = pkgs.wireplumber.override {
        pipewire = pkgs.pipewire.override { libcamera = ir.package; };
      };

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
      environment.systemPackages =
        (
          if ir.enable then
            [
              ir.package
              # qcam is a second build of libcamera (with Qt); the same
              # patches on it. A custom irLibcamera.package is not used here.
              (pkgs.callPackage ../pkgs/libcamera-a16 {
                denoise = ir.rgbDenoise;
                libcamera = pkgs.libcamera-qcam;
              })
            ]
          else
            [
              pkgs.libcamera
              pkgs.libcamera-qcam
            ]
        )
        ++ [ pkgs.v4l-utils ];
    })
  ];
}
