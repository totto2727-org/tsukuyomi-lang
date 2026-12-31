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
  stdenv ? null,
  glibc ? null,
  apple-sdk ? null,
  irTools ? llvmPackages_23.llvm,
  libLlvm ? lib.getLib llvmPackages_23.libllvm,
}:
let
  sources = builtins.fromJSON (builtins.readFile ./hermetic-llvm-sources.json);
  system = stdenvNoCC.hostPlatform.system;
  isDarwin = stdenvNoCC.hostPlatform.isDarwin;
  isLinux = stdenvNoCC.hostPlatform.isLinux;
  shlibExt = stdenvNoCC.hostPlatform.extensions.sharedLibrary;
  libLlvmPath = "${libLlvm}/lib/libLLVM${shlibExt}";

  srcInfo =
    sources.hermeticLlvm.${system} or (throw "hermetic-llvm-noclang: unsupported platform '${system}'");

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

  irToolsVersion = irTools.version or "custom";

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
  dynamicLinker = if isLinux && stdenv != null then stdenv.cc.bintools.dynamicLinker else "";
  linuxSanArch = stdenvNoCC.hostPlatform.parsed.cpu.name;
  darwinMinVer = stdenvNoCC.hostPlatform.darwinMinVersion or "14.0";
  linkerEnv =
    if isDarwin then
      {
        TKY_APPLE_SDK = appleSdk;
        TKY_MACOS_MIN_VER = darwinMinVer;
      }
    else
      {
        TKY_LINUX_GLIBC_LIB_DIR = glibcLibDir;
        TKY_LINUX_CRT_DIR = gccCrtDir;
        TKY_LINUX_GCC_LIB_DIR = gccLibDir;
        TKY_LINUX_DYNAMIC_LINKER = dynamicLinker;
      };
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
      test -x "${irTools}/bin/$tool" || {
        echo "hermetic-llvm-noclang: missing required IR tool '${irTools}/bin/$tool'" >&2
        exit 1
      }
      ln -s "${irTools}/bin/$tool" "$out/bin/$tool"
    done

    # Link libLLVM shared libraries matching irTools (strictly clang-free).
    mkdir -p "$out/lib"
    test -e "${libLlvmPath}" || {
      echo "hermetic-llvm-noclang: missing libLLVM at '${libLlvmPath}'" >&2
      exit 1
    }
    for f in "${libLlvm}/lib"/libLLVM*${shlibExt}*; do
      if [ -e "$f" ]; then
        ln -s "$f" "$out/lib/$(basename "$f")"
      fi
    done
    test -e "$out/lib/libLLVM${shlibExt}" || {
      echo "hermetic-llvm-noclang: missing linked libLLVM${shlibExt}" >&2
      exit 1
    }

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
      irTools
      irToolsVersion
      libLlvm
      libLlvmPath
      appleSdk
      darwinMinVer
      glibcLibDir
      gccCrtDir
      gccLibDir
      dynamicLinker
      linkerEnv
      sanitizerRtDir
      ;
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
