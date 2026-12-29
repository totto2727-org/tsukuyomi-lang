{
  lib,
  stdenv,
  rustPlatform,
  fetchzip,
  clang,
  cmake,
  pkg-config,
  zig,
  runCommand,
  callPackage,
  hermeticLlvm ? callPackage ./packages/hermetic-llvm-noclang.nix { },
}:
let
  ibex = fetchzip {
    url = "https://codeload.github.com/expo/ibex/tar.gz/df84f720a958faaaaff78c425be40b92bf6266e7";
    extension = "tar.gz";
    hash = "sha256-IRCQ7tsgpgmHzULyfzyOif0wtR1coIIficLYhFPBmt0=";
  };
  crate = name: ../toolchain/crates + "/${name}";
  rust =
    name: archive:
    let
      embedded = name == "tky-ibex-bridge";
      uiOffscreen = name == "tky-ui-offscreen-bridge";
      wasmtimeBridge = name == "tky-wasmtime-bridge";
      awsLc = name == "tky-tls-bridge" || name == "tky-crypto-bridge";
      dir = if name == "rust_helper" then ../examples/advanced_demo/rust_helper else crate name;
    in
    rustPlatform.buildRustPackage {
      pname = name;
      version = "0.3.0";
      src = lib.cleanSource dir;
      cargoLock.lockFile = dir + "/Cargo.lock";
      nativeBuildInputs = [
        clang
      ]
      ++ lib.optionals awsLc [
        cmake
        pkg-config
      ];
      dontUseCmakeConfigure = true;
      # Keep the static archives self-contained, matching Cargo's bundled features.
      preBuild =
        ''
          export CARGO_PROFILE_RELEASE_LTO=false
          export RUSTFLAGS="''${RUSTFLAGS:+$RUSTFLAGS }-C linker-plugin-lto -C embed-bitcode=yes"
        ''
        + lib.optionalString awsLc "unset AWS_LC_SYS_USE_SYSTEM\n"
        + lib.optionalString (name == "tky-sqlite-bridge") "unset LIBSQLITE3_SYS_USE_PKG_CONFIG\n"
        + lib.optionalString (name == "tky-compress-bridge") "unset ZSTD_SYS_USE_PKG_CONFIG\n";
      postPatch =
        lib.optionalString embedded ''
          substituteInPlace Cargo.toml \
            --replace-fail '../../_build/ibex' '${ibex}'
        ''
        + lib.optionalString uiOffscreen ''
          cp -R ${lib.cleanSource ../toolchain/crates/tky-offscreen-core} ./tky-offscreen-core
          chmod -R u+w tky-offscreen-core
          substituteInPlace tky-offscreen-core/Cargo.toml \
            --replace-fail '[workspace]' ""
          substituteInPlace Cargo.toml \
            --replace-fail '../tky-offscreen-core' './tky-offscreen-core'
        ''
        + lib.optionalString wasmtimeBridge ''
          mkdir -p wit
          cp ${../toolchain/wit/check-plugin.wit} wit/check-plugin.wit
          substituteInPlace src/plugin_sandbox.rs \
            --replace-fail '../../wit/check-plugin.wit' 'wit/check-plugin.wit'
        '';
      cargoBuildFlags = [
        "-p"
        name
      ];
      doCheck = false;
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/lib" "$out/include"
        install -m644 "$(find target -path '*/release/${archive}' -print -quit)" "$out/lib/${archive}"
        ${lib.optionalString (
          name != "rust_helper" && name != "tky-crypto-bridge"
        ) ''cp include/*.h "$out/include/"''}
        runHook postInstall
      '';
    };
  object =
    source: header:
    let
      name = lib.removeSuffix ".c" (baseNameOf source);
    in
    stdenv.mkDerivation {
      pname = name;
      version = "0.3.0";
      dontUnpack = true;
      dontConfigure = true;
      buildPhase = ''
        mkdir -p include
        ${lib.optionalString (header != null) "cp ${header} include/${baseNameOf header}"}
        cp ${../toolchain/crates/tky-runtime/csrc/tky_rt.h} include/tky_rt.h
        cp ${../toolchain/crates/tky-runtime/csrc/tky_rt_inline.h} include/tky_rt_inline.h
        cp ${../toolchain/crates/tky-runtime/csrc/tky_ibsl.h} include/tky_ibsl.h
        cp ${../toolchain/crates/tky-runtime/csrc/tky_foreign.h} include/tky_foreign.h
        $CC -std=c11 -O2 -fPIC -ffunction-sections -fdata-sections -Iinclude -c ${source} -o ${name}.o
      '';
      installPhase = ''
        mkdir -p "$out/lib" "$out/include"
        cp ${name}.o "$out/lib/"
        ${lib.optionalString (header != null) ''cp include/${baseNameOf header} "$out/include/"''}
      '';
    };
  zigArch = if stdenv.hostPlatform.isAarch64 then "aarch64" else "x86_64";
  zigTarget =
    if stdenv.hostPlatform.isDarwin then
      "${zigArch}-macos.${stdenv.hostPlatform.darwinMinVersion or "14.0"}"
    else
      "${zigArch}-linux-${if stdenv.hostPlatform.isMusl then "musl" else "gnu"}";
  zigAbiObject =
    source: header: includeTkyRt:
    let
      name = lib.removeSuffix ".zig" (baseNameOf source);
    in
    stdenv.mkDerivation {
      pname = name;
      version = "0.3.0";
      dontUnpack = true;
      dontConfigure = true;
      dontUseZigBuild = true;
      dontUseZigCheck = true;
      nativeBuildInputs = [ zig ];
      buildPhase = ''
        export HOME="$TMPDIR"
        export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
        export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
        mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" include
        cp ${header} include/${baseNameOf header}
        cp ${source} ${name}.zig
        ${lib.optionalString (name == "guest_sys") "cp ${../toolchain/std/sandbox_guest_driver/guest_request.zig} guest_request.zig"}
        ${lib.optionalString includeTkyRt ''
          cp ${../toolchain/crates/tky-runtime/csrc/tky_rt.h} include/tky_rt.h
          cp ${../toolchain/crates/tky-runtime/csrc/tky_rt_inline.h} include/tky_rt_inline.h
          cp ${../toolchain/crates/tky-runtime/csrc/tky_ibsl.h} include/tky_ibsl.h
          cp ${../toolchain/crates/tky-runtime/csrc/tky_foreign.h} include/tky_foreign.h
          cat > abi_check.h <<'EOF'
          #include <stdatomic.h>
          #define _Atomic
          #include "tky_rt.h"
          #include "${baseNameOf header}"
          EOF
        ''}
        ${lib.optionalString (!includeTkyRt) ''
          printf '#include "%s"\n' '${baseNameOf header}' > abi_check.h
        ''}
        unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS
        zig translate-c -j1 -target ${zigTarget} -lc -Iinclude abi_check.h > c_abi.zig
        cat > abi_entry.zig <<'EOF'
        const impl = @import("impl");
        const c_abi = @import("c_abi");
        pub const panic = impl.panic;
        comptime {
            _ = impl;
            impl.assertCAbi(c_abi);
        }
        EOF
        zig build-obj -j1 -target ${zigTarget} -mcpu=baseline -O ReleaseSmall -fno-unwind-tables -fstrip -ffunction-sections -fdata-sections -fPIC -lc \
          --dep impl --dep c_abi \
          -Mroot=abi_entry.zig \
          -Mimpl=${name}.zig \
          -Mc_abi=c_abi.zig \
          -femit-bin=${name}.o
      '';
      installPhase = ''
        mkdir -p "$out/lib" "$out/include"
        cp ${name}.o "$out/lib/"
        cp include/${baseNameOf header} "$out/include/"
      '';
    };
  zigObject =
    source: header:
    let
      name = lib.removeSuffix ".zig" (baseNameOf source);
      darwin = stdenv.hostPlatform.isDarwin;
    in
    stdenv.mkDerivation {
      pname = name;
      version = "0.3.0";
      dontUnpack = true;
      dontConfigure = true;
      dontUseZigBuild = true;
      dontUseZigCheck = true;
      nativeBuildInputs = [ zig ];
      buildPhase = ''
        export HOME="$TMPDIR"
        export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
        export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
        mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR" include
        ${lib.optionalString (header != null) "cp ${header} include/${baseNameOf header}"}
        cp ${source} ${name}.zig
        unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS
        zig build-obj -j1 -O ReleaseSmall -fno-unwind-tables -fstrip -ffunction-sections -fdata-sections -fPIC -lc -mcpu=baseline \
          ${lib.optionalString darwin "-target ${zigTarget}"} \
          ${name}.zig -femit-bin=${name}.o
      '';
      installPhase = ''
        mkdir -p "$out/lib" "$out/include"
        cp ${name}.o "$out/lib/"
        ${lib.optionalString (header != null) ''cp include/${baseNameOf header} "$out/include/"''}
      '';
    };
  runtimeLib = stdenv.mkDerivation {
    pname = "tky-runtime";
    version = "0.3.0";
    src = lib.fileset.toSource {
      root = ../toolchain/crates/tky-runtime;
      fileset = lib.fileset.unions [
        ../toolchain/crates/tky-runtime/zig
        ../toolchain/crates/tky-runtime/csrc
      ];
    };
    nativeBuildInputs = [
      zig
      hermeticLlvm
    ];
    dontConfigure = true;
    dontUseZigBuild = true;
    dontUseZigCheck = true;
    buildPhase = ''
      runHook preBuild
      export HOME="$TMPDIR"
      export ZIG_GLOBAL_CACHE_DIR="$TMPDIR/zig-global-cache"
      export ZIG_LOCAL_CACHE_DIR="$TMPDIR/zig-local-cache"
      mkdir -p "$ZIG_GLOBAL_CACHE_DIR" "$ZIG_LOCAL_CACHE_DIR"
      unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS
      zig build-obj -O ReleaseFast -mcpu=baseline -lc -fPIC -fno-unwind-tables -fstrip -ffunction-sections -fdata-sections \
        ${lib.optionalString stdenv.hostPlatform.isDarwin "-target ${zigTarget}"} \
        -j"''${NIX_BUILD_CORES:-1}" \
        --name tky_rt -femit-llvm-bc=libtky_rt.raw.bc -fno-emit-bin zig/root.zig
      "${hermeticLlvm}/bin/opt" -passes="default<O2>" --thinlto-bc libtky_rt.raw.bc -o libtky_rt.bc
      zig build-obj -target wasm32-freestanding -mcpu=generic+simd128+tail_call+bulk_memory+nontrapping_fptoint+sign_ext \
        -O ReleaseSmall -fno-stack-check -fno-unwind-tables -fstrip -ffunction-sections -fdata-sections \
        -j"''${NIX_BUILD_CORES:-1}" \
        --name tky_rt_wasm32 -femit-llvm-bc=libtky_rt_wasm32.raw.bc -fno-emit-bin zig/root.zig
      "${hermeticLlvm}/bin/opt" -passes="default<O2>" --thinlto-bc \
        -mtriple=wasm32-unknown-unknown \
        -mattr=+tail-call,+simd128,+bulk-memory,+nontrapping-fptoint,+sign-ext \
        libtky_rt_wasm32.raw.bc -o libtky_rt_wasm32.bc
      runHook postBuild
    '';
    installPhase = ''
      runHook preInstall
      mkdir -p "$out/lib" "$out/include"
      install -m644 libtky_rt.bc "$out/lib/libtky_rt.bc"
      install -m644 libtky_rt_wasm32.bc "$out/lib/libtky_rt_wasm32.bc"
      cp csrc/*.h "$out/include/"
      runHook postInstall
    '';
  };
  parts = {
    runtime = runtimeLib;
    sqlite = rust "tky-sqlite-bridge" "libtky_sqlite_bridge.a";
    uiLayout = rust "tky-ui-layout-bridge" "libtky_ui_layout_bridge.a";
    uiOffscreen = rust "tky-ui-offscreen-bridge" "libtky_ui_offscreen_bridge.a";
    wasmtime = rust "tky-wasmtime-bridge" "libtky_wasmtime_bridge.a";
    crypto = rust "tky-crypto-bridge" "libtky_crypto_bridge.a";
    compress = rust "tky-compress-bridge" "libtky_compress_bridge.a";
    tls = rust "tky-tls-bridge" "libtky_tls_bridge.a";
    clipboard = rust "tky-clipboard-bridge" "libtky_clipboard_bridge.a";
    treesitter = rust "tky-treesitter-bridge" "libtky_treesitter_bridge.a";
    git = rust "tky-git-bridge" "libtky_git_bridge.a";
    unkernel = rust "tky-unkernel-bridge" "libtky_unkernel_bridge.a";
    ibex = rust "tky-ibex-bridge" "libtky_ibex.a";
    rustHelper = rust "rust_helper" "librust_helper.a";
    preview = zigAbiObject ../toolchain/cmd/tky/preview.zig ../toolchain/cmd/tky/preview.h false;
    guestSys = zigAbiObject ../toolchain/std/sandbox_guest_driver/guest_sys.zig ../toolchain/std/sandbox_guest_driver/guest_sys.h true;
    hotReload = zigAbiObject ../toolchain/std/hot_reload/hot_reload_native.zig ../toolchain/std/hot_reload/hot_reload_native.h true;
    nativeHelper = object ../examples/advanced_demo/native_helper.c null;
    go = zigObject ../toolchain/bridges/go/csrc/tky_go_bridge.zig ../toolchain/bridges/go/include/tky_go_bridge.h;
    kotlin = zigObject ../toolchain/bridges/kotlin/csrc/tky_jni_bridge.zig ../toolchain/bridges/kotlin/csrc/tky_jni_bridge.h;
    swift = zigObject ../toolchain/bridges/swift/csrc/tky_swift_bridge.zig ../toolchain/bridges/swift/include/tky_swift_bridge.h;
  };
in
runCommand "tsukuyomi-bridges"
  {
    nativeBuildInputs = [ hermeticLlvm ];
    passthru = parts // {
      ibexSource = ibex;
    };
  }
  ''
    mkdir -p "$out/lib" "$out/include"
    ${lib.concatMapStringsSep "\n" (p: ''
      if [ -d "${p}/lib" ]; then cp -RL "${p}/lib/." "$out/lib/"; fi
      if [ -d "${p}/include" ]; then cp -RL "${p}/include/." "$out/include/"; fi
    '') (builtins.attrValues parts)}
    chmod -R u+w "$out"
    ar_fmt="${if stdenv.hostPlatform.isDarwin then "darwin" else "gnu"}"
    for a in "$out"/lib/*.a; do
      [ -f "$a" ] || continue
      work="$(mktemp -d)"
      mkdir -p "$work/x" "$work/dup"
      llvm-ar t "$a" > "$work/members.txt"
      awk '{ c[$0]++; lines[NR]=$0 } END { for (i=1; i<=NR; i++) { m=lines[i]; if (c[m]>1) { s[m]++; print s[m] "\t" m } else { print "0\t" m } } }' "$work/members.txt" > "$work/plan.tsv"
      : > "$work/uniq.txt"
      while IFS=$'\t' read -r occ m; do
        [ -n "$m" ] || continue
        if [ "$occ" = "0" ]; then
          printf '%s\n' "$m" >> "$work/uniq.txt"
        else
          llvm-ar xN "$occ" --output="$work/dup" "$a" "$m"
          mv "$work/dup/$m" "$work/x/__dup''${occ}__$m"
        fi
      done < "$work/plan.tsv"
      if [ -s "$work/uniq.txt" ]; then
        xargs -d '\n' -n 64 -r llvm-ar x --output="$work/x" "$a" < "$work/uniq.txt"
      fi
      for m in "$work/x/"*; do
        [ -f "$m" ] || continue
        hdr="$(od -An -tx1 -N4 "$m" | tr -d ' \n')"
        if [ "$hdr" != "4243c0de" ] && [ "$hdr" != "dec0170b" ]; then
          llvm-strip --strip-debug "$m" 2>/dev/null || true
        fi
      done
      rm -f "$a"
      find "$work/x" -maxdepth 1 -type f | LC_ALL=C sort > "$work/objs.txt"
      llvm-ar --format="$ar_fmt" rcsD "$a" @"$work/objs.txt"
      rm -rf "$work"
    done
  ''
