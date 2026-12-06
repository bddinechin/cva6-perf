# SPDX-FileCopyrightText: 2026 Benoît Dupont de Dinechin
# SPDX-License-Identifier: Apache-2.0
#
# The pinned tool environment. Nix pins the tools, Bender pins the RTL, and GCC counts as a tool
# (docs/pins.md) -- so the compiler under test is provisioned here, not by Bender and not by hand.
#
# Three shells:
#   nix develop          everything: the simulators, the ISS's build dependencies, both GCCs
#   nix develop .#gates  what CI runs: Python and nothing else. Nothing licensed, nothing large
#   nix develop .#gcc    just what building GCC from source needs, for an edit/build/test loop
#
# Verilator is pinned apart from everything else because the pinned CVA6 commit names an exact
# version and no nixpkgs channel carries it. A tool whose version drifts turns an unchanged
# benchmark into a changed number -- the same argument applies to any renderer or generator whose
# output is compared by content.
{
  description = "GCC code generator tuning for the CVA6S superscalar RISC-V core";

  inputs = {
    # nixos-unstable rather than a release channel, for two reasons that are both load-bearing:
    # pkgsCross.riscv64-embedded is at GCC 16.2.0 here against 14.3.0 on nixos-25.11, and
    # `bender` 0.32.1 is packaged. A 14.x baseline would not be a credible A/B reference against
    # a patch written for trunk.
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

    # Verilator, pinned to the version the CVA6 pin itself names in
    # verif/regress/install-verilator.sh: v5.050. That version lived in nixpkgs between
    # ca62b9d68eb8 (2026-07-15) and bf22633f5b22 (2026-09-06); nixos-unstable is now at 5.054 and
    # nixos-25.11 at 5.040, so neither channel reproduces it.
    #
    # **Bumping this input means re-measuring every cycle count in docs/**, for the same reason a
    # CVA6 pin bump does. If CVA6 raises its own Verilator pin, this follows it -- not the reverse.
    nixpkgs-verilator.url = "github:NixOS/nixpkgs/ca62b9d68eb8";
  };

  outputs = { self, nixpkgs, nixpkgs-verilator }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f system);
    in
    {
      devShells = forAllSystems (system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          verilator = nixpkgs-verilator.legacyPackages.${system}.verilator;
          cross = pkgs.pkgsCross.riscv64-embedded;

          # The baseline arm of every A/B measurement: an unpatched riscv64-none-elf GCC, 16.2.0.
          # CVA6's own CI keeps a fixed reference toolchain for exactly this purpose -- the comment
          # in flows/config/compiler.yml says the benchmarks are built with `gcc-15` "on every
          # target in CI, so that performance numbers are comparable across targets".
          baselineToolchain = [
            cross.buildPackages.gcc        # 16.2.0
            cross.buildPackages.binutils   # 2.46
            cross.newlib
          ];

          # What building GCC from source needs. The patched compiler is NOT built by overriding
          # nixpkgs' gcc: trunk regularly fails the channel's patch set, and a harness that breaks
          # whenever trunk moves is worse than no harness. scripts/build-gcc.sh runs the ordinary
          # configure/make that GCC developers run, inside this shell.
          gccBuildInputs = with pkgs; [
            gmp mpfr libmpc isl zlib zstd
            flex bison texinfo m4 gnumake
            # Qualified: a bare `gcc` here would resolve to the gccShell let-binding below,
            # not to pkgs.gcc -- let-bindings take precedence over `with`, and the result is
            # an infinite recursion rather than an error at the use site.
            pkgs.gcc pkgs.binutils
            cross.buildPackages.binutils   # the target assembler and linker
          ];

          # Spike is not taken from nixpkgs. CVA6 vendors its own at
          # verif/core-v-verif/vendor/riscv/riscv-isa-sim, and verif/regress/install-spike.sh
          # builds it -- that tree "already captures the desired Spike config". So: its build
          # dependencies, not a Spike.
          spikeBuildInputs = with pkgs; [ dtc boost autoconf automake ];

          # CI, and nothing more. The gates read pinned files and compare strings; they do not
          # build, simulate or compile. Every CI run downloads this shell, so keep it this small.
          gates = pkgs.mkShell {
            packages = [ pkgs.python3Minimal ];
          };

          gccShell = pkgs.mkShell {
            packages = gccBuildInputs ++ [ pkgs.python3 ];
            shellHook = ''
              echo "GCC build shell. Upstream base is recorded in docs/pins.md."
              echo "  scripts/build-gcc.sh --help"
            '';
          };

          default = pkgs.mkShell {
            packages = baselineToolchain
              ++ gccBuildInputs
              ++ spikeBuildInputs
              ++ (with pkgs; [
                bender          # 0.32.1 -- the RTL resolver, from here and not per-machine
                python3
                git curl
                help2man        # cook.py's Verilator recipes shell out to it
              ])
              ++ [ verilator ]; # 5.050, from the pinned input above

            shellHook = ''
              echo "gcc-cva6s: verilator $(verilator --version | cut -d' ' -f2), bender $(bender --version | cut -d' ' -f2)"
              echo "baseline  $(riscv64-none-elf-gcc -dumpversion) (riscv64-none-elf)"
              echo
              echo "  bender checkout                 materialise the CVA6 pin"
              echo "  scripts/isa-profile.py          the target's march/mabi and the ISS command"
              echo "  python3 ci/check-pins.py        the gate CI runs"
            '';
          };
        in
        { inherit default gates; gcc = gccShell; });
    };
}
