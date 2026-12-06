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

          # NOT an A/B arm, and it was wrong to call it one. nixpkgs has no bare `riscv-none-elf`
          # multilib crossSystem -- it offers riscv32/riscv64{,-embedded,-musl} -- so this is
          # riscv64-none-elf: a different triple, a different default arch and different multilib
          # behaviour from the compiler CVA6's flow builds. Comparing against it would measure the
          # triple as well as the patch.
          #
          # Both A/B arms are built from source by scripts/build-toolchain.sh, differing only in
          # the GCC source. This is kept only as a quick sanity compiler for scratch work, and
          # nothing in docs/methodology.md may be measured with it.
          scratchToolchain = [
            cross.buildPackages.gcc        # 16.2.0, riscv64-none-elf
            cross.buildPackages.binutils
            cross.newlib                   # 4.6.0, not CVA6's 4.4.0
          ];

          # What building GCC from source needs. The patched compiler is NOT built by overriding
          # nixpkgs' gcc: trunk regularly fails the channel's patch set, and a harness that breaks
          # whenever trunk moves is worse than no harness. scripts/build-toolchain.sh runs the same
          # configure/make sequence CVA6's own util/toolchain-builder does, inside this shell.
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
            # Nix's compiler wrapper injects -Werror=format-security by default, and GCC's own
            # libcpp does not build under it: `libcpp/expr.cc: error: format not a string literal
            # and no format arguments`. CVA6's util/toolchain-builder never meets this because a
            # distro GCC injects nothing. GCC's --disable-werror does not help -- the flag arrives
            # through NIX_CFLAGS_COMPILE, not from GCC's own -Werror. fortify is disabled with it
            # because it needs an optimisation level the stage-1 build does not always use.
            hardeningDisable = [ "format" "fortify" ];
            shellHook = ''
              echo "GCC build shell (the host has no gmp.h; this shell supplies it)."
              echo "Upstream base is recorded in docs/pins.md."
              echo "  scripts/build-toolchain.sh --help"
            '';
          };

          default = pkgs.mkShell {
            # Same reason as gccShell: this shell can build GCC too.
            hardeningDisable = [ "format" "fortify" ];
            packages = scratchToolchain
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
              echo "scratch   $(riscv64-none-elf-gcc -dumpversion) (riscv64-none-elf -- NOT an A/B arm)"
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
