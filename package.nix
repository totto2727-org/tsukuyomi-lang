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
  wasm-tools,
  seedWasm ? fetchurl {
    name = "tky-0.3.0-seed.c67cf0f75a8d.wasm";
    urls = [
      "https://tsukuyomi-wasm.totto2727.dev/v/0.3.0-seed.c67cf0f75a8d/tky.wasm"
      "https://raw.githubusercontent.com/totto2727-org/tsukuyomi-wasm/b7d6bc967bb91246967304e251c6c19e89a51e0c/public/v/0.3.0-seed.c67cf0f75a8d/tky.wasm"
    ];
    hash = "sha256-k4CPzNwM48ySYZQfwSBTq4e3aVzq8eC4lRfhHGkyxzs=";
  },
  seedC ? null,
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
        path == toString ./package.nix
        || path == toString ./nix
        || base == "_build"
        || base == "target"
        || base == "node_modules"
        || base == ".git"
        || base == ".ael"
        || base == ".vite"
        || base == "states"
      );
  };

  bridgeBundle = callPackage ./nix/bridges.nix { };
  useMold =
    stdenv.buildPlatform.isLinux
    && stdenv.hostPlatform.isLinux
    && stdenv.buildPlatform.config == stdenv.hostPlatform.config;
  moldTools = lib.optional useMold mold;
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
    export TKY_WASMTIME_RUN_BIN="${bridgeBundle}/bin/tky-wasmtime-run"
    export TKY_WASM_OPT="${binaryen}/bin/wasm-opt"
    export TKY_REPO_ROOT="$PWD"

    stage_dir="$TMPDIR/tky-build"
  '';
  nativeTools = stdenv.mkDerivation {
    pname = "tsukuyomi-native";
    version = "0.3.0";
    src = cleanRoot;

    nativeBuildInputs = [ clang ] ++ moldTools;

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/bin"

      compile_stage_a() {
        clang -std=c11 -O0 -I "$TKY_RT_INCLUDE_DIR" "$stage_dir/compiler.c" \
          "$TKY_NATIVE_LIB_DIR/preview.o" "$TKY_RT_LIB_PATH" \
          "$TKY_NATIVE_LIB_DIR/libtky_ui_layout_bridge.a" \
          "$TKY_NATIVE_LIB_DIR/libtky_wasmtime_bridge.a" \
          ${lib.concatStringsSep " " linkExtraFlags} -o "$stage_dir/bin/tky"
      }
      ${
        if seedWasm != null then
          ''
            "$TKY_WASMTIME_RUN_BIN" --print-stats --max-memory-mib 4096 ${seedWasm} -- emit-c "$PWD/cmd/tky" "$stage_dir/compiler.c" 2>"$stage_dir/seed.log" || {
              cat "$stage_dir/seed.log" >&2
              exit 1
            }
            test -s "$stage_dir/compiler.c"
            grep -E 'mode=core exit_code=0 .*live_allocations=0( |$)' "$stage_dir/seed.log"
          ''
        else if seedC != null then
          ''
            cp ${seedC} "$stage_dir/compiler.c"
          ''
        else
          throw "Tsukuyomi needs seedWasm or seedC"
      }
      compile_stage_a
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
  ] ++ moldTools;

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    ${buildEnv}
    mkdir -p "$stage_dir/bin" "$stage_dir/wasm"

    cp ${nativeTools}/bin/* "$stage_dir/bin/"
    "$stage_dir/bin/tky" build --no-cache --target wasm-core --release "$PWD/cmd/tky_wasm" -o "$stage_dir/wasm/tky.wasm"
    test -s "$stage_dir/wasm/tky.wasm"

    ${lib.optionalString stdenv.hostPlatform.isAarch64 ''
      # Wasmtime’s Cranelift backend can exceed the AArch64 branch range after release inlining.
      module="$stage_dir/wasm/tky.wasm"
      runner="$TKY_WASMTIME_RUN_BIN"
      if ! "$runner" "$module" -- --version 2>"$stage_dir/wasm.log"; then
        cat "$stage_dir/wasm.log" >&2
        grep -Fq 'aarch64/inst/' "$stage_dir/wasm.log" || exit 1
        grep -Fq 'pc_rel <= self.max_pos_range()' "$stage_dir/wasm.log" || exit 1
        "$TKY_WASM_OPT" --enable-simd --enable-multivalue --enable-tail-call \
          --enable-bulk-memory --enable-sign-ext --enable-mutable-globals \
          --reorder-functions-by-name "$module" -o "$module.tmp"
        "$runner" "$module.tmp" -- --version
        mv "$module.tmp" "$module"
      fi
    ''}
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
    install -m 0755 ${bridgeBundle}/bin/tky-wasmtime-run "$out/bin/tky-wasmtime-run"

    for tool in tky tkyx; do
      makeWrapper "$out/libexec/tsukuyomi/$tool" "$out/bin/$tool" \
        --set-default TKY_BIN "$out/bin/tky" \
        --prefix PATH : "${lib.makeBinPath ([ binaryen ] ++ moldTools)}" \
        --set-default TKY_STD_DIR "$share/std" \
        --set-default TKY_IBEX_BRIDGE_DIR "${bridgeBundle}" \
        --set-default TKY_RT_INCLUDE_DIR "${bridgeBundle}/include" \
        --set-default TKY_RT_LIB_PATH "${bridgeBundle}/lib/libtky_rt.a" \
        --set-default TKY_WASMTIME_RUN_BIN "${bridgeBundle}/bin/tky-wasmtime-run" \
        --set-default TKY_NATIVE_LIB_DIR "${bridgeBundle}/lib" \
        ${lib.optionalString stdenv.hostPlatform.isDarwin ''--suffix NIX_LDFLAGS " " "-L${lib.getLib libiconv}/lib"''} \
        --set-default CC "${clang}/bin/clang" \
        --prefix PATH : "${clang}/bin:${bridgeBundle}/bin" \
        --set-default TKY_REPO_ROOT "$share"
    done

    runHook postInstall
  '';

  passthru = {
    inherit bridgeBundle;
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
