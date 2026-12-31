{
  lib,
  stdenv,
  fetchurl,
  callPackage,
  libiconv,
  makeWrapper,
  findutils,
  wasmtime,
  fsl ? callPackage ../nix/packages/fsl.nix { },
  fsl-testgen ? callPackage ../nix/packages/fsl-testgen.nix { },
  ael ? callPackage ../nix/packages/ael.nix { },
  wasm-tools,
  wac-cli,
  runCommand,
  hermeticLlvm ? callPackage ../nix/packages/hermetic-llvm-noclang.nix { },
  wasiCommandAdapter ? callPackage ../nix/packages/wasi-preview1-adapter.nix { },
  coreBridges ? callPackage ../nix/bridges.nix { inherit hermeticLlvm; },
  stdBridges ? callPackage ./std/bridges.nix {
    inherit hermeticLlvm;
    tkyRuntimeHeaders = ./crates/tky-runtime/csrc;
  },
  wasmComponents ? callPackage ./std/wasm-components.nix { },
  stdFlakeRef ? "github:totto2727-org/tsukuyomi-lang?dir=toolchain/std",
  coreFlakeRef ? "github:totto2727-org/tsukuyomi-lang",
  zstd,
  seedWasm ? fetchurl {
    name = "tky-command.wasm.zst";
    urls = [
      "https://tsukuyomi-wasm.totto2727.dev/v/0.6.0-queue.a5250737ea54/tky.wasm.zst"
      "https://raw.githubusercontent.com/totto2727-org/tsukuyomi-wasm/aaebe039eb469ce16b7acc5d0c805b255bb3700d/public/v/0.6.0-queue.a5250737ea54/tky.wasm.zst"
    ];
    hash = "sha256-LtHk7qtSEakYS3W++d8lV+fctkWphwN3f5T27ptxKNk=";
  },
  rawWasmSha256 ? "c38427fc693b4ff58949494d28f91f6295b30ca5dc44f0ff319d8806ef693f13",
}:
let
  seedUrls =
    if builtins.isAttrs seedWasm then
      (seedWasm.urls or (lib.optional (seedWasm ? url) seedWasm.url))
    else
      [ ];
  seedIsZst =
    lib.hasSuffix ".wasm.zst" (baseNameOf (toString seedWasm))
    || lib.any (u: lib.hasSuffix ".wasm.zst" (toString u)) seedUrls;
  validRawWasmSha256 =
    builtins.isString rawWasmSha256
    && builtins.match "^[0-9a-fA-F]{64}$" rawWasmSha256 != null;
  expectedRawWasmSha256 =
    if !seedIsZst then
      if rawWasmSha256 == null then
        null
      else if validRawWasmSha256 then
        lib.toLower rawWasmSha256
      else
        throw "toolchain/package.nix: rawWasmSha256 must be a 64-character hex SHA-256 digest when provided"
    else if validRawWasmSha256 then
      lib.toLower rawWasmSha256
    else
      throw "toolchain/package.nix: compressed .wasm.zst seed requires a 64-character hex rawWasmSha256 (fail-closed)";
  seedWasmFile =
    if seedIsZst then
      stdenv.mkDerivation {
        pname = "tsukuyomi-seed-wasm-unpacked";
        version = "0.3.0";
        dontUnpack = true;
        dontConfigure = true;
        dontFixup = true;
        nativeBuildInputs = [ (lib.getBin zstd) ];
        buildPhase = ''
          runHook preBuild
          zstd -dc -- "${seedWasm}" > tky-command.wasm
          test -s tky-command.wasm
          actual="$(sha256sum tky-command.wasm | awk '{print $1}')"
          if [ "$actual" != "${expectedRawWasmSha256}" ]; then
            echo "ERROR: decompressed .wasm.zst seed SHA-256 mismatch: expected ${expectedRawWasmSha256}, got $actual" >&2
            exit 1
          fi
          runHook postBuild
        '';
        installPhase = ''
          install -m 0644 tky-command.wasm "$out"
        '';
      }
    else
      seedWasm;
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
        || path == toString ./std/bridges
        || lib.hasPrefix ((toString ./std/bridges) + "/") path
        || path == toString ./std/wasm-components
        || lib.hasPrefix ((toString ./std/wasm-components) + "/") path
        || path == toString ./std/nix
        || lib.hasPrefix ((toString ./std/nix) + "/") path
        || path == toString ./std/flake.nix
        || path == toString ./std/flake.lock
        || path == toString ./std/bridges.nix
        || path == toString ./std/wasm-components.nix
      );
  };

  coreRuntimeBundle = coreBridges.coreRuntimeBundle;
  compilerBuildBridges = runCommand "tsukuyomi-compiler-build-bridges" { } ''
    mkdir -p "$out/lib" "$out/include"
    ${lib.concatMapStringsSep "\n" (p: ''
      if [ -d "${p}/lib" ]; then cp -RL "${p}/lib/." "$out/lib/"; fi
      if [ -d "${p}/include" ]; then cp -RL "${p}/include/." "$out/include/"; fi
    '') [
      coreRuntimeBundle
      coreBridges.wasmtime
      coreBridges.preview
      stdBridges.crypto
      stdBridges.compress
      stdBridges.sqlite
      stdBridges.hot_reload
    ]}
  '';
  isDarwin = stdenv.hostPlatform.isDarwin;
  isLinux = stdenv.hostPlatform.isLinux;
  darwinArch = if stdenv.hostPlatform.isAarch64 then "arm64" else "x86_64";
  darwinMinVer = stdenv.hostPlatform.darwinMinVersion or "14.0";
  linuxEmul = if stdenv.hostPlatform.isAarch64 then "aarch64linux" else "elf_x86_64";
  toolPath = lib.makeBinPath [
    hermeticLlvm
    wasmtime
    wasm-tools
    wac-cli
    fsl
    fsl-testgen
    ael
  ];
  platformLlvmEnv =
    if isDarwin then
      ''
        export TKY_APPLE_SDK="${hermeticLlvm.appleSdk}"
        export TKY_MACOS_MIN_VER="${darwinMinVer}"
      ''
    else
      ''
        export TKY_LINUX_GLIBC_LIB_DIR="${hermeticLlvm.glibcLibDir}"
        export TKY_LINUX_CRT_DIR="${hermeticLlvm.gccCrtDir}"
        export TKY_LINUX_GCC_LIB_DIR="${hermeticLlvm.gccLibDir}"
        export TKY_LINUX_DYNAMIC_LINKER="${hermeticLlvm.dynamicLinker}"
      '';
  buildEnv = ''
    export HOME="$TMPDIR" TKY_CACHE_DIR="$TMPDIR/tky-cache"
    unset CC CXX TKY_WASM_OPT || true
    export TKY_STD_DIR="$PWD/std"
    export TKY_NATIVE_LIB_DIR="${compilerBuildBridges}/lib"
    export TKY_RT_INCLUDE_DIR="${compilerBuildBridges}/include"
    export TKY_RT_LIB_PATH="$TKY_NATIVE_LIB_DIR/libtky_rt.bc"
    export TKY_LLVM_RT_BC="$TKY_NATIVE_LIB_DIR/libtky_rt.bc"
    export TKY_LLVM_WASM_RT_BC="$TKY_NATIVE_LIB_DIR/libtky_rt_wasm32.bc"
    export TKY_LLVM_BIN_DIR="${hermeticLlvm}/bin"
    export TKY_LLVM_SANITIZER_RT_DIR="${hermeticLlvm.sanitizerRtDir}"
    export TKY_WASM_TOOLS="${wasm-tools}/bin/wasm-tools"
    export TKY_WAC="${wac-cli}/bin/wac"
    export TKY_WASMTIME="${wasmtime}/bin/wasmtime"
    export TKY_WASI_COMMAND_ADAPTER="${wasiCommandAdapter}"
    export TKY_FIBER_STACK_KB=65536
    export TKY_JOBS="''${TKY_JOBS:-''${NIX_BUILD_CORES:-1}}"
    export TKY_REPO_ROOT="$PWD"
    export TKY_NO_AUTO_NIX=1
    ${platformLlvmEnv}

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
    nativeBuildInputs = [
      hermeticLlvm
      wasmtime
      wasm-tools
      findutils
    ];

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/bin" "$stage_dir/units" "$stage_dir/objs" "$stage_dir/bridge/lib" "$stage_dir/bridge/include"

      ${lib.optionalString (!seedIsZst && expectedRawWasmSha256 != null) ''
        actual_raw_sha="$(sha256sum "${seedWasmFile}" | awk '{print $1}')"
        if [ "$actual_raw_sha" != "${expectedRawWasmSha256}" ]; then
          echo "ERROR: uncompressed seed SHA-256 mismatch: expected ${expectedRawWasmSha256}, got $actual_raw_sha" >&2
          exit 1
        fi
      ''}
      wasm-tools validate "${seedWasmFile}"
      # The bridge bundle uses absolute symlinks outside its own preopen.
      cp -L "$TKY_NATIVE_LIB_DIR"/* "$stage_dir/bridge/lib/"
      cp -L "$TKY_RT_INCLUDE_DIR"/* "$stage_dir/bridge/include/"
      wasmtime run -W component-model=y,tail-call=y,simd=y,max-memory-size=4294967296,max-wasm-stack=16777216,async-stack-size=33554432 \
        --dir "$PWD::/src" --dir "$stage_dir/bridge::/bridge" --dir "$stage_dir/bin::/out" \
        --env TKY_STD_DIR=/src/std --env TKY_REPO_ROOT=/src --env "TKY_TRIPLE=${stdenv.hostPlatform.config}" \
        --env TKY_NATIVE_LIB_DIR=/bridge/lib --env TKY_RT_INCLUDE_DIR=/bridge/include \
        --env TKY_RT_LIB_PATH=/bridge/lib/libtky_rt.bc --env TKY_NO_AUTO_NIX=1 \
        "${seedWasmFile}" lang llvm emit --out-dir /out/units --triple "${stdenv.hostPlatform.config}" --emit-link-args /out/link.args /src/cmd/tky
      test -s "$stage_dir/bin/units/units.list"

      export stage_dir
      export LLVM_BIN="${hermeticLlvm}/bin"
      export HOST_TRIPLE="${stdenv.hostPlatform.config}"
      export PIC_FLAG="${lib.optionalString isLinux "-relocation-model=pic"}"
      xargs -P "$TKY_JOBS" -I{} bash -c '
        ll="$1"
        [ -n "$ll" ] || exit 0
        host_ll="$stage_dir/bin/''${ll#/out/}"
        base="$(basename "$host_ll" .ll)"
        bc="$stage_dir/objs/''${base}.bc"
        obj="$stage_dir/objs/''${base}.o"
        "$LLVM_BIN/llvm-as" -o "$bc" "$host_ll"
        "$LLVM_BIN/llc" -filetype=obj -O0 $PIC_FLAG --function-sections --data-sections -mtriple="$HOST_TRIPLE" -o "$obj" "$bc"
      ' _ {} < "$stage_dir/bin/units/units.list"

      objs=()
      while IFS= read -r ll || [[ -n "$ll" ]]; do
        [ -n "$ll" ] || continue
        host_ll="$stage_dir/bin/''${ll#/out/}"
        base="$(basename "$host_ll" .ll)"
        objs+=("$stage_dir/objs/''${base}.o")
      done < "$stage_dir/bin/units/units.list"

      "$LLVM_BIN/llc" -filetype=obj -O0 $PIC_FLAG --function-sections --data-sections -mtriple="$HOST_TRIPLE" -o "$stage_dir/objs/rt.o" "$stage_dir/bridge/lib/libtky_rt.bc"

      link_args=()
      while IFS= read -r arg || [[ -n "$arg" ]]; do
        [ -n "$arg" ] || continue
        case "$arg" in
          /bridge/lib/libtky_rt.bc) arg="$stage_dir/objs/rt.o" ;;
          /bridge/*) arg="$stage_dir/bridge/''${arg#/bridge/}" ;;
          /src/*) arg="$PWD/''${arg#/src/}" ;;
          -lpthread) continue ;;
        esac
        link_args+=("$arg")
      done < "$stage_dir/bin/link.args"

      ${
        if isDarwin then
          ''
            "$LLVM_BIN/ld64.lld" -arch "${darwinArch}" -platform_version macos "${darwinMinVer}" "${darwinMinVer}" \
              -dynamic -syslibroot "${hermeticLlvm.appleSdk}" -L"${hermeticLlvm.appleSdk}/usr/lib" \
              --lto-O0 -dead_strip \
              "''${objs[@]}" "''${link_args[@]}" \
              "${hermeticLlvm.appleSdk}/usr/lib/libSystem.tbd" \
              -o "$stage_dir/bin/tky"
          ''
        else
          ''
            "$LLVM_BIN/ld.lld" -m "${linuxEmul}" -z noexecstack --eh-frame-hdr -pie \
              --dynamic-linker "${hermeticLlvm.dynamicLinker}" \
              -L"${hermeticLlvm.glibcLibDir}" -L"${hermeticLlvm.gccLibDir}" -L"${hermeticLlvm.gccCrtDir}" \
              -rpath "${hermeticLlvm.glibcLibDir}:${hermeticLlvm.gccLibDir}" \
              "${hermeticLlvm.glibcLibDir}/Scrt1.o" "${hermeticLlvm.glibcLibDir}/crti.o" "${hermeticLlvm.gccCrtDir}/crtbeginS.o" \
              --lto-O0 --gc-sections \
              "''${objs[@]}" "''${link_args[@]}" \
              --as-needed -lpthread -lm -ldl -lgcc_s -lgcc -lc --no-as-needed \
              "${hermeticLlvm.gccCrtDir}/crtendS.o" "${hermeticLlvm.glibcLibDir}/crtn.o" \
              -o "$stage_dir/bin/tky"
          ''
      }
      rm -rf "$stage_dir/bin/units" "$stage_dir/bin/link.args" "$stage_dir/objs"

      runHook postBuild
    '';
    installPhase = ''
      mkdir -p "$out/bin"
      install -m 0755 "$TMPDIR/tky-build/bin/tky" "$out/bin/tky"
    '';
    # Bootstrap -O0 Stage A build; keep unstripped.
    dontStrip = true;
  };
  nativeTools = stdenv.mkDerivation {
    pname = "tsukuyomi-native";
    version = "0.3.0";
    src = nativeSrc;
    nativeBuildInputs = [ hermeticLlvm ];

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/bin"

      TKY_CACHE_DIR="$TMPDIR/tky-cache-stageA" "${stageA}/bin/tky" build --no-cache "$PWD/cmd/tky" -o "$stage_dir/bin/tky-boot"
      export TKY_CACHE_DIR="$TMPDIR/tky-cache-release"
      "$stage_dir/bin/tky-boot" build --release "$PWD/cmd/tky" -o "$stage_dir/bin/tky.tmp"
      rm "$stage_dir/bin/tky-boot"
      mv "$stage_dir/bin/tky.tmp" "$stage_dir/bin/tky"

      "$stage_dir/bin/tky" build --release "$PWD/cmd/tkyx" -o "$stage_dir/bin/tkyx"
      "$stage_dir/bin/tky" build --release "$PWD/cmd/fsl_testgen_target_tky" -o "$stage_dir/bin/fsl-testgen-target-tky"

      runHook postBuild
    '';
    installPhase = ''
      mkdir -p "$out"
      cp -R "$TMPDIR/tky-build/bin" "$out/bin"
    '';
    # Release builds perform deterministic linker-time GC/strip via ld.lld / ld64.lld.
    dontStrip = true;
  };
  fixedPointCheck = stdenv.mkDerivation {
    pname = "tsukuyomi-fixed-point-check";
    version = "0.3.0";
    src = nativeSrc;
    nativeBuildInputs = [ hermeticLlvm ];

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      ${buildEnv}
      mkdir -p "$stage_dir/stageB" "$stage_dir/stageC" "$stage_dir/stageD"

      "${stageA}/bin/tky" build --no-cache "$PWD/cmd/tky" -o "$stage_dir/stageB/tky"
      "$stage_dir/stageB/tky" build --no-cache --release "$PWD/cmd/tky" -o "$stage_dir/stageC/tky"
      "$stage_dir/stageC/tky" build --no-cache --release "$PWD/cmd/tky" -o "$stage_dir/stageD/tky"
      "$stage_dir/stageC/tky" lang llvm emit "$PWD/cmd/tky" "$stage_dir/stageC.ll"
      "$stage_dir/stageD/tky" lang llvm emit "$PWD/cmd/tky" "$stage_dir/stageD.ll"
      "${hermeticLlvm}/bin/llvm-as" -o "$stage_dir/stageC.bc" < "$stage_dir/stageC.ll"
      "${hermeticLlvm}/bin/llvm-as" -o "$stage_dir/stageD.bc" < "$stage_dir/stageD.ll"
      for suffix in .ll .bc /tky; do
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
    dontStrip = true;
  };
in
stdenv.mkDerivation {
  pname = "tsukuyomi";
  version = "0.3.0";
  src = cleanRoot;
  nativeBuildInputs = [
    hermeticLlvm
    makeWrapper
    wasmtime
    wasm-tools
    wac-cli
  ];

  dontConfigure = true;

  buildPhase = ''
    runHook preBuild

    ${buildEnv}
    mkdir -p "$stage_dir/bin" "$stage_dir/wasm"

    cp ${nativeTools}/bin/* "$stage_dir/bin/"
    TKY_WASM_COMPONENT_DIR="${wasmComponents.compress}" \
    TKY_WASM_COMPONENT_MANIFEST="${wasmComponents.compress}/manifest.sha256" \
      "$stage_dir/bin/tky" build --no-cache --release --target wasm-cm "$PWD/cmd/tky_wasm" -o "$stage_dir/wasm/tky.wasm"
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
        --set-default TKY_WASMTIME "${wasmtime}/bin/wasmtime" \
        --set-default TKY_WASM_TOOLS "${wasm-tools}/bin/wasm-tools" \
        --set-default TKY_WAC "${wac-cli}/bin/wac" \
        --set-default TKY_WASI_COMMAND_ADAPTER "${wasiCommandAdapter}" \
        --set-default TKY_LLVM_BIN_DIR "${hermeticLlvm}/bin" \
        --set-default TKY_LLVM_SANITIZER_RT_DIR "${hermeticLlvm.sanitizerRtDir}" \
        --set-default TKY_FSLC "${fsl}/bin/fslc" \
        --prefix PATH : "$out/bin:${toolPath}" \
        --set-default TKY_STD_DIR "$share/std" \
        --set-default TKY_STD_FLAKE_REF "${stdFlakeRef}" \
        --set-default TKY_CORE_FLAKE_REF "${coreFlakeRef}" \
        --set-default TKY_RT_INCLUDE_DIR "${coreRuntimeBundle}/include" \
        --set-default TKY_RT_LIB_PATH "${coreRuntimeBundle}/lib/libtky_rt.bc" \
        --set-default TKY_LLVM_RT_BC "${coreRuntimeBundle}/lib/libtky_rt.bc" \
        --set-default TKY_LLVM_WASM_RT_BC "${coreRuntimeBundle}/lib/libtky_rt_wasm32.bc" \
        --set-default TKY_NATIVE_LIB_DIR "${coreRuntimeBundle}/lib" \
        ${lib.optionalString isDarwin ''--set-default TKY_APPLE_SDK "${hermeticLlvm.appleSdk}" --set-default TKY_MACOS_MIN_VER "${darwinMinVer}" --suffix NIX_LDFLAGS " " "-L${lib.getLib libiconv}/lib"''} \
        ${lib.optionalString isLinux ''--set-default TKY_LINUX_GLIBC_LIB_DIR "${hermeticLlvm.glibcLibDir}" --set-default TKY_LINUX_CRT_DIR "${hermeticLlvm.gccCrtDir}" --set-default TKY_LINUX_GCC_LIB_DIR "${hermeticLlvm.gccLibDir}" --set-default TKY_LINUX_DYNAMIC_LINKER "${hermeticLlvm.dynamicLinker}"''} \
        --set-default TKY_REPO_ROOT "$share"
    done

    runHook postInstall
  '';

  passthru = {
    inherit
      compilerBuildBridges
      coreBridges
      coreRuntimeBundle
      fixedPointCheck
      hermeticLlvm
      nativeTools
      seedIsZst
      seedWasm
      seedWasmFile
      stageA
      stdBridges
      wasiCommandAdapter
      wasmComponents
      ;
    rawWasmSha256 = expectedRawWasmSha256;
    bridges = coreBridges;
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
