{ pkgs, tky, bridges }:
let
  inherit (pkgs) lib stdenv;
  common = {
    nativeBuildInputs = [ pkgs.clang ];
    TKY_BIN = "${tky}/bin/tky";
    TKY_NATIVE_LIB_DIR = "${bridges}/lib";
    TKY_RT_INCLUDE_DIR = "${bridges}/include";
    TKY_RT_LIB_PATH = "${bridges}/lib/libtky_rt.a";
    TKY_IBEX_BRIDGE_DIR = bridges;
    TKY_REPO_ROOT = "${tky}/share/tsukuyomi";
    TKY_CRANELIFT_EMIT_BIN = "${bridges}/bin/tky-cranelift-emit";
  };
  # Keep each generated adapter in its own store path. The final derivation
  # needs only the adapter objects and tky, even when the adapter uses Go.
  demo =
    lang: project:
    let
      src = lib.cleanSourceWith {
        src = project;
        filter = path: _: !(builtins.elem (baseNameOf path) [ "_build" "target" ]);
      };
      isKotlin = lang == "kotlin";
      env = common // lib.optionalAttrs (lang == "ibex" && stdenv.hostPlatform.isDarwin) {
        buildInputs = [ pkgs.libiconv ];
      } // lib.optionalAttrs isKotlin {
        JAVA_HOME = pkgs.jdk_headless;
        KOTLIN_LIB = "${pkgs.kotlin}/lib";
      };
      tools = {
        swift = [ pkgs.swift ];
        kotlin = [ pkgs.kotlin pkgs.jdk_headless ];
        go = [ pkgs.go ];
      };
      adapters =
        if builtins.hasAttr lang tools then
          pkgs.runCommand "tky-${lang}-bindings"
            (env // { nativeBuildInputs = [ pkgs.clang ] ++ tools.${lang}; })
            ''
              export HOME="$TMPDIR" GOCACHE="$TMPDIR/go-cache"
              bash ${./demo-bindings.sh} ${lang} ${src} "$out"
            ''
        else
          null;
    in
    pkgs.runCommand "tky-${lang}-demo"
      (env // lib.optionalAttrs (lang == "swift") {
        TKY_SWIFT_LIB_DIR = "${lib.getLib pkgs.swift}/lib/swift/macosx";
      })
      ''
        export HOME="$TMPDIR" TKY_CACHE_DIR="$TMPDIR/cache"
        ${lib.optionalString (lang == "swift") ''
          export NIX_LDFLAGS="-L$SDKROOT/usr/lib/swift $NIX_LDFLAGS"
        ''}
        cp -R ${src} project
        chmod -R u+w project
        bash ${./demo-link.sh} ${lang} "$PWD/project" "${lib.optionalString (adapters != null) (toString adapters)}" "$out"
        "$out/bin/demo"
      '';
in
{
  demo-advanced = demo "advanced" ../examples/advanced_demo;
  demo-ibex = demo "ibex" ../examples/ibex_sideload_demo;
  demo-go = demo "go" ../examples/foreign_go_demo/go_fixtures;
  demo-kotlin = demo "kotlin" ../examples/foreign_swift_kotlin_demo/kotlin_demo;
}
// lib.optionalAttrs stdenv.hostPlatform.isDarwin {
  demo-swift = demo "swift" ../examples/foreign_swift_kotlin_demo/swift_demo;
}
