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
  crate = name: ../crates + "/${name}";
  rust =
    name: archive:
    let
      runtime = name == "tky-runtime";
      workspace = runtime || name == "tky-cranelift-bridge";
      sibling = if runtime then "tky-cranelift-bridge" else "tky-runtime";
      embedded = name == "tky-ibex-bridge";
      tls = name == "tky-tls-bridge";
      dir = if name == "rust_helper" then ../examples/advanced_demo/rust_helper else crate name;
      binary =
        if name == "tky-cranelift-bridge" then
          "tky-cranelift-emit"
        else if name == "tky-wasmtime-bridge" then
          "tky-wasmtime-run"
        else
          null;
      prefix = lib.optionalString workspace "crates/${name}/";
    in
    rustPlatform.buildRustPackage {
      pname = name;
      version = "0.3.0";
      src =
        if workspace then
          lib.fileset.toSource {
            root = ../.;
            fileset = lib.fileset.unions [
              ../Cargo.toml
              ../Cargo.lock
              (lib.fileset.fromSource (lib.cleanSource dir))
              (crate sibling + "/Cargo.toml")
            ];
          }
        else
          lib.cleanSource dir;
      cargoLock.lockFile = if workspace then ../Cargo.lock else dir + "/Cargo.lock";
      nativeBuildInputs = [
        clang
      ]
      ++ lib.optionals tls [
        cmake
        pkg-config
      ];
      dontUseCmakeConfigure = true;
      # Keep the static archives self-contained, matching Cargo's bundled features.
      preBuild =
        lib.optionalString tls "unset AWS_LC_SYS_USE_SYSTEM"
        + lib.optionalString (name == "tky-sqlite-bridge") "unset LIBSQLITE3_SYS_USE_PKG_CONFIG";
      postPatch =
        lib.optionalString workspace ''
          # Cargo reads every workspace manifest even with -p.
          mkdir -p crates/${sibling}/src
          touch crates/${sibling}/src/lib.rs
        ''
        + lib.optionalString embedded ''
          cp -R ${lib.cleanSource ../crates/tky-runtime} ./runtime
          chmod -R u+w runtime
          substituteInPlace runtime/Cargo.toml \
            --replace-fail 'version.workspace = true' 'version = "0.3.0"' \
            --replace-fail 'edition.workspace = true' 'edition = "2021"'
          substituteInPlace Cargo.toml \
            --replace-fail '../../_build/ibex' '${ibex}' \
            --replace-fail '../tky-runtime' './runtime'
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
        ${lib.optionalString (binary != null) ''
          mkdir -p "$out/bin"
          install -m755 "$(find target -path '*/release/${binary}' -print -quit)" "$out/bin/"
        ''}
        ${lib.optionalString runtime ''cp ${prefix}csrc/* "$out/include/"''}
        ${lib.optionalString (
          !runtime && name != "rust_helper"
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
        cp ${../crates/tky-runtime/csrc/tky_rt.h} include/tky_rt.h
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
    cranelift = rust "tky-cranelift-bridge" "libtky_cranelift_bridge.a";
    sqlite = rust "tky-sqlite-bridge" "libtky_sqlite_bridge.a";
    uiLayout = rust "tky-ui-layout-bridge" "libtky_ui_layout_bridge.a";
    wasmtime = rust "tky-wasmtime-bridge" "libtky_wasmtime_bridge.a";
    tls = rust "tky-tls-bridge" "libtky_tls_bridge.a";
    clipboard = rust "tky-clipboard-bridge" "libtky_clipboard_bridge.a";
    unkernel = rust "tky-unkernel-bridge" "libtky_unkernel_bridge.a";
    ibex = rust "tky-ibex-bridge" "libtky_ibex.a";
    rustHelper = rust "rust_helper" "librust_helper.a";
    preview = object ../cmd/tky/preview.c null;
    guestSys = object ../std/sandbox_guest_driver/guest_sys.c null;
    nativeHelper = object ../examples/advanced_demo/native_helper.c null;
    go = object ../bridges/go/csrc/tky_go_bridge.c ../bridges/go/include/tky_go_bridge.h;
    kotlin = object ../bridges/kotlin/csrc/tky_jni_bridge.c ../bridges/kotlin/csrc/tky_jni_bridge.h;
    swift = object ../bridges/swift/csrc/tky_swift_bridge.c ../bridges/swift/include/tky_swift_bridge.h;
  };
in
symlinkJoin {
  name = "tsukuyomi-bridges";
  paths = builtins.attrValues parts;
  passthru = parts;
}
