{
  lib,
  stdenv,
  autoPatchelfHook,
  fetchurl,
  runCommand,
  nodejs,
  rolldown,
  makeWrapper,
}:
let
  # npm tarball integrity values from the npm registry.
  unpack =
    name: version: hash:
    let
      tarball = fetchurl {
        url = "https://registry.npmjs.org/${name}/-/${baseNameOf name}-${version}.tgz";
        inherit hash;
      };
    in
    ''
      mkdir -p "$out/node_modules/${name}"
      tar -xzf ${tarball} --strip-components=1 -C "$out/node_modules/${name}"
    '';
  platform =
    {
      aarch64-darwin = "darwin-arm64";
      aarch64-linux = "linux-arm64-gnu";
      x86_64-linux = "linux-x64-gnu";
    }
    .${stdenv.hostPlatform.system};
  vpVersion = "1.12.0";
  oxfmtVersion = "0.84.0";
  oxlintVersion = "1.99.0";
  vpBindings = {
    darwin-arm64 = "sha512-o0LryCQhmrpQZJtU15960PDJP4OWz534SjSA/o1OyQtMlPwlJE/ZUMmLGVA3MWIz8SOA/LyyAoNwq99yLTfGSg==";
    linux-arm64-gnu = "sha512-Z39gdQq5m25c3KpuMzR75SILsevns+G0slRAQRTJWCy3B7b76uxKzL3C+oGpTTWNKBoKsUpTi/EwMJ9VGuy5pA==";
    linux-x64-gnu = "sha512-nTWP6Gs6/qt2hamI5ZRSztic8mGSUOCN2T+IYYEh7cNWLGAChjnyWS1U1MvZlB3bXjf4gBcIM9cmSqTjnmafhw==";
  };
  oxfmtBindings = {
    darwin-arm64 = "sha512-Li6F5nf6JPxnCf6+b8fpg4Ue8IX5kas7hCVHuGnecgFQNjtX3jbBrxSiJ30bn5w5VR+lwuTkypLDsyRMxCBaMw==";
    linux-arm64-gnu = "sha512-vXxxMKxUKT6hppZ0NVbIL8vRKthDCrB96x4mI08QsQjmJQCuoEL0Habvl0CbtX7c/v5CVcpn8mmY6m/wJ4v1Fg==";
    linux-x64-gnu = "sha512-s7kT/gcE/tpVxhYxWjTnzgGPW9P4pgI4e6bCf9pRq+hqtZdPy7mfn6+nzARz5LFFNZn4rD35E7Kz60yOfsp1MQ==";
  };
  oxlintBindings = {
    darwin-arm64 = "sha512-nuVgl3QwGbQjRD10A776x0HVtJC7YlMQZO63IoGeCmKsxshb+hszANQBiVUUfzlV0wWewSyZGpor206uJziVHA==";
    linux-arm64-gnu = "sha512-esHgJhagJBzHEqBS1H6Grg4TZrZ79TWxHG+Y66Sn45qsR4R0srjkzHwbdKwaQQ3qr/fn97/t3cKzVlb6hqdsrQ==";
    linux-x64-gnu = "sha512-tSnRsPhvbpqkMc8fi9O85iQ2xZCqbhEruVs9yuXAASCeZUrzBImuDvqAR8AEDImdynDZlEQu0u0AAgJk0ADnnQ==";
  };
in
{
  # nixpkgs installs the native module and CLI script without a bin link.
  rolldownCli = runCommand "rolldown-cli-${rolldown.version}" {
    nativeBuildInputs = [ makeWrapper ];
    meta.mainProgram = "rolldown";
  } ''
    makeWrapper ${nodejs}/bin/node "$out/bin/rolldown" \
      --add-flags "${rolldown}/lib/node_modules/rolldown/bin/cli.mjs"
    "$out/bin/rolldown" --version
  '';
  effect = runCommand "effect-4.1.5" { } (
    unpack "@noble/hashes" "2.0.1"
      "sha512-XlOlEbQcE9fmuXxrVTXCTlG2nlRXa9Rj3rr5Ue/+tX+nmkgbX720YHh0VR3hBF9xDvwnb8D2shVGOwNx+ulArw=="
    + unpack "effect" "4.1.5"
      "sha512-xyR20KhQI0vg2gD8ILUSQRTTESEYJ0JKdP+QD8J37xbwPTqXRxFM/l0+vUVD9fuSvoYruoTqyt33C4FZv1s4TQ=="
  );
  vp = stdenv.mkDerivation {
    pname = "vp";
    version = vpVersion;
    dontUnpack = true;
    dontBuild = true;
    dontStrip = true;
    nativeBuildInputs = [
      makeWrapper
    ]
    ++ lib.optionals stdenv.hostPlatform.isLinux [
      autoPatchelfHook
    ];
    buildInputs = [
      nodejs
    ]
    ++ lib.optionals stdenv.hostPlatform.isLinux [
      stdenv.cc.cc.lib
    ];
    installPhase = ''
      runHook preInstall
      ${unpack "vite-plus" vpVersion "sha512-J0WhghI4/pbrmVAfdOOXcd7GdHJR2qyClgSLVPv/xY3OIw+vSmZ+WZctJTw2o2KMQfSvsSv1eFzHuR3q8vN+RA=="}
      ${unpack "@voidzero-dev/vite-plus-${platform}" vpVersion vpBindings.${platform}}
      ${unpack "oxfmt" oxfmtVersion "sha512-KqySqB7PaApbMHyfqV2b1k44MkNYgRB6SxHdA/kTFvZoe5a+5rMEy9ctAi6F9xPeNfMd8ZYqNwBj8LloSn1eww=="}
      ${unpack "@oxfmt/binding-${platform}" oxfmtVersion oxfmtBindings.${platform}}
      ${unpack "tinypool" "2.2.0" "sha512-jBrmx4lYmaC9k/mgPbylxs7kBUxHtD8256up+HjLaDFfXScKJQyil+SWXSvhAtT7XHo+yTVlpB81PGmHP8oLSQ=="}
      ${unpack "oxlint" oxlintVersion "sha512-0zssG4TwCY0FtIsaSfanm4t/vPwb1jMhF0b58OMvQk/gwdC+Zexe3s074qfQrIGVN1sIORH0qNONfebafe9MqA=="}
      ${unpack "@oxlint/binding-${platform}" oxlintVersion oxlintBindings.${platform}}
      ${unpack "@oxlint/plugins" oxlintVersion "sha512-CjStYF1dca8eRftFH/oCDUCYSBOngmO191mve1OuDX4uPQKiHOHaG9zIeip1DTedkzXDyPfrQT5YuqLU0aalZw=="}
      ${unpack "tsrs" "7.1.0" "sha512-6jCusprYTL125HEU/mbIkbNgGSz7WUCS5Hc6hWdRMffyNhJLOp/C0g83wl6To6woL+zIc7PKpHbMWSkQU+1DFA=="}
      chmod +x \
        "$out/node_modules/vite-plus/bin/vp" \
        "$out/node_modules/oxfmt/bin/oxfmt" \
        "$out/node_modules/oxlint/bin/oxlint"
      if [ -d "$out/node_modules/vite-plus/templates" ]; then
        find "$out/node_modules/vite-plus/templates" -type f -exec chmod a-x {} +
      fi
      makeWrapper ${nodejs}/bin/node "$out/bin/vp" \
        --prefix PATH : "${lib.makeBinPath [ nodejs ]}" \
        --add-flags "$out/node_modules/vite-plus/bin/vp"
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      smoke=$(mktemp -d)
      HOME="$smoke/home" "$out/bin/vp" --version | grep -F "vp v${vpVersion}"
      printf '{\n  "name": "vp-smoke",\n  "private": true\n}\n' > "$smoke/package.json"
      printf 'export default {\n  fmt: { semi: false, singleQuote: true },\n  lint: {},\n}\n' > "$smoke/vite.config.mjs"
      printf 'export const ok = 1\n' > "$smoke/ok.mjs"
      (cd "$smoke" && HOME="$smoke/home" "$out/bin/vp" check --deny-warnings)
      rm -rf "$smoke"
      runHook postInstallCheck
    '';
    meta = {
      description = "Vite+ (vp) JS/TS/JSON formatter and linter";
      homepage = "https://viteplus.dev";
      mainProgram = "vp";
      platforms = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    };
  };
}
