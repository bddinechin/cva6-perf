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

          # There is deliberately NO nixpkgs cross toolchain here.
          #
          # It was once present, called "the baseline arm of every A/B measurement", and was
          # wrong twice over. nixpkgs has no bare `riscv-none-elf` multilib crossSystem -- it
          # offers riscv32/riscv64{,-embedded,-musl} -- so it is a different triple with a
          # different default arch and different multilib behaviour, and measuring against it
          # would measure the triple as well as the patch. Then it broke the shell outright:
          # nixpkgs' newlib 4.6.0 for riscv64-embedded fails to build, so a convenience nothing
          # should have been using stopped `nix develop` working at all.
          #
          # Both A/B arms are built from source by scripts/build-toolchain.sh at CVA6's own
          # triple and versions, differing only in the GCC source. That is the only toolchain
          # this project has, which is the point.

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
            # No cross binutils here either: scripts/build-toolchain.sh builds riscv-none-elf
            # binutils itself as stage 1, and GCC finds it through the install prefix. nixpkgs'
            # is a different triple, so having it on PATH would be at best useless.
          ];

          # What cook.py needs to import. requirements.txt lists 21 packages, but only four are
          # imported at MODULE level anywhere under flows/ -- typer, rich, yaml and plotly -- and
          # module level is what matters, because cook.py discovers recipes by importing every one
          # of them (load_commands, via pkgutil.iter_modules). The rest are imported inside
          # functions by recipes we do not run. A few of those are included anyway, being small
          # and likely wanted by the recipes we do.
          #
          # pyslang is deliberately absent and is NOT packaged in nixpkgs. It is only reached by
          # rtl_lint, and there only as the text of a PYSLANG_DRIVER template rather than a real
          # import, so it never executes during discovery.
          cookPython = pkgs.python3.withPackages (ps: with ps; [
            typer rich pyyaml plotly            # the module-level four
            pyelftools pykwalify jsonschema jinja2 packaging tqdm
          ]);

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
            packages = gccBuildInputs
              ++ spikeBuildInputs
              # No bender. Bender.yml is this repository's pin of record and ci/check-pins.py
              # holds it equal to docs/pins.md, but nothing here ever RUNS bender: CVA6's own
              # flow resolves its RTL dependencies through git submodules and patches declared
              # in flows/repo_config/dependencies.yml (flows/recipes/git_dependencies.py), and
              # flows/recipes/verilator_testharness_comp.py invokes verilator directly. So the
              # resolver was provisioned for a step that does not exist.
              #
              # nixpkgs' bender 0.32.1 also happens to be broken twice over -- its cargo test
              # SIGSEGVs, and past that its install phase fails on an empty shell-completion
              # file -- which is what prompted asking whether it was needed at all.
              ++ [ cookPython ]
              ++ (with pkgs; [
                git curl
                help2man        # cook.py's Verilator recipes shell out to it
              ])
              ++ [ verilator ]; # 5.050, from the pinned input above

            # Spike's ax_boost macro probes /usr/include/boost, and this host has one. Finding
            # it adds -I/usr/include to CPPFLAGS, which mixes the host glibc headers with the
            # Nix libstdc++ and fails as `/usr/include/stdio.h: 'L_tmpnam' was not declared'.
            # verif/regress/install-spike.sh turns these two variables into --with-boost and
            # --with-boost-libdir, so setting them here stops the probe. They are set together
            # from one package on purpose: deriving them separately once produced 1.91.0 headers
            # against 1.86.0 libraries.
            BOOST_INSTALL_DIR = "${pkgs.boost.dev}";
            BOOST_LIBDIR = "${pkgs.boost}/lib";

            # Spike's fesvr links a DPI shim and needs Verilator's svdpi.h and vpi_user.h.
            # riscv-isa-sim/Makefile.in:78 builds that include path as
            # -I$(VERILATOR_INSTALL_DIR)/share/verilator/include/vltstd/, which with the variable
            # unset becomes -I/share/verilator/include/vltstd/ and fails as a missing svdpi.h.
            # Same variable name install-verilator.sh uses, so this is the intended hook.
            VERILATOR_INSTALL_DIR = "${verilator}";

            # NO global CXXFLAGS/CFLAGS here, deliberately. The cstdint injection that Spike's
            # vendored yaml-cpp needs lived here briefly and broke a different build entirely:
            # Verilator compiles its model against a precompiled header, and an extra -include
            # ahead of it made the PCH unusable -- "fatal error:
            # Variane_testharness__pch.h.fast: No such file or directory", which looks nothing
            # like its cause. A shell-wide CXXFLAGS contaminates every C++ build in the shell,
            # which is the same fault as the -I/usr/include it was added to fix. Build-specific
            # flags belong to the build: scripts/build-spike.sh carries that one.

            shellHook = ''
              echo "cva6-perf: verilator $(verilator --version | cut -d' ' -f2)"
              echo
              echo "  scripts/build-toolchain.sh      build a toolchain at CVA6's triple"
              echo "  scripts/isa-profile.py          the target's march/mabi and the ISS command"
              echo "  python3 ci/check-pins.py        the gate CI runs"
            '';
          };
        in
        { inherit default gates; gcc = gccShell; });
    };
}
