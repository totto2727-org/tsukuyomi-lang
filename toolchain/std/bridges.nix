{
  lib,
  stdenv,
  rustPlatform,
  clang,
  cmake,
  pkg-config,
  zig,
  findutils,
  llvmPackages_23,
  hermeticLlvm ? null,
  tkyRuntimeHeaders ? null,
}:
let
  llvmTools = if hermeticLlvm != null then hermeticLlvm else llvmPackages_23.llvm;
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
  rustBridge =
    name: archive:
    let
      dir = ./bridges + "/${name}";
      uiOffscreen = name == "tky-ui-offscreen-bridge";
      awsLc = name == "tky-tls-bridge" || name == "tky-crypto-bridge";
    in
    rustPlatform.buildRustPackage {
      pname = name;
      version = "0.3.0";
      src = lib.cleanSource dir;
      cargoLock.lockFile = dir + "/Cargo.lock";
      nativeBuildInputs = [
        clang
        findutils
        llvmTools
      ]
      ++ lib.optionals awsLc [
        cmake
        pkg-config
      ];
      dontUseCmakeConfigure = true;
      preBuild = ''
        export CARGO_PROFILE_RELEASE_LTO=false
        export RUSTFLAGS="''${RUSTFLAGS:+$RUSTFLAGS }-C linker-plugin-lto -C embed-bitcode=yes"
      ''
      + lib.optionalString (name == "tky-crypto-bridge" || name == "tky-compress-bridge") ''
        export CARGO_PROFILE_RELEASE_PANIC=abort
        export CFLAGS="''${CFLAGS:+$CFLAGS }-ffunction-sections -fdata-sections"
      ''
      + lib.optionalString awsLc "unset AWS_LC_SYS_USE_SYSTEM\n"
      + lib.optionalString (name == "tky-sqlite-bridge") "unset LIBSQLITE3_SYS_USE_PKG_CONFIG\n"
      + lib.optionalString (name == "tky-compress-bridge") "unset ZSTD_SYS_USE_PKG_CONFIG\n"
      + lib.optionalString (name == "tky-crypto-bridge") ''
        export AWS_LC_SYS_CFLAGS="-ffunction-sections -fdata-sections"
      ''
      + lib.optionalString (name == "tky-treesitter-bridge") ''
        export RUSTFLAGS="-C lto=off -C embed-bitcode=no -C codegen-units=1"
      '';
      postPatch = lib.optionalString uiOffscreen ''
        cp -R ${lib.cleanSource ./bridges/tky-offscreen-core} ./tky-offscreen-core
        chmod -R u+w tky-offscreen-core
        substituteInPlace tky-offscreen-core/Cargo.toml \
          --replace-fail '[workspace]' ""
        substituteInPlace Cargo.toml \
          --replace-fail '../tky-offscreen-core' './tky-offscreen-core'
      '';
      cargoBuildFlags = [
        "-p"
        name
      ] ++ lib.optionals (name == "tky-treesitter-bridge") [
        "-p" "tky-ts-bash"
        "-p" "tky-ts-css"
        "-p" "tky-ts-html"
        "-p" "tky-ts-javascript"
        "-p" "tky-ts-json"
        "-p" "tky-ts-markdown"
        "-p" "tky-ts-rust"
        "-p" "tky-ts-sql"
        "-p" "tky-ts-toml"
        "-p" "tky-ts-typescript"
        "-p" "tky-ts-yaml"
        "-p" "tky-ts-zig"
      ];
      doCheck = false;
      dontStrip = true;
      installPhase = ''
        runHook preInstall
        mkdir -p "$out/lib" "$out/include"
        install -m644 "$(find target -path '*/release/${archive}' -print -quit)" "$out/lib/${archive}"
        ${lib.optionalString (name != "tky-crypto-bridge") ''cp include/*.h "$out/include/"''}
        ${lib.optionalString (name == "tky-treesitter-bridge") ''
          tswork="$(mktemp -d)"
          mkdir -p "$tswork/objs"
          find target -path '*/release/libtky_ts_*.rlib' -type f > "$tswork/rlibs.txt"
          # Cargo keeps dependency rlibs in release/deps or, with the newer build-dir layout, release/build/<crate>/<hash>/out.
          find target -path '*/release/*' -name 'libtree_sitter_*.rlib' -type f ! -name 'libtree_sitter_language-*.rlib' ! -name 'libtree_sitter_highlight-*.rlib' | LC_ALL=C sort >> "$tswork/rlibs.txt"
          idx=0
          while IFS= read -r rlib; do
            [ -n "$rlib" ] || continue
            idx=$((idx + 1))
            sub="$tswork/r$idx"
            mkdir -p "$sub"
            llvm-ar t "$rlib" > "$sub/members.txt"
            : > "$sub/objs.txt"
            while IFS= read -r member; do
              case "$member" in
                *.o) printf '%s\n' "$member" >> "$sub/objs.txt" ;;
              esac
            done < "$sub/members.txt"
            if [ -s "$sub/objs.txt" ]; then
              xargs -d '\n' -n 64 -r llvm-ar x --output="$sub" "$rlib" < "$sub/objs.txt"
            fi
            for obj in "$sub"/*.o; do
              [ -f "$obj" ] || continue
              base=''${obj##*/}
              cp "$obj" "$tswork/objs/g''${idx}__$base"
            done
          done < "$tswork/rlibs.txt"
          find "$tswork/objs" -maxdepth 1 -type f | LC_ALL=C sort > "$tswork/add.txt"
          if [ -s "$tswork/add.txt" ]; then
            xargs -d '\n' -n 64 -r llvm-ar r "$out/lib/${archive}" < "$tswork/add.txt"
          fi
          rm -rf "$tswork"
        ''}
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
      withRtHeaders = tkyRuntimeHeaders != null;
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
        ${lib.optionalString (
          name == "guest_sys"
        ) "cp ${./sandbox_guest_driver/guest_request.zig} guest_request.zig"}
        ${lib.optionalString withRtHeaders ''
          cp ${tkyRuntimeHeaders}/tky_rt.h include/tky_rt.h
          cp ${tkyRuntimeHeaders}/tky_rt_inline.h include/tky_rt_inline.h
          cp ${tkyRuntimeHeaders}/tky_ibsl.h include/tky_ibsl.h
          cp ${tkyRuntimeHeaders}/tky_foreign.h include/tky_foreign.h
          cat > abi_check.h <<'HDR_EOF'
          #include <stdatomic.h>
          #define _Atomic
          #include "tky_rt.h"
          #include "${baseNameOf header}"
          HDR_EOF
        ''}
        ${lib.optionalString (!withRtHeaders) ''
          printf '#include "%s"\n' '${baseNameOf header}' > abi_check.h
        ''}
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
in
{
  tls = rustBridge "tky-tls-bridge" "libtky_tls_bridge.a";
  unkernel = rustBridge "tky-unkernel-bridge" "libtky_unkernel_bridge.a";
  ui_offscreen = rustBridge "tky-ui-offscreen-bridge" "libtky_ui_offscreen_bridge.a";
  ui_layout = rustBridge "tky-ui-layout-bridge" "libtky_ui_layout_bridge.a";
  git = rustBridge "tky-git-bridge" "libtky_git_bridge.a";
  treesitter = rustBridge "tky-treesitter-bridge" "libtky_treesitter_bridge.a";
  crypto = rustBridge "tky-crypto-bridge" "libtky_crypto_bridge.a";
  compress = rustBridge "tky-compress-bridge" "libtky_compress_bridge.a";
  sqlite = rustBridge "tky-sqlite-bridge" "libtky_sqlite_bridge.a";
  clipboard = rustBridge "tky-clipboard-bridge" "libtky_clipboard_bridge.a";
  guest_sys = zigAbiObject ./sandbox_guest_driver/guest_sys.zig ./sandbox_guest_driver/guest_sys.h;
  hot_reload = zigAbiObject ./hot_reload/hot_reload_native.zig ./hot_reload/hot_reload_native.h;
}
