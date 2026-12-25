{
  description = "AgentFS dev shell and test VM";

  inputs.nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

  outputs =
    { nixpkgs, ... }:
    let
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];
      forAll = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});

      # agentdoc ships as one JavaScript file without dependencies
      agentdoc =
        pkgs:
        pkgs.stdenvNoCC.mkDerivation rec {
          pname = "agentdoc";
          version = "0.3.1";
          src = pkgs.fetchurl {
            url = "https://registry.npmjs.org/@stanfish06/agentdoc/-/agentdoc-${version}.tgz";
            hash = "sha256-VHgX01AeLZj7JdCr10xtHDxptDaX8I2TZcnCMRC0zTg=";
          };
          nativeBuildInputs = [ pkgs.makeWrapper ];
          installPhase = ''
            mkdir -p $out/lib $out/bin
            cp dist/cli.js package.json $out/lib/
            makeWrapper ${pkgs.nodejs}/bin/node $out/bin/agentdoc --add-flags $out/lib/cli.js
          '';
        };

      # Tools the benchmark calls; the dev shell and the test VM share this list
      benchTools =
        pkgs: with pkgs; [
          btrfs-progs
          cargo
          coreutils
          fio
          gcc
          gitMinimal
          gnumake
          nodejs
          pnpm
          python313
          rustc
          sqlite
          util-linux
          uv
          zig
        ];

      benchEnv = pkgs: {
        UV_PYTHON = "${pkgs.python313}/bin/python3.13";
        UV_PYTHON_DOWNLOADS = "never";
        # pyarrow wheels link against the C++ runtime
        LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [
          pkgs.stdenv.cc.cc.lib
          pkgs.zlib
        ];
      };
    in
    {
      devShells = forAll (pkgs: {
        default = pkgs.mkShell {
          packages =
            benchTools pkgs
            ++ (with pkgs; [
              (agentdoc pkgs)
              curl
              git
              lefthook
              nixfmt
              ruff
              shellcheck
              shfmt
              ty
            ]);
          env = benchEnv pkgs;
        };
      });

      # Throwaway VM with a btrfs disk: runs the checks without root on the host
      packages = forAll (pkgs: {
        vm =
          (nixpkgs.lib.nixosSystem {
            modules = [
              "${nixpkgs}/nixos/modules/virtualisation/qemu-vm.nix"
              (import ./nix/vm.nix {
                tools = benchTools pkgs;
                env = benchEnv pkgs;
              })
              { nixpkgs.pkgs = pkgs; }
            ];
          }).config.system.build.vm;
      });

      formatter = forAll (pkgs: pkgs.nixfmt);
    };
}
