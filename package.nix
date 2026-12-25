{
  lib,
  stdenv,
  requireFile,
  callPackage,
  clang,
  mold,
  libiconv,
  makeWrapper,
  wasmtime,
  binaryen,
  esbuild,
  fsl ? callPackage ./nix/packages/fsl.nix { },
  fsl-testgen ? callPackage ./nix/packages/fsl-testgen.nix { },
  ael ? callPackage ./nix/packages/ael.nix { },
  wasm-tools,
  commandBinaryen ? binaryen,
  effectJs ? (callPackage ./nix/javascript.nix { }).effect,
  python3,
  # TODO: Use the immutable URL and mirror after both published digests match.
  seedWasm ? requireFile {
    # Local tsukuyomi-wasm 4390a743c8d7c5c19b55e22c363c43e134bfe333 public/v/0.3.0-cm.b4b926e35585/tky.wasm
    name = "tky-command.wasm";
    meta.license = lib.licenses.mit;
    message = "The Command is unpublished. Supply the verified local seed as described in BOOTSTRAP.md.";
    hash = "sha256-d4batRK7xuEo3nbTg/TU2jPTN0WkoftSe7qvH8Taur0=";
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
            "examples"
            "std"
            "tky.mod"
            "tools"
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

  bridgeBundle = callPackage ./nix/bridges.nix { };
  useMold =
    stdenv.buildPlatform.isLinux
    && stdenv.hostPlatform.isLinux
    && stdenv.buildPlatform.config == stdenv.hostPlatform.config;
  moldTools = lib.optional useMold mold;
  toolPath = lib.makeBinPath (
    [
      binaryen
      wasmtime
      fsl
      fsl-testgen
      ael
    ]
    ++ moldTools
  );
  linkExtraFlags =
    lib.optional useMold "-fuse-ld=mold"
    ++ lib.optionals stdenv.hostPlatform.isLinux [
      "-ldl"
      "-lpthread"
      "-lm"
    ]
    ++ lib.optionals stdenv.hostPlatform.isDarwin [
      "-lpthread"
      "-lm"
    ];
  buildEnv = ''
    export HOME="$TMPDIR" TKY_CACHE_DIR="$TMPDIR/tky-cache" CC="${clang}/bin/clang"
    export TKY_STD_DIR="$PWD/std"
    export TKY_NATIVE_LIB_DIR="${bridgeBundle}/lib"
    export TKY_IBEX_BRIDGE_DIR="${bridgeBundle}"
    export TKY_RT_INCLUDE_DIR="${bridgeBundle}/include"
    export TKY_RT_LIB_PATH="$TKY_NATIVE_LIB_DIR/libtky_rt.a"
    export TKY_FIBER_STACK_KB=65536
    export TKY_WASM_OPT="${binaryen}/bin/wasm-opt"
    export TKY_REPO_ROOT="$PWD"

    stage_dir="$TMPDIR/tky-build"
  '';
  nativeTools = stdenv.mkDerivation {
    pname = "tsukuyomi-native";
    version = "0.3.0";
    # Match collectFiles in compiler/pkg/pkg.tky. Keep the complete std tree
    # in the distribution below and the full Git snapshot in nix/tasks.nix.
    src = lib.cleanSourceWith {
      src = cleanRoot;
      filter =
        path: type:
        type != "regular" || !(lib.hasSuffix "_test.tky" path || lib.hasSuffix "_wbtest.tky" path);
    };

    nativeBuildInputs = [ clang wasmtime wasm-tools ] ++ moldTools;

    ${if stdenv.hostPlatform.isLinux then "postPatch" else null} = ''
      bash ${./nix/linux-tools.sh}
    '';

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/bin"

      export stage_dir
      bash ${./nix/bootstrap-command.sh} "${seedWasm}" "${stdenv.hostPlatform.config}"
      mv "$stage_dir/bin/tky" "$stage_dir/tky_stageA"
      mkdir -p "$stage_dir/stageB" "$stage_dir/stageC"
      "$stage_dir/tky_stageA" build --no-cache --backend c --release "$PWD/cmd/tky" -o "$stage_dir/stageB/tky"
      "$stage_dir/stageB/tky" build --no-cache --backend c --release "$PWD/cmd/tky" -o "$stage_dir/stageC/tky"
      "$stage_dir/stageB/tky" emit-c "$PWD/cmd/tky" "$stage_dir/stageB.c"
      "$stage_dir/stageC/tky" emit-c "$PWD/cmd/tky" "$stage_dir/stageC.c"
      for suffix in .c /tky; do
        b="$stage_dir/stageB$suffix"
        c="$stage_dir/stageC$suffix"
        test -s "$b"
        test "$(sha256sum < "$b")" = "$(sha256sum < "$c")"
        cmp "$b" "$c"
        sha256sum "$b" "$c"
      done
      install -m 0755 "$stage_dir/stageC/tky" "$stage_dir/bin/tky.tmp"
      mv "$stage_dir/bin/tky.tmp" "$stage_dir/bin/tky"

      "$stage_dir/bin/tky" emit-c cmd/tkyx "$stage_dir/tkyx.c"
      clang -std=c11 -O2 \
        -I "$TKY_RT_INCLUDE_DIR" \
        "$stage_dir/tkyx.c" \
        "$TKY_RT_LIB_PATH" \
        ${lib.concatStringsSep " " linkExtraFlags} \
        -o "$stage_dir/bin/tkyx"

      "$stage_dir/bin/tky" emit-c tools/fsl_testgen_target_tky "$stage_dir/fsl_testgen_target_tky.c"
      clang -std=c11 -O2 \
        -I "$TKY_RT_INCLUDE_DIR" \
        "$stage_dir/fsl_testgen_target_tky.c" \
        "$TKY_RT_LIB_PATH" \
        ${lib.concatStringsSep " " linkExtraFlags} \
        -o "$stage_dir/bin/fsl-testgen-target-tky"

      runHook postBuild
    '';
    installPhase = ''
      mkdir -p "$out"
      cp -R "$TMPDIR/tky-build/bin" "$out/bin"
    '';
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
    "$stage_dir/bin/tky" build --no-cache --target wasm-cm "$PWD/cmd/tky_wasm" -o "$stage_dir/raw.wasm"
    ${python3}/bin/python3 ${./scripts/wasm_cm/optimize.py} "$stage_dir/raw.wasm" "$stage_dir/wasm/tky.wasm" ${commandBinaryen}/bin/wasm-opt
    bash ${./scripts/test_wasm_command_leak.sh} "$stage_dir/wasm/tky.wasm"
    bash ${./nix/verify-wasm.sh} "$stage_dir/wasm/tky.wasm" "$PWD/examples/wasm_cm_demo/core_sync_app"

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    stage_dir="$TMPDIR/tky-build"
    share="$out/share/tsukuyomi"
    mkdir -p "$out/bin" "$out/libexec/tsukuyomi" "$share/std" "$share/bridges" "$share/wasm"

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
        --set-default TKY_ESBUILD "${esbuild}/bin/esbuild" \
        --set-default TKY_WASMTIME "${wasmtime}/bin/wasmtime" \
        --set-default TKY_EFFECT_ENTRY "${effectJs}/node_modules/effect/dist/index.js" \
        --set-default TKY_WASM_OPT "${binaryen}/bin/wasm-opt" \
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
    inherit bridgeBundle nativeTools seedWasm;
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
