{
  lib,
  stdenv,
  rustPlatform,
  fetchzip,
  clang,
  zig,
  findutils,
  runCommand,
  callPackage,
  llvmPackages_23,
  hermeticLlvm ? callPackage ./packages/hermetic-llvm-noclang.nix { },
}:
let
  ibexSource = fetchzip {
    url = "https://codeload.github.com/expo/ibex/tar.gz/df84f720a958faaaaff78c425be40b92bf6266e7";
    extension = "tar.gz";
    hash = "sha256-IRCQ7tsgpgmHzULyfzyOif0wtR1coIIficLYhFPBmt0=";
  };
  arFmt = if stdenv.hostPlatform.isDarwin then "darwin" else "gnu";
  stripArchive = archive: ''
    a="$out/lib/${archive}"
    if [ -f "$a" ]; then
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
      llvm-ar --format="${arFmt}" rcsD "$a" @"$work/objs.txt"
      rm -rf "$work"
    fi
  '';
  crate = name: ../toolchain/crates + "/${name}";
  rust =
    name: archive:
    let
      embedded = name == "tky-ibex-bridge";
      wasmtimeBridge = name == "tky-wasmtime-bridge";
      dir = crate name;
    in
    rustPlatform.buildRustPackage {
      pname = name;
      version = "0.3.0";
      src = lib.cleanSource dir;
      cargoLock.lockFile = dir + "/Cargo.lock";
      nativeBuildInputs = [
        clang
        findutils
        hermeticLlvm
      ];
      dontUseCmakeConfigure = true;
      preBuild = ''
        export CARGO_PROFILE_RELEASE_LTO=false
        export RUSTFLAGS="''${RUSTFLAGS:+$RUSTFLAGS }-C linker-plugin-lto -C embed-bitcode=yes"
      '';
      postPatch =
        lib.optionalString embedded ''
          substituteInPlace Cargo.toml \
            --replace-fail '../../_build/ibex' '${ibexSource}'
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
      dontStrip = true;
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/lib" "$out/include"
        install -m644 "$(find target -path '*/release/${archive}' -print -quit)" "$out/lib/${archive}"
        cp include/*.h "$out/include/"
        ${stripArchive archive}
        runHook postInstall
      '';
    };
  zigArch = stdenv.hostPlatform.parsed.cpu.name;
  zigTarget =
    if stdenv.hostPlatform.isDarwin then
      "${zigArch}-macos.${stdenv.hostPlatform.darwinMinVersion or "14.0"}"
    else
      "${zigArch}-linux-${if stdenv.hostPlatform.isMusl then "musl" else "gnu"}";
  zigAbiObject =
    source: header:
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
        printf '#include "%s"\n' '${baseNameOf header}' > abi_check.h
        unset NIX_CFLAGS_COMPILE NIX_CFLAGS_LINK NIX_LDFLAGS
        zig translate-c -j1 -target ${zigTarget} -lc -Iinclude abi_check.h > c_abi.zig
        cat > abi_entry.zig <<'ENTRY_EOF'
        const impl = @import("impl");
        const c_abi = @import("c_abi");
        pub const panic = impl.panic;
        comptime {
            _ = impl;
            impl.assertCAbi(c_abi);
        }
        ENTRY_EOF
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
          -target ${zigTarget} \
          ${name}.zig -femit-bin=${name}.o
      '';
      installPhase = ''
        mkdir -p "$out/lib" "$out/include"
        cp ${name}.o "$out/lib/"
        ${lib.optionalString (header != null) ''cp include/${baseNameOf header} "$out/include/"''}
      '';
    };
  runtime = stdenv.mkDerivation {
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
        -target ${zigTarget} \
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
      # ReleaseSmall keeps size-constrained bodies through opt. The hermetic LLVM
      # has no llvm-dis, so round-trip with opt -S. Drop minsize/optsize and the
      # single EnableSplitLTOUnit flag, then rebuild the ThinLTO summary so
      # -O2 callers can inline the runtime.
      "${hermeticLlvm}/bin/opt" -S -passes=verify libtky_rt_wasm32.bc -o libtky_rt_wasm32.ll
      sed -E \
        -e 's/(^|[^[:alnum:]_])minsize([^[:alnum:]_]|$)/\1\2/g' \
        -e 's/(^|[^[:alnum:]_])optsize([^[:alnum:]_]|$)/\1\2/g' \
        -e '/!"EnableSplitLTOUnit"/d' \
        -e '/^!llvm.module.flags = !\{![0-9]+\}$/d' \
        libtky_rt_wasm32.ll > libtky_rt_wasm32.nostamp.ll
      "${hermeticLlvm}/bin/llvm-as" libtky_rt_wasm32.nostamp.ll -o libtky_rt_wasm32.plain.bc
      "${hermeticLlvm}/bin/opt" --thinlto-bc libtky_rt_wasm32.plain.bc -o libtky_rt_wasm32.bc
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
  go = zigObject ../toolchain/bridges/go/csrc/tky_go_bridge.zig ../toolchain/bridges/go/include/tky_go_bridge.h;
  kotlin = zigObject ../toolchain/bridges/kotlin/csrc/tky_jni_bridge.zig ../toolchain/bridges/kotlin/csrc/tky_jni_bridge.h;
  swift = zigObject ../toolchain/bridges/swift/csrc/tky_swift_bridge.zig ../toolchain/bridges/swift/include/tky_swift_bridge.h;
  preview = zigAbiObject ../toolchain/cmd/tky/preview.zig ../toolchain/cmd/tky/preview.h;
  llvm_inproc = zigAbiObject ../toolchain/compiler/llvm_inproc/tky_llvm_inproc.zig ../toolchain/compiler/llvm_inproc/tky_llvm_inproc.h;
  llvm_thinlto =
    let
      shlibExt = stdenv.hostPlatform.extensions.sharedLibrary;
      llvmDev = lib.getDev llvmPackages_23.libllvm;
      llvmLib = lib.getLib llvmPackages_23.libllvm;
    in
    stdenv.mkDerivation {
      pname = "tky-llvm-thinlto";
      version = "0.3.0";
      dontUnpack = true;
      dontConfigure = true;
      buildPhase = ''
        runHook preBuild
        "$CXX" -std=c++17 -O2 -shared -fPIC \
          -I"${llvmDev}/include" \
          ${../toolchain/compiler/llvm_inproc/tky_llvm_thinlto.cpp} \
          -L"${llvmLib}/lib" -Wl,-rpath,"${llvmLib}/lib" -lLLVM \
          -o "libtky_llvm_thinlto${shlibExt}"
        runHook postBuild
      '';
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/lib"
        install -m 0755 "libtky_llvm_thinlto${shlibExt}" "$out/lib/libtky_llvm_thinlto${shlibExt}"
        runHook postInstall
      '';
    };
  wasmtime = rust "tky-wasmtime-bridge" "libtky_wasmtime_bridge.a";
  ibex = rust "tky-ibex-bridge" "libtky_ibex.a";
  coreRuntimeBundle = runCommand "tsukuyomi-core-runtime" { } ''
    mkdir -p "$out/lib" "$out/include"
    ${lib.concatMapStringsSep "\n"
      (p: ''
        if [ -d "${p}/lib" ]; then cp -RL "${p}/lib/." "$out/lib/"; fi
        if [ -d "${p}/include" ]; then cp -RL "${p}/include/." "$out/include/"; fi
      '')
      [
        runtime
        go
        kotlin
        swift
      ]
    }
  '';
in
{
  inherit
    runtime
    go
    kotlin
    swift
    preview
    llvm_inproc
    llvm_thinlto
    wasmtime
    ibex
    coreRuntimeBundle
    ;
  inherit ibexSource;
}
