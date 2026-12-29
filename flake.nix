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

      # agentdoc runs TLC from vendor/tla and checks claim fences with its Lean binary.
      agentdoc =
        pkgs:
        let
          arch = if pkgs.stdenv.hostPlatform.isAarch64 then "arm64" else "x64";
          checker = "agentdoc-linux-${arch}";
          hashes = {
            x64 = "sha256-koxG/rY+3NXJiPseexZ7NISkSTPtKrxnYlVMg3auFeE=";
            arm64 = "sha256-UEeAHAQbj0Z1iHURq0jBEoO3HU5YZVm+52/7G8XG17E=";
          };
        in
        pkgs.stdenvNoCC.mkDerivation rec {
          pname = "agentdoc";
          version = "0.4.0";
          src = pkgs.fetchurl {
            url = "https://registry.npmjs.org/@stanfish06/agentdoc/-/agentdoc-${version}.tgz";
            hash = "sha256-9CjyGCtIuLoVHLkiFfN/rXYJvdKAa6aY7Oe3qggwH0E=";
          };
          nativeChecker = pkgs.fetchurl {
            url = "https://registry.npmjs.org/@stanfish06/${checker}/-/${checker}-${version}.tgz";
            hash = hashes.${arch};
          };
          nativeBuildInputs = [
            pkgs.makeWrapper
            pkgs.autoPatchelfHook
          ];
          installPhase = ''
            mkdir -p $out/lib $out/bin $out/libexec
            cp -r dist vendor package.json $out/lib/
            tar -xf "$nativeChecker" --strip-components=1 -C $out/libexec package/agentdoc-check
            makeWrapper ${pkgs.nodejs}/bin/node $out/bin/agentdoc \
              --set AGENTDOC_LEAN_EXE $out/libexec/agentdoc-check \
              --prefix PATH : ${pkgs.lib.makeBinPath [ pkgs.jre_headless ]} \
              --add-flags $out/lib/dist/cli.js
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
          xfsprogs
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
              ccache
              clang-tools
              curl
              git
              go
              lefthook
              nixfmt
              ruff
              shellcheck
              shfmt
              ty
            ]);
          env = benchEnv pkgs // {
            VIEWFS_STATIC_LIBS = "${pkgs.glibc.static}/lib";
          };
        };
      });

      # Only the multi-client test needs nested KVM and guest runtimes.
      packages = forAll (
        pkgs:
        let
          guestTools = with pkgs; [
            bash
            coreutils
            gitMinimal
            gnumake
            python313
            util-linux
          ];
          guestFiles = pkgs.closureInfo { rootPaths = guestTools; };
          mkVm =
            clients:
            (nixpkgs.lib.nixosSystem {
              modules = [
                "${nixpkgs}/nixos/modules/virtualisation/qemu-vm.nix"
                (import ./nix/vm.nix {
                  inherit clients;
                  tools =
                    benchTools pkgs
                    ++ [ pkgs.lvm2 ]
                    ++ pkgs.lib.optionals clients (
                      with pkgs;
                      [
                        containerd
                        e2fsprogs
                        firecracker
                        kata-runtime
                        iproute2
                      ]
                    );
                  env =
                    benchEnv pkgs
                    // pkgs.lib.optionalAttrs clients {
                      AGENTFS_GUEST_CLOSURE = "${guestFiles}/store-paths";
                      AGENTFS_GUEST_PATH = pkgs.lib.makeBinPath guestTools;
                      KATA_ASSETS = "${pkgs.kata-runtime.kata-images}/share/kata-containers";
                      KATA_CONFIG = "${pkgs.kata-runtime}/share/defaults/kata-containers/configuration-qemu.toml";
                      KATA_CLH = "${pkgs.cloud-hypervisor}/bin/cloud-hypervisor";
                    };
                })
                { nixpkgs.pkgs = pkgs; }
              ];
            }).config.system.build.vm;
        in
        {
          vm = mkVm false;
          vm-clients = mkVm true;
        }
      );

      formatter = forAll (pkgs: pkgs.nixfmt);
    };
}
