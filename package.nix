{
  lib,
  stdenv,
  fetchurl,
  rustPlatform,
  clang,
  cmake,
  pkg-config,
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
  enableIbexBridge ? false,
  ibexSrc ? null,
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
        base == "_build"
        || base == "target"
        || base == "node_modules"
        || base == ".git"
        || base == ".ael"
        || base == ".vite"
        || base == "states"
      );
  };

  tkyWorkspaceBridges = rustPlatform.buildRustPackage {
    pname = "tky-workspace-bridges";
    version = "0.3.0";
    src = cleanRoot;
    cargoLock = {
      lockFile = ./Cargo.lock;
    };
    nativeBuildInputs = [ clang ];
    # build.rs hardcodes /usr/bin/clang, which is absent in Nix sandboxes.
    postPatch = ''
      substituteInPlace crates/tky-runtime/build.rs \
        --replace-fail '"/usr/bin/clang"' '"${clang}/bin/clang"'
    '';
    doCheck = false;
    postInstall = ''
      mkdir -p "$out/lib" "$out/include"
      rt_archive="$(find target -path '*/release/build/tky-runtime-*/out/libtky_rt.a' | head -n 1)"
      test -n "$rt_archive"
      cp -f "$rt_archive" "$out/lib/libtky_rt.a"
      cl_archive="$(find target -path '*/release/libtky_cranelift_bridge.a' | head -n 1)"
      test -n "$cl_archive"
      cp -f "$cl_archive" "$out/lib/libtky_cranelift_bridge.a"
      cp -f crates/tky-cranelift-bridge/include/tky_cranelift_bridge.h "$out/include/"
    '';
  };

  tkySqliteBridge = rustPlatform.buildRustPackage {
    pname = "tky-sqlite-bridge";
    version = "0.1.0";
    src = lib.cleanSource ./crates/tky-sqlite-bridge;
    cargoLock = {
      lockFile = ./crates/tky-sqlite-bridge/Cargo.lock;
    };
    doCheck = false;
    postInstall = ''
      mkdir -p "$out/lib" "$out/include"
      sq_archive="$(find target -path '*/release/libtky_sqlite_bridge.a' | head -n 1)"
      test -n "$sq_archive"
      cp -f "$sq_archive" "$out/lib/libtky_sqlite_bridge.a"
      cp -f include/tky_sqlite_bridge.h "$out/include/"
    '';
  };

  tkyUiLayoutBridge = rustPlatform.buildRustPackage {
    pname = "tky-ui-layout-bridge";
    version = "0.1.0";
    src = lib.cleanSource ./crates/tky-ui-layout-bridge;
    cargoLock = {
      lockFile = ./crates/tky-ui-layout-bridge/Cargo.lock;
    };
    doCheck = false;
    postInstall = ''
      mkdir -p "$out/lib" "$out/include"
      ui_archive="$(find target -path '*/release/libtky_ui_layout_bridge.a' | head -n 1)"
      test -n "$ui_archive"
      cp -f "$ui_archive" "$out/lib/libtky_ui_layout_bridge.a"
      cp -f include/tky_ui_layout_bridge.h "$out/include/"
    '';
  };

  tkyWasmtimeBridge = rustPlatform.buildRustPackage {
    pname = "tky-wasmtime-bridge";
    version = "0.1.0";
    src = lib.cleanSource ./crates/tky-wasmtime-bridge;
    cargoLock = {
      lockFile = ./crates/tky-wasmtime-bridge/Cargo.lock;
    };
    doCheck = false;
    postInstall = ''
      mkdir -p "$out/lib" "$out/include"
      wt_archive="$(find target -path '*/release/libtky_wasmtime_bridge.a' | head -n 1)"
      test -n "$wt_archive"
      cp -f "$wt_archive" "$out/lib/libtky_wasmtime_bridge.a"
      cp -f include/tky_wasmtime_bridge.h "$out/include/"
    '';
  };

  tkyTlsBridge = rustPlatform.buildRustPackage {
    pname = "tky-tls-bridge";
    version = "0.1.0";
    src = lib.cleanSource ./crates/tky-tls-bridge;
    cargoLock = {
      lockFile = ./crates/tky-tls-bridge/Cargo.lock;
    };
    nativeBuildInputs = [
      cmake
      clang
      pkg-config
    ];
    dontUseCmakeConfigure = true;
    # Nixpkgs 26.05 sets AWS_LC_SYS_USE_SYSTEM=1 via setup hook; build aws-lc statically from source.
    preBuild = ''
      unset AWS_LC_SYS_USE_SYSTEM
    '';
    doCheck = false;
    postInstall = ''
      mkdir -p "$out/lib" "$out/include"
      tls_archive="$(find target -path '*/release/libtky_tls_bridge.a' | head -n 1)"
      test -n "$tls_archive"
      cp -f "$tls_archive" "$out/lib/libtky_tls_bridge.a"
      cp -f include/tky_tls_bridge.h "$out/include/"
    '';
  };

  tkyClipboardBridge = rustPlatform.buildRustPackage {
    pname = "tky-clipboard-bridge";
    version = "0.1.0";
    src = lib.cleanSource ./crates/tky-clipboard-bridge;
    cargoLock = {
      lockFile = ./crates/tky-clipboard-bridge/Cargo.lock;
    };
    doCheck = false;
    postInstall = ''
      mkdir -p "$out/lib" "$out/include"
      cb_archive="$(find target -path '*/release/libtky_clipboard_bridge.a' | head -n 1)"
      test -n "$cb_archive"
      cp -f "$cb_archive" "$out/lib/libtky_clipboard_bridge.a"
      cp -f include/tky_clipboard_bridge.h "$out/include/"
    '';
  };

  tkyUnkernelBridge = rustPlatform.buildRustPackage {
    pname = "tky-unkernel-bridge";
    version = "0.1.0";
    src = lib.cleanSource ./crates/tky-unkernel-bridge;
    cargoLock = {
      lockFile = ./crates/tky-unkernel-bridge/Cargo.lock;
    };
    nativeBuildInputs = [ clang ];
    doCheck = false;
    postInstall = ''
      mkdir -p "$out/lib" "$out/include"
      uk_archive="$(find target -path '*/release/libtky_unkernel_bridge.a' | head -n 1)"
      test -n "$uk_archive"
      cp -f "$uk_archive" "$out/lib/libtky_unkernel_bridge.a"
      cp -f include/tky_unkernel_bridge.h "$out/include/"
    '';
  };

  optionalIbexAttrs = lib.optionalAttrs (enableIbexBridge && ibexSrc != null) {
    ibexBridge = rustPlatform.buildRustPackage {
      pname = "tky-ibex-bridge";
      version = "0.1.0";
      src = lib.cleanSource ./crates/tky-ibex-bridge;
      cargoLock = {
        lockFile = ./crates/tky-ibex-bridge/Cargo.lock;
      };
      postPatch = ''
        substituteInPlace Cargo.toml \
          --replace-fail '../../_build/ibex' '${ibexSrc}'
      '';
      doCheck = false;
      postInstall = ''
        mkdir -p "$out/lib" "$out/include"
        ib_archive="$(find target -path '*/release/libtky_ibex.a' | head -n 1)"
        test -n "$ib_archive"
        cp -f "$ib_archive" "$out/lib/libtky_ibex.a"
        cp -f include/tky_ibex_bridge.h "$out/include/"
      '';
    };
  };

  linkExtraFlags = lib.optionals stdenv.hostPlatform.isLinux [
    "-ldl"
    "-lpthread"
    "-lm"
  ] ++ lib.optionals stdenv.hostPlatform.isDarwin [
    "-lpthread"
    "-lm"
  ];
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
  ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    mkdir -p target/release
    mkdir -p crates/tky-cranelift-bridge/target/release
    mkdir -p crates/tky-sqlite-bridge/target/release
    mkdir -p crates/tky-ui-layout-bridge/target/release
    mkdir -p crates/tky-wasmtime-bridge/target/release
    mkdir -p crates/tky-tls-bridge/target/release
    mkdir -p crates/tky-clipboard-bridge/target/release
    mkdir -p crates/tky-unkernel-bridge/target/release

    ln -sfn ${tkyWorkspaceBridges}/lib/libtky_rt.a target/release/libtky_rt.a
    ln -sfn ${tkyWorkspaceBridges}/bin/tky-cranelift-emit target/release/tky-cranelift-emit
    ln -sfn ${tkyWorkspaceBridges}/lib/libtky_cranelift_bridge.a crates/tky-cranelift-bridge/target/release/libtky_cranelift_bridge.a
    ln -sfn ${tkySqliteBridge}/lib/libtky_sqlite_bridge.a crates/tky-sqlite-bridge/target/release/libtky_sqlite_bridge.a
    ln -sfn ${tkyUiLayoutBridge}/lib/libtky_ui_layout_bridge.a crates/tky-ui-layout-bridge/target/release/libtky_ui_layout_bridge.a
    ln -sfn ${tkyWasmtimeBridge}/lib/libtky_wasmtime_bridge.a crates/tky-wasmtime-bridge/target/release/libtky_wasmtime_bridge.a
    ln -sfn ${tkyWasmtimeBridge}/bin/tky-wasmtime-run crates/tky-wasmtime-bridge/target/release/tky-wasmtime-run
    ln -sfn ${tkyTlsBridge}/lib/libtky_tls_bridge.a crates/tky-tls-bridge/target/release/libtky_tls_bridge.a
    ln -sfn ${tkyClipboardBridge}/lib/libtky_clipboard_bridge.a crates/tky-clipboard-bridge/target/release/libtky_clipboard_bridge.a
    ln -sfn ${tkyUnkernelBridge}/lib/libtky_unkernel_bridge.a crates/tky-unkernel-bridge/target/release/libtky_unkernel_bridge.a

    ${lib.optionalString (enableIbexBridge && ibexSrc != null) ''
      mkdir -p crates/tky-ibex-bridge/target/release
      ln -sfn ${optionalIbexAttrs.ibexBridge}/lib/libtky_ibex.a crates/tky-ibex-bridge/target/release/libtky_ibex.a
    ''}

    export TKY_STD_DIR="$PWD/std"
    export TKY_RT_INCLUDE_DIR="$PWD/crates/tky-runtime/csrc"
    export TKY_RT_LIB_PATH="${tkyWorkspaceBridges}/lib/libtky_rt.a"
    export TKY_CRANELIFT_EMIT_BIN="${tkyWorkspaceBridges}/bin/tky-cranelift-emit"
    export TKY_WASM_OPT="${binaryen}/bin/wasm-opt"
    export TKY_REPO_ROOT="$PWD"

    stage_dir="$TMPDIR/tky-build"
    mkdir -p "$stage_dir/bin" "$stage_dir/wasm"

    ${
      if seedWasm != null then
        ''
          ${tkyWasmtimeBridge}/bin/tky-wasmtime-run --print-stats --max-memory-mib 4096 ${seedWasm} -- emit-c "$PWD/cmd/tky" "$stage_dir/seed.c" 2>"$stage_dir/seed.log" || {
            cat "$stage_dir/seed.log" >&2
            exit 1
          }
          test -s "$stage_dir/seed.c"
          grep -E 'mode=core exit_code=0 .*live_allocations=0( |$)' "$stage_dir/seed.log"
          clang -std=c11 -O2 \
            -I "$TKY_RT_INCLUDE_DIR" \
            "$stage_dir/seed.c" \
            cmd/tky/preview.c \
            "$TKY_RT_LIB_PATH" \
            ${tkyUiLayoutBridge}/lib/libtky_ui_layout_bridge.a \
            ${tkyWasmtimeBridge}/lib/libtky_wasmtime_bridge.a \
            ${lib.concatStringsSep " " linkExtraFlags} \
            -o "$stage_dir/tky_stageA"
        ''
      else if seedC != null then
        ''
          clang -std=c11 -O2 \
            -I "$TKY_RT_INCLUDE_DIR" \
            ${seedC} \
            cmd/tky/preview.c \
            "$TKY_RT_LIB_PATH" \
            ${tkyUiLayoutBridge}/lib/libtky_ui_layout_bridge.a \
            ${tkyWasmtimeBridge}/lib/libtky_wasmtime_bridge.a \
            ${lib.concatStringsSep " " linkExtraFlags} \
            -o "$stage_dir/tky_stageA"
        ''
      else
        ''
          echo "error: Tsukuyomi pure sandbox builds require seedWasm (prebuilt tky.wasm) or seedC (C11 bootstrap stage file)." >&2
          echo "hint: supply a verified seedWasm or explicitly select seedC with seedWasm = null" >&2
          exit 1
        ''
    }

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

    "$stage_dir/bin/tky" build --no-cache --target wasm-core --release "$PWD/cmd/tky_wasm" -o "$stage_dir/wasm/tky.wasm"
    test -s "$stage_dir/wasm/tky.wasm"

    ${lib.optionalString stdenv.hostPlatform.isAarch64 ''
      # Cranelift can exceed the AArch64 branch range after release inlining.
      module="$stage_dir/wasm/tky.wasm"
      runner="${tkyWasmtimeBridge}/bin/tky-wasmtime-run"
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

    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    stage_dir="$TMPDIR/tky-build"
    share="$out/share/tsukuyomi"
    mkdir -p "$out/bin" "$out/libexec/tsukuyomi" "$share/std" "$share/bridges" "$share/wasm" "$share/crates"

    cp -r std/. "$share/std/"
    cp -r bridges/. "$share/bridges/"
    if [ -f "$stage_dir/wasm/tky.wasm" ]; then
      install -m 0644 "$stage_dir/wasm/tky.wasm" "$share/wasm/tky.wasm"
    fi

    mkdir -p "$share/crates/tky-runtime/csrc" "$share/crates/tky-runtime/lib"
    cp -r crates/tky-runtime/csrc/. "$share/crates/tky-runtime/csrc/"
    install -m 0644 ${tkyWorkspaceBridges}/lib/libtky_rt.a "$share/crates/tky-runtime/lib/libtky_rt.a"

    mkdir -p "$share/crates/tky-cranelift-bridge/include" "$share/crates/tky-cranelift-bridge/bin" "$share/crates/tky-cranelift-bridge/target/release"
    install -m 0644 ${tkyWorkspaceBridges}/include/tky_cranelift_bridge.h "$share/crates/tky-cranelift-bridge/include/"
    install -m 0755 ${tkyWorkspaceBridges}/bin/tky-cranelift-emit "$share/crates/tky-cranelift-bridge/bin/tky-cranelift-emit"
    install -m 0644 ${tkyWorkspaceBridges}/lib/libtky_cranelift_bridge.a "$share/crates/tky-cranelift-bridge/target/release/libtky_cranelift_bridge.a"

    mkdir -p "$share/crates/tky-sqlite-bridge/include" "$share/crates/tky-sqlite-bridge/target/release"
    install -m 0644 ${tkySqliteBridge}/include/tky_sqlite_bridge.h "$share/crates/tky-sqlite-bridge/include/"
    install -m 0644 ${tkySqliteBridge}/lib/libtky_sqlite_bridge.a "$share/crates/tky-sqlite-bridge/target/release/libtky_sqlite_bridge.a"

    mkdir -p "$share/crates/tky-ui-layout-bridge/include" "$share/crates/tky-ui-layout-bridge/target/release"
    install -m 0644 ${tkyUiLayoutBridge}/include/tky_ui_layout_bridge.h "$share/crates/tky-ui-layout-bridge/include/"
    install -m 0644 ${tkyUiLayoutBridge}/lib/libtky_ui_layout_bridge.a "$share/crates/tky-ui-layout-bridge/target/release/libtky_ui_layout_bridge.a"

    mkdir -p "$share/crates/tky-wasmtime-bridge/include" "$share/crates/tky-wasmtime-bridge/bin" "$share/crates/tky-wasmtime-bridge/target/release"
    install -m 0644 ${tkyWasmtimeBridge}/include/tky_wasmtime_bridge.h "$share/crates/tky-wasmtime-bridge/include/"
    install -m 0755 ${tkyWasmtimeBridge}/bin/tky-wasmtime-run "$share/crates/tky-wasmtime-bridge/bin/tky-wasmtime-run"
    install -m 0644 ${tkyWasmtimeBridge}/lib/libtky_wasmtime_bridge.a "$share/crates/tky-wasmtime-bridge/target/release/libtky_wasmtime_bridge.a"

    mkdir -p "$share/crates/tky-tls-bridge/include" "$share/crates/tky-tls-bridge/target/release"
    install -m 0644 ${tkyTlsBridge}/include/tky_tls_bridge.h "$share/crates/tky-tls-bridge/include/"
    install -m 0644 ${tkyTlsBridge}/lib/libtky_tls_bridge.a "$share/crates/tky-tls-bridge/target/release/libtky_tls_bridge.a"

    mkdir -p "$share/crates/tky-clipboard-bridge/include" "$share/crates/tky-clipboard-bridge/target/release"
    install -m 0644 ${tkyClipboardBridge}/include/tky_clipboard_bridge.h "$share/crates/tky-clipboard-bridge/include/"
    install -m 0644 ${tkyClipboardBridge}/lib/libtky_clipboard_bridge.a "$share/crates/tky-clipboard-bridge/target/release/libtky_clipboard_bridge.a"

    mkdir -p "$share/crates/tky-unkernel-bridge/include" "$share/crates/tky-unkernel-bridge/target/release"
    install -m 0644 ${tkyUnkernelBridge}/include/tky_unkernel_bridge.h "$share/crates/tky-unkernel-bridge/include/"
    install -m 0644 ${tkyUnkernelBridge}/lib/libtky_unkernel_bridge.a "$share/crates/tky-unkernel-bridge/target/release/libtky_unkernel_bridge.a"

    install -m 0755 "$stage_dir/bin/tky" "$out/libexec/tsukuyomi/tky"
    install -m 0755 "$stage_dir/bin/tkyx" "$out/libexec/tsukuyomi/tkyx"
    install -m 0755 "$stage_dir/bin/fsl-testgen-target-tky" "$out/bin/fsl-testgen-target-tky"
    install -m 0755 ${tkyWorkspaceBridges}/bin/tky-cranelift-emit "$out/bin/tky-cranelift-emit"
    install -m 0755 ${tkyWasmtimeBridge}/bin/tky-wasmtime-run "$out/bin/tky-wasmtime-run"

    makeWrapper "$out/libexec/tsukuyomi/tky" "$out/bin/tky" \
      --prefix PATH : "${binaryen}/bin" \
      --set-default TKY_STD_DIR "$share/std" \
      --set-default TKY_RT_INCLUDE_DIR "$share/crates/tky-runtime/csrc" \
      --set-default TKY_RT_LIB_PATH "$share/crates/tky-runtime/lib/libtky_rt.a" \
      --set-default TKY_CRANELIFT_EMIT_BIN "$share/crates/tky-cranelift-bridge/bin/tky-cranelift-emit" \
      --set-default TKY_REPO_ROOT "$share"

    makeWrapper "$out/libexec/tsukuyomi/tkyx" "$out/bin/tkyx" \
      --set-default TKY_BIN "$out/bin/tky" \
      --set-default TKY_STD_DIR "$share/std" \
      --set-default TKY_RT_INCLUDE_DIR "$share/crates/tky-runtime/csrc" \
      --set-default TKY_RT_LIB_PATH "$share/crates/tky-runtime/lib/libtky_rt.a" \
      --set-default TKY_CRANELIFT_EMIT_BIN "$share/crates/tky-cranelift-bridge/bin/tky-cranelift-emit" \
      --set-default TKY_REPO_ROOT "$share"

    runHook postInstall
  '';

  passthru = {
    bridges = {
      workspace = tkyWorkspaceBridges;
      sqlite = tkySqliteBridge;
      uiLayout = tkyUiLayoutBridge;
      wasmtime = tkyWasmtimeBridge;
      tls = tkyTlsBridge;
      clipboard = tkyClipboardBridge;
      unkernel = tkyUnkernelBridge;
    } // optionalIbexAttrs;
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
