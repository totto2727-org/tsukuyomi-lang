{
  lib,
  stdenv,
  rustPlatform,
  fetchzip,
  clang,
  cmake,
  pkg-config,
  jdk_headless,
  symlinkJoin,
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
      runtime = name == "tky-runtime";
      embedded = name == "tky-ibex-bridge";
      uiLayout = name == "tky-ui-layout-bridge";
      wasmtimeBridge = name == "tky-wasmtime-bridge";
      awsLc = name == "tky-tls-bridge" || name == "tky-crypto-bridge";
      dir = if name == "rust_helper" then ../examples/advanced_demo/rust_helper else crate name;
      prefix = lib.optionalString runtime "crates/${name}/";
    in
    rustPlatform.buildRustPackage {
      pname = name;
      version = "0.3.0";
      src =
        if runtime then
          lib.fileset.toSource {
            root = ../toolchain;
            fileset = lib.fileset.unions [
              ../toolchain/Cargo.toml
              ../toolchain/Cargo.lock
              (lib.fileset.fromSource (lib.cleanSource dir))
            ];
          }
        else
          lib.cleanSource dir;
      cargoLock.lockFile = if runtime then ../toolchain/Cargo.lock else dir + "/Cargo.lock";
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
        lib.optionalString awsLc "unset AWS_LC_SYS_USE_SYSTEM\n"
        + lib.optionalString (name == "tky-sqlite-bridge") "unset LIBSQLITE3_SYS_USE_PKG_CONFIG\n"
        + lib.optionalString (name == "tky-compress-bridge") "unset ZSTD_SYS_USE_PKG_CONFIG\n";
      postPatch =
        lib.optionalString embedded ''
          cp -R ${lib.cleanSource ../toolchain/crates/tky-runtime} ./runtime
          chmod -R u+w runtime
          substituteInPlace runtime/Cargo.toml \
            --replace-fail 'version.workspace = true' 'version = "0.3.0"' \
            --replace-fail 'edition.workspace = true' 'edition = "2021"'
          substituteInPlace Cargo.toml \
            --replace-fail '../../_build/ibex' '${ibex}' \
            --replace-fail '../tky-runtime' './runtime'
        ''
        + lib.optionalString uiLayout ''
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
        install -m644 "$(find target -path '*/release/${lib.optionalString runtime "build/tky-runtime-*/out/"}${archive}' -print -quit)" "$out/lib/${archive}"
        ${lib.optionalString runtime ''cp ${prefix}csrc/* "$out/include/"''}
        ${lib.optionalString (
          !runtime && name != "rust_helper" && name != "tky-crypto-bridge"
        ) ''cp ${prefix}include/*.h "$out/include/"''}
        runHook postInstall
      '';
    };
  object =
    source: header:
    let
      name = lib.removeSuffix ".c" (baseNameOf source);
      jni = name == "tky_jni_bridge";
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
        cp ${../toolchain/crates/tky-runtime/csrc/tky_ibsl.h} include/tky_ibsl.h
        cp ${../toolchain/crates/tky-runtime/csrc/tky_foreign.h} include/tky_foreign.h
        $CC -std=c11 -O2 -fPIC -Iinclude \
          ${lib.optionalString jni "-I${jdk_headless}/include -I${jdk_headless}/include/${if stdenv.hostPlatform.isDarwin then "darwin" else "linux"}"} \
          -c ${source} -o ${name}.o
      '';
      installPhase = ''
        mkdir -p "$out/lib" "$out/include"
        cp ${name}.o "$out/lib/"
        ${lib.optionalString (header != null) ''cp include/${baseNameOf header} "$out/include/"''}
      '';
    };
  parts = {
    runtime = rust "tky-runtime" "libtky_rt.a";
    sqlite = rust "tky-sqlite-bridge" "libtky_sqlite_bridge.a";
    uiLayout = rust "tky-ui-layout-bridge" "libtky_ui_layout_bridge.a";
    wasmtime = rust "tky-wasmtime-bridge" "libtky_wasmtime_bridge.a";
    crypto = rust "tky-crypto-bridge" "libtky_crypto_bridge.a";
    compress = rust "tky-compress-bridge" "libtky_compress_bridge.a";
    tls = rust "tky-tls-bridge" "libtky_tls_bridge.a";
    clipboard = rust "tky-clipboard-bridge" "libtky_clipboard_bridge.a";
    unkernel = rust "tky-unkernel-bridge" "libtky_unkernel_bridge.a";
    ibex = rust "tky-ibex-bridge" "libtky_ibex.a";
    rustHelper = rust "rust_helper" "librust_helper.a";
    preview = object ../toolchain/cmd/tky/preview.c null;
    guestSys = object ../toolchain/std/sandbox_guest_driver/guest_sys.c null;
    nativeHelper = object ../examples/advanced_demo/native_helper.c null;
    go = object ../toolchain/bridges/go/csrc/tky_go_bridge.c ../toolchain/bridges/go/include/tky_go_bridge.h;
    kotlin = object ../toolchain/bridges/kotlin/csrc/tky_jni_bridge.c ../toolchain/bridges/kotlin/csrc/tky_jni_bridge.h;
    swift = object ../toolchain/bridges/swift/csrc/tky_swift_bridge.c ../toolchain/bridges/swift/include/tky_swift_bridge.h;
  };
in
symlinkJoin {
  name = "tsukuyomi-bridges";
  paths = builtins.attrValues parts;
  passthru = parts // { ibexSource = ibex; };
}
