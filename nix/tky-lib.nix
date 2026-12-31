{
  lib,
  stdenv,
  fetchgit,
  writeText,
  mkShell,
  tky,
  tkyCoreBridges,
  tkyStdBridges,
  wasmComponents,
}:
let
  hostOs = if stdenv.hostPlatform.isDarwin then "macos" else "linux";
  artifactMatchesTarget =
    target: art:
    let
      ts = art.targets or [ ];
    in
    if target == "native" then
      builtins.elem "native" ts || builtins.elem hostOs ts
    else if target == "macos" then
      stdenv.hostPlatform.isDarwin && (builtins.elem "native" ts || builtins.elem "macos" ts)
    else if target == "linux" then
      stdenv.hostPlatform.isLinux && (builtins.elem "native" ts || builtins.elem "linux" ts)
    else
      builtins.elem target ts;
  resolveAttrPath =
    attrSet: attr:
    let
      parts = lib.splitString "." attr;
    in
    lib.attrByPath parts (throw "nix/tky-lib.nix: unknown artifact attribute '${attr}'") attrSet;
  resolveLockInputs =
    {
      lockFile,
      src ? null,
      targets,
      repoOverrides ? { },
      moduleOverrides ? { },
      artifactOverrides ? { },
    }:
    let
      lock = builtins.fromJSON (builtins.readFile lockFile);
      _verCheck =
        if (lock.version or 0) == 1 then
          true
        else
          throw "nix/tky-lib.nix: unsupported tky.lock version (expected 1)";
      fetchedRepos = lib.mapAttrs (
        repoKey: spec:
        repoOverrides.${repoKey} or (fetchgit {
          url = spec.git;
          rev = spec.rev;
          hash = spec.hash;
        })
      ) (lock.repos or { });
      modulePathMap = lib.mapAttrs (
        modName: spec:
        if moduleOverrides ? ${modName} then
          toString moduleOverrides.${modName}
        else if (spec.path or "") != "" then
          if src != null then toString (src + "/${spec.path}") else spec.path
        else
          let
            base =
              fetchedRepos.${spec.repo}
                or (throw "nix/tky-lib.nix: module '${modName}' references unknown repo '${spec.repo}'");
            sub = spec.subdir or "";
          in
          if sub == "" then toString base else "${toString base}/${sub}"
      ) (lock.modules or { });
      activeArtifacts = lib.filterAttrs (
        _: art: lib.any (t: artifactMatchesTarget t art) targets
      ) (lock.artifacts or { });
      artifactMap = lib.mapAttrs (
        key: art:
        if artifactOverrides ? ${key} then
          toString artifactOverrides.${key}
        else
          let
            repo = art.repo or "std";
            kind = art.kind or "native_lib";
            drv =
              if repo == "std" then
                resolveAttrPath {
                  bridges = tkyStdBridges;
                  inherit wasmComponents;
                } art.attr
              else if repo == "core" then
                resolveAttrPath {
                  bridges = tkyCoreBridges;
                } art.attr
              else
                throw "nix/tky-lib.nix: external artifact '${key}' from repo '${repo}' requires artifactOverrides";
          in
          if kind == "wasm_component" then "${drv}/${art.file}" else "${drv}/lib/${art.file}"
      ) activeArtifacts;
      artifactMapFile = writeText "tky-artifact-map.json" (builtins.toJSON artifactMap);
      modulePathsFile = writeText "tky-module-paths.json" (builtins.toJSON modulePathMap);
    in
    assert _verCheck;
    {
      inherit
        activeArtifacts
        artifactMap
        artifactMapFile
        modulePathMap
        modulePathsFile
        fetchedRepos
        ;
    };
  buildPackage =
    args@{
      pname,
      version ? "0.1.0",
      src,
      lockFile ? null,
      target ? "native",
      package ? ".",
      release ? true,
      outName ? pname,
      roCacheDir ? null,
      repoOverrides ? { },
      moduleOverrides ? { },
      artifactOverrides ? { },
      extraBuildFlags ? [ ],
      nativeBuildInputs ? [ ],
      ...
    }:
    let
      resolved =
        if lockFile != null then
          resolveLockInputs {
            inherit
              lockFile
              src
              repoOverrides
              moduleOverrides
              artifactOverrides
              ;
            targets = [ target ];
          }
        else
          {
            activeArtifacts = { };
            artifactMap = { };
            artifactMapFile = null;
            modulePathMap = { };
            modulePathsFile = null;
            fetchedRepos = { };
          };
      isWasm = target == "wasm-cm" || target == "wasm-jspi" || target == "web";
      cleanArgs = builtins.removeAttrs args [
        "lockFile"
        "target"
        "package"
        "release"
        "outName"
        "roCacheDir"
        "repoOverrides"
        "moduleOverrides"
        "artifactOverrides"
        "extraBuildFlags"
        "nativeBuildInputs"
      ];
    in
    stdenv.mkDerivation (
      cleanArgs
      // {
        inherit pname version src;
        nativeBuildInputs = [ tky ] ++ nativeBuildInputs;
        dontConfigure = true;
        TKY_NO_AUTO_NIX = "1";
        buildPhase = ''
          runHook preBuild
          export HOME="$TMPDIR"
          export TKY_CACHE_DIR="$TMPDIR/tky-cache"
          mkdir -p "$TMPDIR/out"
          ${lib.optionalString (resolved.artifactMapFile != null) ''export TKY_ARTIFACT_MAP="${resolved.artifactMapFile}"''}
          ${lib.optionalString (resolved.modulePathsFile != null && resolved.modulePathMap != { }) ''export TKY_MODULE_PATHS="${resolved.modulePathsFile}"''}
          ${lib.optionalString (roCacheDir != null) ''export TKY_RO_CACHE_DIR="${roCacheDir}"''}
          tky build ${lib.optionalString release "--release"} --locked --target "${target}" ${lib.escapeShellArgs extraBuildFlags} "${package}" -o "$TMPDIR/out/${outName}${lib.optionalString isWasm ".wasm"}"
          runHook postBuild
        '';
        installPhase = ''
          runHook preInstall
          ${
            if isWasm then
              ''
                mkdir -p "$out"
                cp "$TMPDIR/out/${outName}.wasm" "$out/${outName}.wasm"
              ''
            else
              ''
                mkdir -p "$out/bin"
                install -m 0755 "$TMPDIR/out/${outName}" "$out/bin/${outName}"
              ''
          }
          runHook postInstall
        '';
        passthru = (args.passthru or { }) // {
          inherit (resolved)
            activeArtifacts
            artifactMap
            modulePathMap
            fetchedRepos
            ;
        };
      }
    );
  mkShell' =
    args@{
      lockFile ? null,
      targets ? [ "native" ],
      roCacheDir ? null,
      repoOverrides ? { },
      moduleOverrides ? { },
      artifactOverrides ? { },
      packages ? [ ],
      ...
    }:
    let
      resolved =
        if lockFile != null then
          resolveLockInputs {
            inherit
              lockFile
              targets
              repoOverrides
              moduleOverrides
              artifactOverrides
              ;
          }
        else
          {
            activeArtifacts = { };
            artifactMap = { };
            artifactMapFile = null;
            modulePathMap = { };
            modulePathsFile = null;
            fetchedRepos = { };
          };
      cleanArgs = builtins.removeAttrs args [
        "lockFile"
        "targets"
        "roCacheDir"
        "repoOverrides"
        "moduleOverrides"
        "artifactOverrides"
        "packages"
      ];
      baseEnv =
        {
          TKY_NO_AUTO_NIX = "1";
          packages = [ tky ] ++ packages;
        }
        // lib.optionalAttrs (resolved.artifactMapFile != null) {
          TKY_ARTIFACT_MAP = "${resolved.artifactMapFile}";
        }
        // lib.optionalAttrs (resolved.modulePathsFile != null && resolved.modulePathMap != { }) {
          TKY_MODULE_PATHS = "${resolved.modulePathsFile}";
        }
        // lib.optionalAttrs (roCacheDir != null) {
          TKY_RO_CACHE_DIR = "${roCacheDir}";
        };
      shell = mkShell (baseEnv // cleanArgs);
    in
    shell.overrideAttrs (old: {
      passthru = (old.passthru or { }) // {
        inherit (resolved)
          activeArtifacts
          artifactMap
          modulePathMap
          fetchedRepos
          ;
      };
    });
in
{
  inherit resolveLockInputs buildPackage;
  mkShell = mkShell';
}
