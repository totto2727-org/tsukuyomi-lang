# Clang-free hermetic-llvm 23.1.8 package for Tsukuyomi.
# Fixes the three defects in upstream hermetic-llvm-unwrapped-23.1.8:
#   1. Omits clang/clang++/cc/c++ (never ships a clang-backed llvm-as shim).
#   2. Replaces missing llvm-as/opt/llc with real LLVM IR binaries.
#   3. Replaces broken multicall llvm-link/llvm-size symlinks with real binaries.
{
  lib,
  stdenvNoCC,
  fetchurl,
  zstd,
  gnutar,
  llvmPackages_23,
  autoPatchelfHook ? null,
  stdenv ? null,
  glibc ? null,
  apple-sdk ? null,
  zlib ? null,
  libxml2 ? null,
  irTools ? null,
  irToolsSource ? "nixpkgs",
}:
let
  sources = builtins.fromJSON (builtins.readFile ./hermetic-llvm-sources.json);
  system = stdenvNoCC.hostPlatform.system;
  isDarwin = stdenvNoCC.hostPlatform.isDarwin;
  isLinux = stdenvNoCC.hostPlatform.isLinux;

  srcInfo =
    sources.hermeticLlvm.${system}
      or (throw "hermetic-llvm-noclang: unsupported platform '${system}'");

  unwrapped = stdenvNoCC.mkDerivation {
    pname = "hermetic-llvm-noclang-unwrapped";
    version = sources.llvmVersion;

    src = fetchurl {
      name = srcInfo.asset;
      url = srcInfo.url;
      hash = srcInfo.sri;
    };

    nativeBuildInputs = [
      zstd
      gnutar
    ];

    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    dontFixup = true; # Preserve musl static Linux ELF and ad-hoc signed macOS Mach-O.

    installPhase = ''
      runHook preInstall
      mkdir -p "$out"
      zstd -dc "$src" | tar -xf - -C "$out"
      test -x "$out/bin/llvm"
      for tool in lld ld.lld ld64.lld wasm-ld llvm-ar llvm-nm llvm-objcopy llvm-objdump llvm-readelf llvm-strip llvm-symbolizer; do
        test -e "$out/bin/$tool" || { echo "missing expected binary: bin/$tool" >&2; exit 1; }
      done
      runHook postInstall
    '';

    meta = {
      description = "Unwrapped hermetic-llvm ${sources.llvmVersion} multicall archive (${sources.releaseTag})";
      homepage = "https://github.com/hermeticbuild/hermetic-llvm";
      license = with lib.licenses; [
        asl20
        llvm-exception
        mit
      ];
      platforms = builtins.attrNames sources.hermeticLlvm;
    };
  };

  upstreamIrInfo = sources.upstreamIrTools.${system} or null;

  upstreamIrToolsDrv =
    if upstreamIrInfo == null then
      throw "hermetic-llvm-noclang: irToolsSource=\"upstream-23.1.8\" is unsupported on '${system}' (upstream ${sources.upstreamIrTools.releaseTag} omits macOS tarballs; use irToolsSource=\"nixpkgs\" or pass irTools)"
    else if autoPatchelfHook == null || stdenv == null then
      throw "hermetic-llvm-noclang: irToolsSource=\"upstream-23.1.8\" requires autoPatchelfHook and stdenv"
    else
      stdenvNoCC.mkDerivation {
        pname = "llvm-ir-tools-upstream";
        version = sources.upstreamIrTools.version;

        src = fetchurl {
          name = upstreamIrInfo.asset;
          url = upstreamIrInfo.url;
          hash = upstreamIrInfo.sri;
        };

        nativeBuildInputs = [
          zstd
          gnutar
          autoPatchelfHook
        ];

        buildInputs = [
          stdenv.cc.cc.lib
        ]
        ++ lib.optionals (zlib != null) [ zlib ]
        ++ lib.optionals (libxml2 != null) [ libxml2 ];

        dontUnpack = true;
        dontConfigure = true;
        dontBuild = true;

        installPhase = ''
          runHook preInstall
          work="$(mktemp -d)"
          zstd -dc "$src" | tar -xf - -C "$work" --wildcards \
            '*/bin/llvm-as' '*/bin/opt' '*/bin/llc' '*/bin/llvm-link' '*/bin/llvm-size' \
            '*/lib/libLLVM*.so*' '*/lib/libz*.so*' '*/lib/libxml2*.so*' || true
          top="$(echo "$work"/LLVM-*)"
          mkdir -p "$out/bin"
          for tool in llvm-as opt llc llvm-link llvm-size; do
            test -x "$top/bin/$tool" || { echo "missing upstream tool: $tool" >&2; exit 1; }
            cp -L "$top/bin/$tool" "$out/bin/$tool"
            chmod 755 "$out/bin/$tool"
          done
          if [ -d "$top/lib" ]; then
            mkdir -p "$out/lib"
            cp -a "$top/lib/." "$out/lib/"
          fi
          rm -rf "$work"
          runHook postInstall
        '';
      };

  resolvedIrTools =
    if irTools != null then
      irTools
    else if irToolsSource == "nixpkgs" then
      llvmPackages_23.llvm
    else if irToolsSource == "upstream-23.1.8" then
      upstreamIrToolsDrv
    else
      throw "hermetic-llvm-noclang: invalid irToolsSource '${irToolsSource}' (expected \"nixpkgs\" or \"upstream-23.1.8\")";

  irToolsVersion =
    if irTools != null then
      irTools.version or "custom"
    else if irToolsSource == "nixpkgs" then
      llvmPackages_23.llvm.version
    else
      sources.upstreamIrTools.version;

  # Copy the macOS SDK tree without nix-support/ so runtime closures do not pull
  # nixpkgs' cctools-binutils-darwin -> clang-21.1.8 chain through propagated inputs.
  appleSdkDrv =
    if isDarwin && apple-sdk != null then
      stdenvNoCC.mkDerivation {
        pname = "tsukuyomi-apple-sdk-slim";
        version = apple-sdk.version or "14.4";
        dontUnpack = true;
        dontConfigure = true;
        dontBuild = true;
        dontFixup = true;
        installPhase = ''
          runHook preInstall
          mkdir -p "$out"
          cp -R "${apple-sdk}/Platforms/MacOSX.platform/Developer/SDKs/MacOSX.sdk/." "$out/"
          test -f "$out/usr/lib/libSystem.tbd"
          runHook postInstall
        '';
      }
    else
      null;
  appleSdk = if appleSdkDrv != null then "${appleSdkDrv}" else "";
  glibcLibDir = if isLinux && glibc != null then "${glibc}/lib" else "";
  linuxCrtDrv =
    if isLinux && stdenv != null then
      let
        srcCrtDir = "${stdenv.cc.cc}/lib/gcc/${stdenv.hostPlatform.config}/${stdenv.cc.cc.version}";
      in
      stdenvNoCC.mkDerivation {
        pname = "tsukuyomi-linux-crt";
        version = stdenv.cc.cc.version;
        dontUnpack = true;
        dontConfigure = true;
        dontBuild = true;
        dontFixup = true;
        installPhase = ''
          runHook preInstall
          mkdir -p "$out/lib"
          for f in crtbeginS.o crtendS.o libgcc.a libgcc_eh.a; do
            if [ -f "${srcCrtDir}/$f" ]; then
              cp "${srcCrtDir}/$f" "$out/lib/$f"
            fi
          done
          test -f "$out/lib/crtbeginS.o"
          test -f "$out/lib/crtendS.o"
          test -f "$out/lib/libgcc.a"
          runHook postInstall
        '';
      }
    else
      null;
  gccCrtDir = if linuxCrtDrv != null then "${linuxCrtDrv}/lib" else "";
  gccLibDir = if isLinux && stdenv != null then "${stdenv.cc.cc.lib}/lib" else "";
  dynamicLinker =
    if isLinux && glibc != null then
      if stdenvNoCC.hostPlatform.isAarch64 then
        "${glibc}/lib/ld-linux-aarch64.so.1"
      else
        "${glibc}/lib/ld-linux-x86-64.so.2"
    else
      "";
  linuxSanArch = if stdenvNoCC.hostPlatform.isAarch64 then "aarch64" else "x86_64";
  linuxSanitizerFiles = [
    "libclang_rt.asan-${linuxSanArch}.a"
    "libclang_rt.asan-${linuxSanArch}.a.syms"
    "libclang_rt.asan-preinit-${linuxSanArch}.a"
    "libclang_rt.asan_static-${linuxSanArch}.a"
    "libclang_rt.tsan-${linuxSanArch}.a"
    "libclang_rt.tsan-${linuxSanArch}.a.syms"
  ];
  darwinSanitizerFiles = [
    "libclang_rt.asan_osx_dynamic.dylib"
    "libclang_rt.tsan_osx_dynamic.dylib"
  ];
  linuxSanitizerRtDrv =
    if isLinux then
      let
        srcSanDir = "${llvmPackages_23.compiler-rt}/lib/linux";
      in
      stdenvNoCC.mkDerivation {
        pname = "tsukuyomi-linux-sanitizer-rt";
        version = llvmPackages_23.compiler-rt.version;
        dontUnpack = true;
        dontConfigure = true;
        dontBuild = true;
        dontFixup = true;
        installPhase = ''
          runHook preInstall
          mkdir -p "$out/lib"
          ${lib.concatMapStringsSep "\n" (f: ''
            test -f "${srcSanDir}/${f}" || { echo "missing sanitizer runtime: ${srcSanDir}/${f}" >&2; exit 1; }
            cp "${srcSanDir}/${f}" "$out/lib/${f}"
          '') linuxSanitizerFiles}
          runHook postInstall
        '';
      }
    else
      null;
  sanitizerRtDir =
    if isDarwin then
      "${llvmPackages_23.compiler-rt}/lib"
    else if linuxSanitizerRtDrv != null then
      "${linuxSanitizerRtDrv}/lib"
    else
      "";
in
stdenvNoCC.mkDerivation {
  pname = "hermetic-llvm-noclang";
  version = sources.llvmVersion;

  dontUnpack = true;
  dontConfigure = true;
  dontBuild = true;
  dontFixup = true;

  installPhase = ''
    runHook preInstall
    mkdir -p "$out/bin"

    # Link working non-clang tools from hermetic-llvm-unwrapped.
    # Explicitly exclude clang*, cc, c++, and broken multicall llvm-link / llvm-size.
    for tool in \
      lld ld.lld ld64.lld lld-link wasm-ld \
      llvm-ar llvm-ranlib llvm-nm llvm-objcopy llvm-objdump \
      llvm-readelf llvm-readobj llvm-strip llvm-symbolizer \
      llvm-cov llvm-profdata llvm-cxxfilt c++filt \
      dsymutil llvm-install-name-tool llvm-lipo llvm-otool; do
      if [ -e "${unwrapped}/bin/$tool" ]; then
        ln -s "${unwrapped}/bin/$tool" "$out/bin/$tool"
      fi
    done

    # Link real IR / bitcode tools (never clang-backed shims or broken multicall symlinks).
    for tool in llvm-as opt llc llvm-link llvm-size; do
      test -x "${resolvedIrTools}/bin/$tool" || {
        echo "hermetic-llvm-noclang: missing required IR tool '${resolvedIrTools}/bin/$tool'" >&2
        exit 1
      }
      ln -s "${resolvedIrTools}/bin/$tool" "$out/bin/$tool"
    done

    # Link clang-free, python3-free ASan/TSan runtime libraries.
    mkdir -p "$out/lib/sanitizers"
    ${lib.concatMapStringsSep "\n" (f: ''
      test -e "${sanitizerRtDir}/${f}" || {
        echo "hermetic-llvm-noclang: missing sanitizer runtime '${sanitizerRtDir}/${f}'" >&2
        exit 1
      }
      ln -s "${sanitizerRtDir}/${f}" "$out/lib/sanitizers/${f}"
    '') (if isDarwin then darwinSanitizerFiles else linuxSanitizerFiles)}

    # Self-check: strictly clang-free and every required tool responds to --version.
    for forbidden in clang clang++ cc c++; do
      if [ -e "$out/bin/$forbidden" ]; then
        echo "hermetic-llvm-noclang: forbidden compiler present: bin/$forbidden" >&2
        exit 1
      fi
    done
    for tool in llvm-as opt llc llvm-link llvm-size llvm-ar ld.lld ld64.lld wasm-ld llvm-strip llvm-symbolizer; do
      "$out/bin/$tool" --version >/dev/null
    done
    runHook postInstall
  '';

  passthru = {
    inherit
      unwrapped
      irToolsSource
      irToolsVersion
      appleSdk
      glibcLibDir
      gccCrtDir
      gccLibDir
      dynamicLinker
      sanitizerRtDir
      ;
    irTools = resolvedIrTools;
    llvmVersion = sources.llvmVersion;
    clangFree = true;
  };

  meta = {
    description = "Opt-in clang-free hermetic-llvm ${sources.llvmVersion} toolchain with real llvm-as/opt/llc/llvm-link/llvm-size";
    homepage = "https://github.com/hermeticbuild/hermetic-llvm";
    license = with lib.licenses; [
      asl20
      llvm-exception
      mit
    ];
    platforms = builtins.attrNames sources.hermeticLlvm;
  };
}
