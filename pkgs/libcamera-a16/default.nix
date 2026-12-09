{
  lib,
  # The RGB webcam's noise reduction: false drops the OV02C10 tuning file's
  # Denoise section (0018), so the GPU noise reduction pass stays off.
  denoise ? true,
  libcamera,
  fetchFromGitLab,
}:

# libcamera 0.8.0 with what the A16's HM1092 IR camera needs for
# auto-exposed frames from the simple pipeline's software ISP, or raw ones:
#
#   0001-0005  monochrome (R8/R10/R12/R16, CSI-2 packed R10/R12) support in
#              the software ISP, CPU and GPU: Alain Cousinié's v8 1-5/6
#              (patchwork.libcamera.org series 6396, 2026-11-29, under
#              review; 6/6 is a test-only patch and not taken)
#   0006       an HM1092 camera sensor helper (gain codes, black level)
#   0007       HM1092 static properties (test patterns)
#   0008       an HM1092 tuning file for the software ISP (AGC constraints)
#   0009       manual exposure and gain on raw-only streams
#   0010       a closed-loop AGC simulation test for the HM1092
#   0011       inaccessible flash sub-devices (the IR emitter, root only)
#              no longer hide the cameras on their media device
#   0012       the simple pipeline sets up its links without trusting the
#              link flags cached at enumeration, which go stale when
#              another process (the other camera on the shared CSID)
#              changes them
#   0013       the simple pipeline counts monochrome formats as raw, so a
#              raw R10_CSI2P stream reaches the application unprocessed
#              instead of becoming the software ISP's XRGB8888
#   0014       an OV02C10 tuning file for the software ISP (the RGB webcam:
#              black level, AWB, lens shading, colour correction), measured
#              with a ColorChecker on the A16's module
#   0015       an OV02C10 camera sensor helper (gain = code / 16, black
#              level), so its AGC is AgcMeanLuminance with real gains
#   0016       a noise reduction pass in the GPU debayer (denoise.frag:
#              edge-preserving luma and chroma filters in YCbCr, strengths
#              in multiples of a per-pixel noise model); off unless an IPA
#              enables it, never for monochrome input or on the CPU
#   0017       a soft ISP Denoise algorithm: the sensor noise model and
#              strengths from the tuning file, scaled to the analogue gain
#              (needs a camera sensor helper)
#   0018       a Denoise section in the OV02C10 tuning file (noise model
#              from the same module's dark and flat frames); left out with
#              denoise = false (camera.irLibcamera.rgbDenoise)
#
# 0006-0018 were written with AI assistance. libcamera's AI policy does not
# accept such contributions, so they are carried here only.
#
# The build runs libcamera's "ipa" test suite (0006 and 0010 add to it).
let
  version = "0.8.0";
in
if lib.versionOlder version libcamera.version then
  throw "libcamera-a16: the patches are for libcamera ${version}, nixpkgs has ${libcamera.version}; rebase them"
else
  libcamera.overrideAttrs (old: {
    inherit version;

    # The same source as nixpkgs' libcamera 0.8.0, also when the nixpkgs
    # used still has an older libcamera.
    src = fetchFromGitLab {
      domain = "gitlab.freedesktop.org";
      owner = "camera";
      repo = "libcamera";
      tag = "v${version}";
      hash = "sha256-HPQZEzxH1QqmNpMVvKeYl2o7rxfNNP+npCyzYHYyFP8=";
    };

    patches =
      (old.patches or [ ])
      ++ lib.filter (p: denoise || p != ./patches/0018-ipa-softisp-ov02c10-Enable-noise-reduction.patch) (
        lib.filesystem.listFilesRecursive ./patches
      );

    mesonFlags = (lib.filter (f: !lib.hasPrefix "-Dtest=" f) old.mesonFlags) ++ [
      (lib.mesonBool "test" true)
    ];

    doCheck = true;
    mesonCheckFlags = [
      "--suite"
      "ipa"
    ];

    # Marks the patched libcamera (survives .override and .overrideAttrs):
    # modules/camera.nix skips replaceDependencies when pkgs.libcamera has
    # it, i.e. when overlays.libcamera-a16 is applied.
    passthru = (old.passthru or { }) // {
      a16 = {
        inherit denoise;
      };
    };
  })
