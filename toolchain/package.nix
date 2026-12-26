{
  lib,
  stdenv,
  fetchurl,
  callPackage,
  clang,
  mold,
  libiconv,
  makeWrapper,
  wasmtime,
  binaryen,
  rolldownCli ? (callPackage ../nix/javascript.nix { }).rolldownCli,
  fsl ? callPackage ../nix/packages/fsl.nix { },
  fsl-testgen ? callPackage ../nix/packages/fsl-testgen.nix { },
  ael ? callPackage ../nix/packages/ael.nix { },
  wasm-tools,
  wac-cli,
  wasmComponents ? callPackage ../nix/wasm-components.nix { },
  commandBinaryen ? binaryen,
  effectJs ? (callPackage ../nix/javascript.nix { }).effect,
  nodejs,
  zip,
  seedWasm ? fetchurl {
    name = "tky-command.wasm";
    urls = [
      "https://tsukuyomi-wasm.totto2727.dev/v/0.3.0-cm.d63df81dd7fc/tky.wasm"
      "https://raw.githubusercontent.com/totto2727-org/tsukuyomi-wasm/354f1449bc6457dba621288cf90212d99f95b8f3/public/v/0.3.0-cm.d63df81dd7fc/tky.wasm"
    ];
    hash = "sha256-I3cIhOc1RQc++yPqgWarsdX2qo/M1iyqy7to2cctZEA=";
  },
}:
let
  cleanRoot = lib.cleanSourceWith {
    src = ./.;
    filter =
      path: type:
      let
        base = baseNameOf path;
      in
      !(
        # Do not bootstrap the compiler again when tasks or docs change.
        (
          dirOf path == toString ./.
          && !(builtins.elem base [
            "bridges"
            "cmd"
            "compiler"
            "tests"
            "std"
            "tky.mod"
          ])
        )
        || base == "_build"
        || base == "target"
        || base == "node_modules"
        || base == ".git"
        || base == ".ael"
        || base == "states"
      );
  };

  bridgeBundle = callPackage ../nix/bridges.nix { };
  useMold =
    stdenv.buildPlatform.isLinux
    && stdenv.hostPlatform.isLinux
    && stdenv.buildPlatform.config == stdenv.hostPlatform.config;
  moldTools = lib.optional useMold mold;
  toolPath = lib.makeBinPath (
    [
      nodejs
      zip
      binaryen
      wasmtime
      wasm-tools
      wac-cli
      fsl
      fsl-testgen
      ael
    ]
    ++ moldTools
  );
  buildEnv = ''
    export HOME="$TMPDIR" TKY_CACHE_DIR="$TMPDIR/tky-cache" CC="${clang}/bin/clang"
    export TKY_STD_DIR="$PWD/std"
    export TKY_NATIVE_LIB_DIR="${bridgeBundle}/lib"
    export TKY_IBEX_BRIDGE_DIR="${bridgeBundle}"
    export TKY_RT_INCLUDE_DIR="${bridgeBundle}/include"
    export TKY_RT_LIB_PATH="$TKY_NATIVE_LIB_DIR/libtky_rt.a"
    export TKY_FIBER_STACK_KB=65536
    export TKY_JOBS="''${TKY_JOBS:-''${NIX_BUILD_CORES:-1}}"
    export TKY_WASM_OPT="${binaryen}/bin/wasm-opt"
    export TKY_WASM_TOOLS="${wasm-tools}/bin/wasm-tools"
    export TKY_REPO_ROOT="$PWD"

    stage_dir="$TMPDIR/tky-build"
  '';
  nativeSrc = lib.cleanSourceWith {
    src = cleanRoot;
    filter =
      path: type:
      type != "regular" || !(lib.hasSuffix "_test.tky" path || lib.hasSuffix "_wbtest.tky" path);
  };
  stageA = stdenv.mkDerivation {
    pname = "tsukuyomi-stageA";
    version = "0.3.0";
    src = nativeSrc;
    nativeBuildInputs = [ clang wasmtime wasm-tools ] ++ moldTools;

    ${if stdenv.hostPlatform.isLinux then "postPatch" else null} = ''
      bash ${../nix/linux-tools.sh}
    '';

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/bin" "$stage_dir/bridge/lib" "$stage_dir/bridge/include"

      wasm-tools validate "${seedWasm}"
      # The bridge bundle uses absolute symlinks outside its own preopen.
      cp -L "$TKY_NATIVE_LIB_DIR"/* "$stage_dir/bridge/lib/"
      cp -L "$TKY_RT_INCLUDE_DIR"/* "$stage_dir/bridge/include/"
      wasmtime run -W component-model=y,tail-call=y,simd=y,max-memory-size=4294967296,max-wasm-stack=16777216,async-stack-size=33554432 \
        --dir "$PWD::/src" --dir "$stage_dir/bridge::/bridge" --dir "$stage_dir/bin::/out" \
        --env TKY_STD_DIR=/src/std --env TKY_REPO_ROOT=/src --env "TKY_TRIPLE=${stdenv.hostPlatform.config}" \
        --env TKY_NATIVE_LIB_DIR=/bridge/lib --env TKY_RT_INCLUDE_DIR=/bridge/include \
        --env TKY_RT_LIB_PATH=/bridge/lib/libtky_rt.a \
        "${seedWasm}" lang c emit --triple "${stdenv.hostPlatform.config}" --emit-cc-args /out/cc.args /src/cmd/tky /out/compiler.c
      test -s "$stage_dir/bin/compiler.c"
      args=()
      while IFS= read -r arg || [[ -n "$arg" ]]; do
        case "$arg" in
          /out/compiler.c) arg="$stage_dir/bin/compiler.c" ;;
          /bridge/*) arg="$stage_dir/bridge/''${arg#/bridge/}" ;;
          /src/*) arg="$PWD/''${arg#/src/}" ;;
          @*|-o*|-O*|/*|"") echo "Unexpected compiler argument: $arg" >&2; exit 1 ;;
        esac
        args+=("$arg")
      done < "$stage_dir/bin/cc.args"
      clang -O0 "''${args[@]}" -o "$stage_dir/bin/tky"
      rm "$stage_dir/bin/compiler.c" "$stage_dir/bin/cc.args"

      runHook postBuild
    '';
    installPhase = ''
      mkdir -p "$out/bin"
      install -m 0755 "$TMPDIR/tky-build/bin/tky" "$out/bin/tky"
    '';
    # Bootstrap compiler.c build (-O0, not --release); keep unstripped.
    dontStrip = true;
  };
  nativeTools = stdenv.mkDerivation {
    pname = "tsukuyomi-native";
    version = "0.3.0";
    # Match collectFiles in compiler/pkg/pkg.tky. Keep the complete std tree
    # in the distribution below and the full Git snapshot in nix/tasks.nix.
    src = nativeSrc;

    nativeBuildInputs = [ clang ] ++ moldTools;

    ${if stdenv.hostPlatform.isLinux then "postPatch" else null} = ''
      bash ${../nix/linux-tools.sh}
    '';

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/bin"

      "${stageA}/bin/tky" build --no-cache --backend c "$PWD/cmd/tky" -o "$stage_dir/bin/tky-boot"
      "$stage_dir/bin/tky-boot" build --no-cache --backend c --release "$PWD/cmd/tky" -o "$stage_dir/bin/tky.tmp"
      rm "$stage_dir/bin/tky-boot"
      mv "$stage_dir/bin/tky.tmp" "$stage_dir/bin/tky"

      "$stage_dir/bin/tky" build --no-cache --backend c --release "$PWD/cmd/tkyx" -o "$stage_dir/bin/tkyx"
      "$stage_dir/bin/tky" build --no-cache --backend c --release "$PWD/cmd/fsl_testgen_target_tky" -o "$stage_dir/bin/fsl-testgen-target-tky"

      runHook postBuild
    '';
    installPhase = ''
      mkdir -p "$out"
      cp -R "$TMPDIR/tky-build/bin" "$out/bin"
    '';
    # Release builds (tky, tkyx, fsl-testgen-target-tky) perform deterministic linker-time GC/strip:
    # - Darwin: -Wl,-dead_strip -Wl,-x -Wl,-S -Wl,-exported_symbol,_main (preserves ld64 ad-hoc LC_CODE_SIGNATURE).
    # - Linux:  -Wl,--gc-sections [--icf=safe] -Wl,--strip-all.
    dontStrip = true;
  };
  fixedPointCheck = stdenv.mkDerivation {
    pname = "tsukuyomi-fixed-point-check";
    version = "0.3.0";
    src = nativeSrc;

    nativeBuildInputs = [ clang ] ++ moldTools;

    ${if stdenv.hostPlatform.isLinux then "postPatch" else null} = ''
      bash ${../nix/linux-tools.sh}
    '';

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/stageB" "$stage_dir/stageC" "$stage_dir/stageD"

      "${stageA}/bin/tky" build --no-cache --backend c "$PWD/cmd/tky" -o "$stage_dir/stageB/tky"
      "$stage_dir/stageB/tky" build --no-cache --backend c --release "$PWD/cmd/tky" -o "$stage_dir/stageC/tky"
      "$stage_dir/stageC/tky" build --no-cache --backend c --release "$PWD/cmd/tky" -o "$stage_dir/stageD/tky"
      "$stage_dir/stageC/tky" lang c emit "$PWD/cmd/tky" "$stage_dir/stageC.c"
      "$stage_dir/stageD/tky" lang c emit "$PWD/cmd/tky" "$stage_dir/stageD.c"
      for suffix in .c /tky; do
        c="$stage_dir/stageC$suffix"
        d="$stage_dir/stageD$suffix"
        test -s "$c"
        test "$(sha256sum < "$c")" = "$(sha256sum < "$d")"
        cmp "$c" "$d"
        sha256sum "$c" "$d" | tee -a "$stage_dir/fixed-point.sha256"
      done

      runHook postBuild
    '';
    installPhase = ''
      mkdir -p "$out"
      install -m 0644 "$TMPDIR/tky-build/fixed-point.sha256" "$out/fixed-point.sha256"
    '';
    # stageC/stageD are --release builds with deterministic linker-time GC/strip
    # (Darwin: -Wl,-dead_strip -Wl,-x -Wl,-S -Wl,-exported_symbol,_main; Linux: -Wl,--gc-sections [--icf=safe] -Wl,--strip-all),
    # so this compares stripped stageC/tky == stageD/tky byte-for-byte.
    dontStrip = true;
  };
in
stdenv.mkDerivation {
  pname = "tsukuyomi";
  version = "0.3.0";
  src = cleanRoot;
  nativeBuildInputs = [
    clang
    makeWrapper
    wasmtime
    binaryen
    wasm-tools
  ]
  ++ moldTools;

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    ${buildEnv}
    mkdir -p "$stage_dir/bin" "$stage_dir/wasm"

    cp ${nativeTools}/bin/* "$stage_dir/bin/"
    TKY_WASM_OPT="${commandBinaryen}/bin/wasm-opt" \
    TKY_WASM_TOOLS="${wasm-tools}/bin/wasm-tools" \
      "$stage_dir/bin/tky" build --no-cache --target wasm-cm --wasm-opt "$PWD/cmd/tky_wasm" -o "$stage_dir/wasm/tky.wasm"
    TKY_VERIFY_WASM_PATH="$stage_dir/wasm/tky.wasm" \
    TKY_VERIFY_WASM_PROJECT="${lib.cleanSource ../examples/wasm_cm_demo/core_sync_app}" \
      "$stage_dir/bin/tky" --target-dir "$stage_dir/verify-wasm-build" test --no-sync --e2e "$PWD/tests/wasm_command_verify"

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    stage_dir="$TMPDIR/tky-build"
    share="$out/share/tsukuyomi"
    mkdir -p "$out/bin" "$out/libexec/tsukuyomi" "$share/std" "$share/bridges" "$share/wasm"

    install -Dm0644 ${./scripts/rolldown.config.mjs} "$share/scripts/rolldown.config.mjs"
    install -Dm0644 compiler/app_cli/webext_bundler.mjs "$share/compiler/app_cli/webext_bundler.mjs"
    install -Dm0644 ${../LICENSE} "$out/share/licenses/tsukuyomi/LICENSE"
    install -Dm0644 ${../THIRD_PARTY_NOTICES} "$out/share/licenses/tsukuyomi/THIRD_PARTY_NOTICES"
    cp -r std/. "$share/std/"
    cp -r bridges/. "$share/bridges/"
    if [ -f "$stage_dir/wasm/tky.wasm" ]; then
      install -m 0644 "$stage_dir/wasm/tky.wasm" "$share/wasm/tky.wasm"
    fi

    install -m 0755 "$stage_dir/bin/tky" "$out/libexec/tsukuyomi/tky"
    install -m 0755 "$stage_dir/bin/tkyx" "$out/libexec/tsukuyomi/tkyx"
    install -m 0755 "$stage_dir/bin/fsl-testgen-target-tky" "$out/bin/fsl-testgen-target-tky"

    for tool in tky tkyx; do
      makeWrapper "$out/libexec/tsukuyomi/$tool" "$out/bin/$tool" \
        --set-default TKY_BIN "$out/bin/tky" \
        --set-default TKY_ROLLDOWN "${rolldownCli}/bin/rolldown" \
        --set-default TKY_WASMTIME "${wasmtime}/bin/wasmtime" \
        --set-default TKY_EFFECT_ENTRY "${effectJs}/node_modules/effect/dist/index.js" \
        --set-default TKY_WASM_OPT "${binaryen}/bin/wasm-opt" \
        --set-default TKY_WASM_TOOLS "${wasm-tools}/bin/wasm-tools" \
        --set-default TKY_WAC "${wac-cli}/bin/wac" \
        --set-default TKY_WASM_COMPONENT_DIR "${wasmComponents}" \
        --set-default TKY_WASM_COMPONENT_MANIFEST "${wasmComponents}/manifest.sha256" \
        --set-default TKY_FSLC "${fsl}/bin/fslc" \
        --prefix PATH : "$out/bin:${toolPath}" \
        --set-default TKY_STD_DIR "$share/std" \
        --set-default TKY_IBEX_BRIDGE_DIR "${bridgeBundle}" \
        --set-default TKY_RT_INCLUDE_DIR "${bridgeBundle}/include" \
        --set-default TKY_RT_LIB_PATH "${bridgeBundle}/lib/libtky_rt.a" \
        --set-default TKY_NATIVE_LIB_DIR "${bridgeBundle}/lib" \
        ${lib.optionalString stdenv.hostPlatform.isDarwin ''--suffix NIX_LDFLAGS " " "-L${lib.getLib libiconv}/lib"''} \
        --set-default CC "${clang}/bin/clang" \
        --prefix PATH : "${clang}/bin" \
        --set-default TKY_REPO_ROOT "$share"
    done

    runHook postInstall
  '';

  passthru = {
    inherit
      bridgeBundle
      fixedPointCheck
      nativeTools
      seedWasm
      stageA
      wasmComponents
      ;
    bridges = bridgeBundle.passthru;
  };
  meta = {
    description = "Self-hosted functional language with typed effects, Perceus RC, formal proving, and M:N parallel fibers";
    homepage = "https://github.com/totto2727-org/tsukuyomi-lang";
    license = lib.licenses.mit;
    mainProgram = "tky";
    platforms = [
      "aarch64-darwin"
      "aarch64-linux"
      "x86_64-linux"
    ];
  };
}
