{
  description = "NixOS hardware support for the ASUS Zenbook A16 (UX3607OA, Snapdragon X2 Elite / Glymur)";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # FixItFoundry's A16 patch queues and kernel .config (patches are
    # referenced from it, not copied).
    zenbook-a16-linux = {
      url = "github:FixItFoundry/zenbook-a16-linux";
      flake = false;
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      zenbook-a16-linux,
    }:
    let
      inherit (nixpkgs) lib;
      forAllSystems = lib.genAttrs [
        "x86_64-linux"
        "aarch64-linux"
      ];
      aarch64 = nixpkgs.legacyPackages.aarch64-linux;
      # The one unfree package this flake builds itself (packages.furmark).
      aarch64Furmark = import nixpkgs {
        system = "aarch64-linux";
        config.allowUnfreePredicate = pkg: lib.getName pkg == "furmark";
      };

      patchPolicy = import ./kernel/check.nix { inherit lib; };

      # The patch queue for other distributions: patches in order (numbered),
      # series, manifest.json and the licence texts. No Nix needed to use it.
      kernelPatches =
        pkgs: variant:
        let
          series = lib.importJSON (./kernel/variants + "/${variant}.json");
          m = patchPolicy.manifest;
          entries = lib.imap1 (i: name: {
            inherit name;
            n = lib.fixedWidthNumber 4 i;
            src =
              if m.${name} ? input then
                "${zenbook-a16-linux}/${m.${name}.input}"
              else
                ./kernel/patches + "/${m.${name}.file}";
          }) series.patches;
          manifestJson = builtins.toJSON {
            inherit variant;
            inherit (series)
              version
              src
              configFile
              config
              ;
            patches = map (
              e:
              m.${e.name}
              // {
                inherit (e) name;
                file = "${e.n}-${e.name}.patch";
              }
            ) entries;
          };
        in
        pkgs.runCommand "a16-kernel-patches-${variant}"
          {
            passAsFile = [ "manifestJson" ];
            inherit manifestJson;
          }
          (
            ''
              mkdir -p $out/patches $out/LICENSES
              cp ${./LICENSES}/* $out/LICENSES/
              cp ${./kernel/README.md} $out/README.md
              cp "$manifestJsonPath" $out/manifest.json
            ''
            + lib.concatMapStrings (e: ''
              cp ${e.src} $out/patches/${e.n}-${e.name}.patch
              echo ${e.n}-${e.name}.patch >> $out/patches/series
            '') entries
          );

      # A minimal A16 system, for evaluation checks and `packages.kernel`.
      example = lib.nixosSystem {
        modules = [
          self.nixosModules.default
          {
            boot.loader.systemd-boot.enable = true;
            fileSystems."/" = {
              device = "/dev/disk/by-label/nixos";
              fsType = "ext4";
            };
            system.stateVersion = "26.05";
          }
        ];
      };

      # The example with camera.irLibcamera and overlays.libcamera-a16.
      exampleIrLibcameraOverlay = example.extendModules {
        modules = [
          {
            hardware.asus-zenbook-a16.camera.irLibcamera.enable = true;
            nixpkgs.overlays = [ self.overlays.libcamera-a16 ];
          }
        ];
      };
    in
    {
      nixosModules = {
        asus-zenbook-a16 = {
          imports = [ ./modules ];
          _module.args.zenbook-a16-linux = zenbook-a16-linux;
        };
        default = self.nixosModules.asus-zenbook-a16;
        # The A16 test harness (serial/netconsole, heartbeat, boot counting,
        # observability, a16-snap, bench): import next to the hardware
        # module; lab.network.* and lab.zenbook.serialConsole.* are yours.
        lab = ./modules/lab;
        # The observer host side: the a16-obs container (serial owner,
        # heartbeat/netconsole sinks, metrics) and the a16 CLI.
        observer-host = ./modules/observer-host.nix;
      };

      # libcamera-a16 as pkgs.libcamera, so libcamera's dependents are built
      # against it and camera.irLibcamera needs no replaceDependencies (which
      # is import-from-derivation). Apply it to the A16 host's nixpkgs only:
      # it rebuilds PipeWire, WirePlumber, GStreamer plugins and the rest.
      # libcamera = prev.libcamera: the package patches the libcamera it is
      # given; callPackage would hand it this overlay's own result.
      overlays = {
        libcamera-a16 = final: prev: {
          libcamera = final.callPackage ./pkgs/libcamera-a16 { libcamera = prev.libcamera; };
        };
        default = self.overlays.libcamera-a16;
      };

      # The nixpkgs this flake is tested with; pass it as
      # hardware.asus-zenbook-a16.kernel.pkgs to decouple kernel rebuilds
      # from the system's nixpkgs.
      lib.kernelPkgs = aarch64;

      packages = lib.recursiveUpdate (forAllSystems (system: {
        a16-observer = nixpkgs.legacyPackages.${system}.callPackage ./pkgs/a16-observer { };
        a16-bench = nixpkgs.legacyPackages.${system}.callPackage ./pkgs/a16-bench { };
        # Advisory leases for agents sharing the laptop, a builder and a
        # kernel checkout (LAB_LEASE_RESOURCES or leaseResources names them).
        lab-lease = nixpkgs.legacyPackages.${system}.callPackage ./pkgs/lab-lease { };
        a16 = self.packages.${system}.a16-observer;
        a16-panel = nixpkgs.legacyPackages.${system}.callPackage ./pkgs/a16-panel { };
      })) {
      aarch64-linux = {
        kernel = example.config.boot.kernelPackages.kernel;
        hexagon-fastrpc = aarch64.callPackage ./pkgs/hexagon-fastrpc { };
        hexagon-dsp-libs = aarch64.callPackage ./pkgs/hexagon-dsp-libs { };
        a16-ir-bridge = aarch64.callPackage ./pkgs/a16-ir-bridge { };
        # libcamera with HM1092 IR auto exposure (mono software ISP, sensor
        # helper, tuning); hardware.asus-zenbook-a16.camera.irLibcamera.
        libcamera-a16 = aarch64.callPackage ./pkgs/libcamera-a16 { };
        llama-cpp-hexagon = aarch64.callPackage ./pkgs/llama-cpp-hexagon { };
        # GPU stress test with its arm64 unpack fixed; unfree, allowed for
        # this package only.
        furmark = aarch64Furmark.callPackage ./pkgs/furmark { };
      };

      # Architecture-independent: the queue as files (default variant).
      x86_64-linux.kernel-patches = kernelPatches nixpkgs.legacyPackages.x86_64-linux example.config.hardware.asus-zenbook-a16.kernel.variant;
      };

      nixosConfigurations.example = example;

      # Evaluation only: instantiates the example system (no kernel build);
      # on x86_64-linux also the model server's VM test.
      checks = forAllSystems (system: {
        # kernel/check.nix: manifest complete, NOT-FOR-UPSTREAM marks, no
        # sign-off added on someone's behalf.
        patch-manifest =
          if patchPolicy.errors == [ ] then
            nixpkgs.legacyPackages.${system}.writeText "patch-manifest" (builtins.toJSON patchPolicy.summary)
          else
            throw ("patch policy:\n" + lib.concatLines patchPolicy.errors);
        example-eval = nixpkgs.legacyPackages.${system}.writeText "example-toplevel" (
          builtins.unsafeDiscardStringContext example.config.system.build.toplevel.drvPath
        );
        # With the overlay, irLibcamera adds no replaceDependencies (no IFD)
        # and no warnings.
        ir-libcamera-overlay-eval =
          let
            c = exampleIrLibcameraOverlay.config;
          in
          if c.system.replaceDependencies.replacements == [ ] && c.warnings == example.config.warnings then
            nixpkgs.legacyPackages.${system}.writeText "ir-libcamera-overlay-toplevel" (
              builtins.unsafeDiscardStringContext c.system.build.toplevel.drvPath
            )
          else
            throw "overlays.libcamera-a16: camera.irLibcamera still adds replaceDependencies or warns";
      } // lib.optionalAttrs (system == "x86_64-linux") {
        # The router, sandbox and OpenAI API with nixpkgs' CPU llama-cpp and
        # a tiny model (no NPU, no large download).
        inference = nixpkgs.legacyPackages.${system}.callPackage ./tests/inference.nix { };
      });

      formatter = forAllSystems (system: nixpkgs.legacyPackages.${system}.nixfmt-tree);
    };
}
