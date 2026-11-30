{
  description = "tiffz - cleanroom spec-complete TIFF reader (and eventually writer) in pure Zig";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";

    # Pin Zig explicitly. zig-overlay exposes every release as a named
    # attribute. Update the version below when the whole portfolio moves.
    # tiffz upgraded to Zig 0.16.0 as part of the 2026-05-13 portfolio
    # 0.15 -> 0.16 sweep.
    zig-overlay = {
      url = "github:mitchellh/zig-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Private transitive dep (tiffz -> jpegz -> libjxlz). Anonymous GitHub
    # archives 404; Nix fetches this with the caller's SSH, then we seed
    # Zig's package cache before `zig build --fetch=all`. Never put
    # credentials in a derivation. Rev must match jpegz's zon pin.
    libjxlz-src = {
      url = "git+ssh://git@github.com/pmarreck/libjxlz?ref=yolo&rev=ded591efe06173ac26f5d4e52eade003e3832a50";
      flake = false;
    };
    # Deterministic corruption generator for checks.corruption-coverage.
    # Pinned so the detected-case set in tests/corruption_coverage_floors
    # stays valid; that file records this revision and goes stale without it.
    corruption-reader = {
      url = "git+ssh://git@github.com/pmarreck/corruption_reader?ref=yolo&rev=9a895a7865fd82cf67da46f662c57a968875e80f";
    };
  };

  outputs = { self, nixpkgs, flake-utils, zig-overlay, libjxlz-src, corruption-reader }:
    # Match tools/pf: Intel macOS is outside the supported matrix, and
    # the pinned Nixpkgs no longer evaluates that platform.
    flake-utils.lib.eachSystem [ "x86_64-linux" "aarch64-linux" "aarch64-darwin" ] (system:
      let
        pkgs = nixpkgs.legacyPackages.${system};
        isDarwin = pkgs.stdenv.hostPlatform.isDarwin;
        isLinux = pkgs.stdenv.hostPlatform.isLinux;
        zig = zig-overlay.packages.${system}."0.16.0";

        # On Linux, use a musl target explicitly. Two reasons:
        # (1) zig-overlay ships vanilla Zig (no Nix-sandbox patches),
        #     so its host-ABI detection fails inside Garnix's
        #     sandbox; the resulting glibc binary can't find its
        #     dynamic linker at runtime.
        # (2) musl produces fully static binaries — project
        #     portfolio convention (CLAUDE.md "Better static linking
        #     support").
        # macOS handles its own dynamic linker via apple-sdk and
        # doesn't have this issue.
        zigTarget =
          if system == "x86_64-linux"  then "x86_64-linux-musl"
          else if system == "aarch64-linux" then "aarch64-linux-musl"
          else null;
        zigTargetFlag = if zigTarget == null then "" else "-Dtarget=${zigTarget}";

        # On Linux, use pkgsStatic.{libjpeg,openjpeg,zlib} so the C
        # libs cross-link cleanly into the musl static binary. On
        # macOS / non-musl native targets, the regular pkgs builds work.
        jpegPkgs =
          if isLinux then {
            libjpeg = pkgs.pkgsStatic.libjpeg;
            openjpeg = pkgs.pkgsStatic.openjpeg;
            zlib = pkgs.pkgsStatic.zlib;
          } else {
            libjpeg = pkgs.libjpeg;
            openjpeg = pkgs.openjpeg;
            zlib = pkgs.zlib;
          };

        brotliPkg = if isLinux then pkgs.pkgsStatic.brotli else pkgs.brotli;
        brotliEnv = ''
          export BROTLI_INCLUDE_DIR=${brotliPkg.dev}/include
          export BROTLI_LIB_DIR=${brotliPkg.lib}/lib
        '';

        # GDAL's pytest suite segfaulted on aarch64-darwin against
        # nixpkgs-unstable as of 2026-05-04 (Python 3.13 + GDAL 3.12.4
        # in gcore/hdf4multidim.py). The 2026-10-09 lock refresh keeps
        # the override: we need gdal_translate and gdalinfo, not GDAL's
        # own tests. Strip the pytest-check-hook entirely —
        # `doCheck = false` alone is ineffective because the hook fires
        # from nativeCheckInputs regardless of the doCheck flag.
        gdalNoCheck = pkgs.gdal.overrideAttrs (old: {
          doCheck = false;
          dontCheck = true;
          doInstallCheck = false;
          checkPhase = "true";
          installCheckPhase = "true";
          nativeCheckInputs = [];
        });
        # Pre-fetched Zig dependencies (fixed-output derivation).
        # Update zigDepsHash when build.zig.zon changes:
        #   1. Set zigDepsHash = pkgs.lib.fakeHash;
        #   2. Run `nix build` — it fails with the correct hash;
        #   3. Replace zigDepsHash with that printed hash.
        zigDepsHash = "sha256-oHA4iITuW2D2X3nsqdzJQ0GKXhZ+CFLtJbZhMQMHyUk=";

        zigDeps = pkgs.stdenv.mkDerivation {
          pname = "tiffz-zig-deps";
          version = "0.1.0";
          src = self;

          nativeBuildInputs = with pkgs; [ zig git cacert ];

          outputHashMode = "recursive";
          outputHashAlgo = "sha256";
          outputHash = zigDepsHash;

          # Capture the Zig global cache `p/` directory into $out/p/.
          # Mirrors the proven entropy_shield / validate pattern that
          # passes Garnix's stricter Linux sandbox — the project-local
          # `./zig-pkg/` capture seemed to work on macOS Garnix
          # builders but Linux builders demand the global-cache layout.
          # Consumer derivations rebuild the cache via
          # `cp -r ${zigDeps}/* $ZIG_GLOBAL_CACHE_DIR/`.
          # Private libjxlz is seeded from the locked git+ssh input
          # (jpegz/validate pattern). Never publish this FOD to a
          # public cache; it contains private source.
          buildPhase = ''
            export HOME=$TMPDIR
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
            mkdir -p $ZIG_GLOBAL_CACHE_DIR
            export SSL_CERT_FILE=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
            export GIT_SSL_CAINFO=${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt
            zig fetch ${libjxlz-src}
            zig build --fetch=all
            bash ./scripts/check-libjxlz-seed $ZIG_GLOBAL_CACHE_DIR/p ${libjxlz-src.rev}
          '';

          installPhase = ''
            mkdir -p $out
            cp -r $TMPDIR/zig-cache/p $out/p
          '';

          dontFixup = true;
        };

        # Build the tiffz static lib + C CLI in a sandboxed Nix
        # derivation. Pre-fetched zlib dep is staged into the Zig
        # global cache before invoking zig build (the build itself
        # runs offline within the sandbox).
        # optimize selects the Zig profile; ./build --debug uses packages.debug.
        mkTiffz = optimize: pkgs.stdenv.mkDerivation {
          pname = "tiffz";
          version = "0.1.0";
          src = self;

          nativeBuildInputs = [ zig ]
            ++ pkgs.lib.optionals isDarwin [
              pkgs.darwin.cctools
              pkgs.apple-sdk
            ];

          # jpegz Phase 1 wraps libjpeg-turbo (baseline / progressive /
          # lossless JPEG for Compression=7 and DNG raw) + openjpeg (JPEG
          # 2000, currently unused by tiffz but linked unconditionally by
          # jpegz). charls (JPEG-LS) is gated off via -Dwith-charls=false
          # at the build.zig level since no TIFF compression scheme needs
          # JPEG-LS. zlib is for compression=8 / 32946 (Deflate /
          # AdobeDeflate); we use the system zlib (linked via
          # linkSystemLibrary("z")) rather than allyourcodebase/zlib,
          # which has a Zig 0.16 cross-compile quirk on Linux.
          buildInputs = [ jpegPkgs.libjpeg jpegPkgs.openjpeg jpegPkgs.zlib brotliPkg ];

          dontConfigure = true;

          buildPhase = ''
            export HOME="$TMPDIR"
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
            mkdir -p $ZIG_GLOBAL_CACHE_DIR
            cp -r ${zigDeps}/* $ZIG_GLOBAL_CACHE_DIR/
            chmod -R u+w $ZIG_GLOBAL_CACHE_DIR
            ${brotliEnv}

            ${pkgs.lib.optionalString isDarwin ''
              export C_INCLUDE_PATH="${pkgs.apple-sdk}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/usr/include''${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
            ''}
            ${pkgs.lib.optionalString isLinux ''
              # cross-musl: drop glibc-relative cc-wrapper flags so
              # they don't shadow musl headers from pkgsStatic.
              unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
            ''}
            zig build --prefix $out -Doptimize=${optimize} ${zigTargetFlag} \
              -Dlibjpeg-include=${jpegPkgs.libjpeg.dev}/include \
              -Dlibjpeg-lib=${jpegPkgs.libjpeg.out}/lib \
              -Dopenjpeg-include=${jpegPkgs.openjpeg.dev}/include/openjpeg-2.5 \
              -Dopenjpeg-lib=${jpegPkgs.openjpeg.out}/lib \
              -Dzlib-include=${jpegPkgs.zlib.dev}/include \
              -Dzlib-lib=${jpegPkgs.zlib.out}/lib
          '';

          dontInstall = true;
          dontFixup = true;
        };
        tiffzPkg = mkTiffz "ReleaseFast";

        # Run one `zig build STEP` under the fleet test floor (ReleaseSafe) with
                # checks.explore-parity share it, so their flags cannot drift.
        mkZigCheck = { pname, step, extraFlags ? "", postBuild ? "", passed }: pkgs.stdenv.mkDerivation {
          inherit pname;
          version = "0.1.0";
          src = self;

          nativeBuildInputs = [ zig ]
            ++ pkgs.lib.optionals isDarwin [
              pkgs.darwin.cctools
              pkgs.apple-sdk
            ];

          buildInputs = [ jpegPkgs.libjpeg jpegPkgs.openjpeg jpegPkgs.zlib brotliPkg ];

          dontConfigure = true;

          buildPhase = ''
            export HOME="$TMPDIR"
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
            mkdir -p $ZIG_GLOBAL_CACHE_DIR
            cp -r ${zigDeps}/* $ZIG_GLOBAL_CACHE_DIR/
            chmod -R u+w $ZIG_GLOBAL_CACHE_DIR
            ${brotliEnv}
            ${pkgs.lib.optionalString isDarwin ''
              export C_INCLUDE_PATH="${pkgs.apple-sdk}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/usr/include''${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
            ''}
            ${pkgs.lib.optionalString isLinux ''
              unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
            ''}
            export TERM=dumb
            # FLEET FLOOR — tests run ReleaseSafe (fleet finding 2026-07-01).
            # ReleaseFast compiles OUT the runtime safety checks (integer
            # overflow, bounds, illegal cast), so a green ReleaseFast suite
            # cannot observe UB: it passes *because* the check that would have
            # failed it is gone. rarz was carrying three real crashers behind a
            # fully green ReleaseFast suite.
            #
            # Enforced HERE, not as a per-module `.optimize` in build.zig: Zig
            # honors per-module optimize, so pinning only the test module
            # would leave imported library code at ReleaseFast. The command
            # line flips the whole test compilation at once.
            #
            # Shipped artifact and benchmarks stay ReleaseFast.
            timeout 600 zig build ${step} -Doptimize=ReleaseSafe ${zigTargetFlag} ${extraFlags} \
              -Dlibjpeg-include=${jpegPkgs.libjpeg.dev}/include \
              -Dlibjpeg-lib=${jpegPkgs.libjpeg.out}/lib \
              -Dopenjpeg-include=${jpegPkgs.openjpeg.dev}/include/openjpeg-2.5 \
              -Dopenjpeg-lib=${jpegPkgs.openjpeg.out}/lib \
              -Dzlib-include=${jpegPkgs.zlib.dev}/include \
              -Dzlib-lib=${jpegPkgs.zlib.out}/lib \
              2>&1 || {
              echo "Tests failed or timed out after 10 minutes"
              exit 1
            }
            ${postBuild}
          '';

          installPhase = ''
            mkdir -p $out
            echo "${passed}" > $out/result
          '';
        };

        # The corruption-coverage campaign (checks.corruption-coverage, below).
        # Its libtiff seed layouts land in $out/layouts for tiffz-explore's
        # free-case bound.
        corruptionCoverage = pkgs.runCommand "tiffz-corruption-coverage" {
          nativeBuildInputs = [ pkgs.bash pkgs.gawk pkgs.diffutils ];
        } ''
          cd ${self}
          bash ./corruption-coverage \
            --floors tests/corruption_coverage_floors \
            --tiffz ${tiffzPkg}/bin/tiffz \
            --tiffdump ${pkgs.libtiff.bin}/bin/tiffdump \
            --tiffinfo ${pkgs.libtiff.bin}/bin/tiffinfo \
            --pigz ${pkgs.pigz}/bin/pigz \
            --corruption-reader ${corruption-reader.packages.${system}.default}/bin/corruption-reader \
            --generator-rev ${corruption-reader.rev} \
            --layouts-out "$TMPDIR/layouts" \
            >"$TMPDIR/report" 2>"$TMPDIR/err" && status=0 || status=$?
          cat "$TMPDIR/report"
          if [ "$status" -ne 0 ]; then
            grep -v '^progress ' "$TMPDIR/err" >&2
            exit 1
          fi
          mkdir -p $out
          cp "$TMPDIR/report" $out/report
          cp "$TMPDIR/layouts" $out/layouts
        '';

        # The parity replay plus the installed `tiffz-explore`, smoke-run over
        # 20 sniper rounds (one line per case, the summary, exit 2 on a usage
        # error), then checked against the pinned floors on two seeds
        # (tests/explore/exe-floors-check.sh) and, replaying the whole floors
        # plan with the campaign's libtiff layouts, against its per-class
        # counts (tests/explore/replay-check.sh); and two field-level writer
        # faults must raise the findings the specification implies
        # (tests/explore/entry-check.sh).
        explorePkg = mkZigCheck {
          pname = "tiffz-explore";
          step = "explore explore-exe";
          extraFlags = "-Dcorruption-reader-src=${corruption-reader} --prefix $out";
          postBuild = ''
            smoke=$TMPDIR/explore-smoke.txt
            $out/bin/tiffz-explore --master 42 --profile sniper --rounds 20 > $smoke || { echo "tiffz-explore smoke run failed"; exit 1; }
            [ "$(grep -c '^case' $smoke)" = 20 ] || { echo "tiffz-explore: expected 20 case lines"; cat $smoke; exit 1; }
            grep -q '^explore sniper master 42 rounds 0-19: detect ' $smoke || { echo "tiffz-explore: no summary"; cat $smoke; exit 1; }
            rc=0; $out/bin/tiffz-explore > /dev/null 2>&1 || rc=$?
            [ "$rc" = 2 ] || { echo "tiffz-explore without --master exited $rc, want 2"; exit 1; }
            bash tests/explore/exe-floors-check.sh $out/bin/tiffz-explore tests/corruption_coverage_floors 5 6
            bash tests/explore/replay-check.sh $out/bin/tiffz-explore ${corruptionCoverage}/layouts ${corruptionCoverage}/report tests/corruption_coverage_floors
            bash tests/explore/entry-check.sh $out/bin/tiffz-explore tests/corruption_coverage_floors 262:tag:0x8000 20
            bash tests/explore/entry-check.sh $out/bin/tiffz-explore tests/corruption_coverage_floors 259:type:7 18
            cat $smoke
          '';
          passed = "explore parity passed; tiffz-explore smoke passed";
        };

      in {
        packages.default = tiffzPkg;
        packages.debug = mkTiffz "Debug";

        # Platform classifier, executable-header oracle and the ./build and
        # ./run publication contract, run with the source tree read-only so
        # the tests cannot touch a checkout's bin/ or Nix links.
        checks.build-layout = pkgs.runCommand "tiffz-build-layout" {
          nativeBuildInputs = [ pkgs.bash pkgs.coreutils pkgs.findutils pkgs.gnugrep ];
        } ''
          cp -r ${self} $TMPDIR/src
          chmod -R u+w $TMPDIR/src
          cd $TMPDIR/src
          patchShebangs build run tools tests/cli >/dev/null
          for t in pf_test inspect_binary_test build_layout_test; do
            bash tests/cli/$t || exit 1
          done
          mkdir -p $out
          echo "build layout passed" > $out/result
        '';

        checks.parser-closure = pkgs.stdenv.mkDerivation {
          pname = "tiffz-parser-closure";
          version = "0.1.0";
          src = self;

          nativeBuildInputs = [ zig pkgs.binutils ];

          # Nix itself rejects every store-path reference in the installed
          # parser artifact. This catches codec closure leakage even when a
          # future static link would leave no ELF NEEDED entry.
          allowedReferences = [];

          dontConfigure = true;

          buildPhase = ''
            export HOME="$TMPDIR"
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
            mkdir -p $ZIG_GLOBAL_CACHE_DIR
            cp -r ${zigDeps}/* $ZIG_GLOBAL_CACHE_DIR/
            chmod -R u+w $ZIG_GLOBAL_CACHE_DIR
            ${brotliEnv}
            if ! zig build parser-consumer --verbose \
              -Doptimize=ReleaseSafe ${zigTargetFlag} \
              > parser-build.log 2>&1; then
              cat parser-build.log
              exit 1
            fi
            ${pkgs.bash}/bin/bash tests/parser_closure_test \
              zig-out/bin/tiffz-parser-consumer parser-build.log
          '';

          installPhase = ''
            mkdir -p $out
            cp zig-out/bin/tiffz-parser-consumer $out/
            ${pkgs.binutils}/bin/strip $out/tiffz-parser-consumer
            echo "parser closure passed" > $out/result
          '';

          dontFixup = true;
        };

        checks.jpeg-validation-closure = pkgs.stdenv.mkDerivation {
          pname = "tiffz-jpeg-validation-closure";
          version = "0.1.0";
          src = self;

          nativeBuildInputs = [ zig pkgs.binutils pkgs.file pkgs.gnugrep ];
          buildInputs = [ jpegPkgs.openjpeg jpegPkgs.zlib ];

          # The installed proof is fully static and must retain no Nix store
          # reference, including any external JPEG-family decoder or oracle.
          allowedReferences = [];
          dontConfigure = true;

          buildPhase = ''
            export HOME="$TMPDIR"
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
            mkdir -p $ZIG_GLOBAL_CACHE_DIR
            cp -r ${zigDeps}/* $ZIG_GLOBAL_CACHE_DIR/
            chmod -R u+w $ZIG_GLOBAL_CACHE_DIR
            ${brotliEnv}
            ${pkgs.lib.optionalString isLinux ''
              unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
            ''}
            zig build jpeg-validation-consumer -Doptimize=ReleaseFast ${zigTargetFlag} \
              -Dopenjpeg-include=${jpegPkgs.openjpeg.dev}/include/openjpeg-2.5 \
              -Dopenjpeg-lib=${jpegPkgs.openjpeg.out}/lib \
              -Dzlib-include=${jpegPkgs.zlib.dev}/include \
              -Dzlib-lib=${jpegPkgs.zlib.out}/lib
            ${pkgs.bash}/bin/bash tests/jpeg_validation_closure_test \
              zig-out/bin/tiffz-jpeg-validation-proof
          '';

          installPhase = ''
            mkdir -p $out/bin
            cp zig-out/bin/tiffz-jpeg-validation-proof $out/bin/
            ${pkgs.binutils}/bin/strip $out/bin/tiffz-jpeg-validation-proof
            echo "JPEG validation closure passed" > $out/result
          '';

          dontFixup = true;
        };

        # External-consumer contract for tiffz's exported native codec
        # artifacts: a separate package (tests/lerc_consumer_pkg, tiffz as a
        # path dependency) must resolve `artifact("lerc")`, `artifact("zstd")`,
        # `artifact("lzma")` and `artifact("webp")`, then link and call each C
        # ABI. This is the downstream static-archive shape that failed for
        # validate; it goes red if any installArtifact re-export is dropped,
        # or if tiffz installs a static archive the package does not list.
        checks.lerc-artifact-export = pkgs.stdenv.mkDerivation {
          pname = "tiffz-native-codec-artifact-export";
          version = "0.1.0";
          src = self;

          nativeBuildInputs = [ zig ];

          dontConfigure = true;

          buildPhase = ''
            export HOME="$TMPDIR"
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
            mkdir -p $ZIG_GLOBAL_CACHE_DIR
            cp -r ${zigDeps}/* $ZIG_GLOBAL_CACHE_DIR/
            chmod -R u+w $ZIG_GLOBAL_CACHE_DIR
            ${brotliEnv}
            ${pkgs.lib.optionalString isLinux ''
              unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
            ''}
            export TERM=dumb
            cd tests/lerc_consumer_pkg
            timeout 600 zig build run -Doptimize=ReleaseSafe ${zigTargetFlag} 2>&1 || {
              echo "native codec artifact export contract failed"
              exit 1
            }
          '';

          installPhase = ''
            mkdir -p $out
            echo "native codec artifact export contract passed" > $out/result
          '';
        };

        checks.test = mkZigCheck { pname = "tiffz-test"; step = "test"; passed = "tests passed"; };

        # libwebp compiles its SSE4.1 and AVX2 decoder paths only for a CPU
        # that has them, and every build above targets a baseline CPU. A
        # direct `zig build` on most x86_64 hosts targets the native CPU, so
        # this builds and links everything for an AVX2 CPU (x86_64_v3). On
        # aarch64 the NEON paths are part of the baseline already built.
        checks.simd-link =
          if pkgs.stdenv.hostPlatform.isx86_64 then mkZigCheck {
            pname = "tiffz-simd-link";
            step = "install";
            extraFlags = "-Dcpu=x86_64_v3 --prefix $TMPDIR/simd-out";
            passed = "x86_64_v3 build links";
          } else pkgs.runCommand "tiffz-simd-link" { } ''
            echo "no CPU paths beyond the baseline builds on ${system}" > $out
          '';

        # In-process corruption exploration: replaying the pinned floors plan
        # through corruption_reader as a library must detect exactly the
        # pinned cases (tests/explore/explore_test.zig). The same derivation
        # installs `tiffz-explore` (tests/explore/main.zig, ReleaseSafe like
        # the tests) and smoke-runs it, so packages.explore and apps.explore
        # cost no second compile.
        checks.explore-parity = explorePkg;
        packages.explore = explorePkg;

        # Exploration under any master and profile, over the floors' seeds,
        # with each case's free-case bound.
        # Run from the repository root:
        #   nix run .#explore -- --master 20261122 --profile nuke
        apps.explore = {
          type = "app";
          program = "${pkgs.writeShellScript "tiffz-explore-app" ''
            if [ ! -f tests/corruption_coverage_floors ]; then
              echo "explore: run from the tiffz repository root" >&2
              exit 2
            fi
            # The campaign's libtiff seed layouts, for the free-case bound; a
            # later --layouts overrides.
            exec ${explorePkg}/bin/tiffz-explore --layouts ${corruptionCoverage}/layouts "$@"
          ''}";
        };

        # Deterministic mutation fuzzer (Einstein outcome 5). Same ReleaseSafe
        # UB floor as `checks.test`; a panic on any mutated input is a real bug.
        # Hermetic: mutates committed fixtures with a fixed seed, no external
        # tools (the libtiff/ImageMagick oracle diff lives in `./fuzz`, native).
        checks.fuzz = pkgs.stdenv.mkDerivation {
          pname = "tiffz-fuzz";
          version = "0.1.0";
          src = self;

          nativeBuildInputs = [ zig ]
            ++ pkgs.lib.optionals isDarwin [
              pkgs.darwin.cctools
              pkgs.apple-sdk
            ];

          buildInputs = [ jpegPkgs.libjpeg jpegPkgs.openjpeg jpegPkgs.zlib brotliPkg ];

          dontConfigure = true;

          buildPhase = ''
            export HOME="$TMPDIR"
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-cache
            mkdir -p $ZIG_GLOBAL_CACHE_DIR
            cp -r ${zigDeps}/* $ZIG_GLOBAL_CACHE_DIR/
            chmod -R u+w $ZIG_GLOBAL_CACHE_DIR
            ${brotliEnv}
            ${pkgs.lib.optionalString isDarwin ''
              export C_INCLUDE_PATH="${pkgs.apple-sdk}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/usr/include''${C_INCLUDE_PATH:+:$C_INCLUDE_PATH}"
            ''}
            ${pkgs.lib.optionalString isLinux ''
              unset NIX_CFLAGS_COMPILE NIX_LDFLAGS
            ''}
            export TERM=dumb
            timeout 600 zig build fuzz -Doptimize=ReleaseSafe ${zigTargetFlag} \
              -Dlibjpeg-include=${jpegPkgs.libjpeg.dev}/include \
              -Dlibjpeg-lib=${jpegPkgs.libjpeg.out}/lib \
              -Dopenjpeg-include=${jpegPkgs.openjpeg.dev}/include/openjpeg-2.5 \
              -Dopenjpeg-lib=${jpegPkgs.openjpeg.out}/lib \
              -Dzlib-include=${jpegPkgs.zlib.dev}/include \
              -Dzlib-lib=${jpegPkgs.zlib.out}/lib \
              2>&1 || {
              echo "Fuzz failed or timed out after 10 minutes"
              exit 1
            }
          '';

          installPhase = ''
            mkdir -p $out
            echo "fuzz passed" > $out/result
          '';
        };
        # `tiffz convert` against independent oracles: ImageMagick builds the
        # PNG/BMP inputs and renders inputs and outputs for pixel comparison;
        # libtiff's tiffinfo must read every TIFF the writer produces.
        checks.convert = pkgs.runCommand "tiffz-convert" {
          nativeBuildInputs = [
            pkgs.bash pkgs.coreutils pkgs.gawk pkgs.diffutils pkgs.gnugrep
            pkgs.imagemagick pkgs.libtiff.bin
          ];
        } ''
          cp -r ${self} $TMPDIR/src
          chmod -R u+w $TMPDIR/src
          cd $TMPDIR/src
          patchShebangs tests/cli >/dev/null
          bash tests/cli/convert_test ${tiffzPkg}/bin/tiffz
          mkdir -p $out
          echo "convert passed" > $out/result
        '';

        # Corruption detection gate: a deterministic corruption-reader
        # campaign over the known-good seed corpus, scored by the packaged
        # CLI against the exact detected-case set in
        # tests/corruption_coverage_floors, which apps.corruption-floors
        # writes with the same pinned tools. libtiff tiffdump maps
        # each seed, and libtiff tiffinfo plus pigz (zlib Adler-32) bound each
        # case, independently of tiffz; see docs/corruption_coverage.md.
        checks.corruption-coverage = corruptionCoverage;

        # Rewrite tests/corruption_coverage_floors from a fresh campaign with
        # the tools checks.corruption-coverage uses. It prints the cases added
        # and removed and the old and new count per profile and class; the
        # diff is the review. Run from the repository root:
        #   nix run .#corruption-floors
        apps.corruption-floors = {
          type = "app";
          program = "${pkgs.writeShellScript "tiffz-corruption-floors" ''
            set -eu
            export PATH=${pkgs.lib.makeBinPath [ pkgs.coreutils pkgs.gawk pkgs.diffutils pkgs.gnused ]}:$PATH
            if [ ! -f ./corruption-coverage ] || [ ! -f tests/fuzz/fuzz.zig ]; then
              echo "corruption-floors: run from the tiffz repository root" >&2
              exit 2
            fi
            exec ${pkgs.bash}/bin/bash ./corruption-coverage \
              --floors tests/corruption_coverage_floors \
              --write-floors \
              --tiffz ${tiffzPkg}/bin/tiffz \
              --tiffdump ${pkgs.libtiff.bin}/bin/tiffdump \
              --tiffinfo ${pkgs.libtiff.bin}/bin/tiffinfo \
              --pigz ${pkgs.pigz}/bin/pigz \
              --corruption-reader ${corruption-reader.packages.${system}.default}/bin/corruption-reader \
              --generator-rev ${corruption-reader.rev} \
              "$@"
          ''}";
        };

        # devShell — provides Zig + the full TIFF fixture-generation toolchain
        # per SPEC.md Appendix A.
        devShells.default = pkgs.mkShell {
          buildInputs = [
            # Core build (Zig 0.16.0 pinned via zig-overlay)
            zig
            pkgs.git

            # JPEG codec libraries (via jpegz Phase 1 wrapper)
            pkgs.libjpeg     # libjpeg-turbo: baseline / progressive / lossless
            pkgs.openjpeg    # JPEG 2000 (linked by jpegz but unused by tiffz)
            pkgs.brotli      # jpegz→libjxlz @cImport / link (BROTLI_*_DIR)
            pkgs.zlib        # Deflate (ZLIB_INC / ZLIB_LIB for direct builds)

            # TIFF fixture / oracle toolchain (SPEC §4 verification oracles + §A fixture recipes)
            pkgs.libtiff       # tiffcp, tiffinfo, tiff2rgba, tiffmedian, raw2tiff, tiffdump
            pkgs.pigz          # independent zlib Adler-32 check for corruption-coverage
            pkgs.imagemagick   # most flexible TIFF variant generator
            gdalNoCheck        # LERC, ZSTD-in-TIFF, JPEG2000, GeoTIFF, tiled
            pkgs.netpbm        # pnmtotiff / pamtotiff (lighter path for 1-bit)
            pkgs.vips          # alternative TIFF writer for cross-checking
            pkgs.exiftool      # TIFF/EP and DNG metadata inspection / injection

            # Benchmarking (project convention)
            pkgs.hyperfine

            # Dev quality-of-life
            pkgs.ripgrep
            pkgs.fd
            pkgs.jq
            pkgs.file
          ] ++ pkgs.lib.optionals isDarwin [
            pkgs.darwin.cctools
            pkgs.apple-sdk
          ];

          # openjpeg.h is nested under include/openjpeg-2.5/ in nixpkgs;
          # tiffz/build.zig reads OPENJPEG_INC and forwards it via
          # -Dopenjpeg-include to the jpegz dep so Zig's bundled clang
          # finds the header during native dev builds. Nix sandbox
          # buildPhase passes the same path explicitly, so dev + CI
          # stay symmetric.
          OPENJPEG_INC = "${pkgs.openjpeg.dev}/include/openjpeg-2.5";
          BROTLI_INCLUDE_DIR = "${pkgs.brotli.dev}/include";
          BROTLI_LIB_DIR = "${pkgs.brotli.lib}/lib";
          # build.zig falls back to these when -Dzlib-include/-Dzlib-lib are
          # absent, so `./build --backend=direct` links the host zlib.
          ZLIB_INC = "${pkgs.zlib.dev}/include";
          ZLIB_LIB = "${pkgs.zlib.out}/lib";

          shellHook = ''
            echo "tiffz dev shell"
            echo "  zig:       $(zig version 2>/dev/null || echo 'not yet on PATH')"
            echo "  libtiff:   $(tiffinfo -h 2>&1 | head -1 | sed 's/^/  /')"
            echo "  magick:    $(magick --version 2>/dev/null | head -1)"
            echo "  gdal:      $(gdalinfo --version 2>/dev/null)"
          '';
        };
      }
    );
}
