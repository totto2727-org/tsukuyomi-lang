{
  lib,
  stdenv,
  fetchurl,
  runCommand,
  nodejs,
  rolldown,
  makeWrapper,
}:
let
  # npm tarball integrity values from the former pnpm lock.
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
  cli =
    name: version: hash: bindings: extra:
    runCommand "${name}-${version}"
      {
        nativeBuildInputs = [ makeWrapper ];
        meta.mainProgram = name;
      }
      ''
        ${unpack name version hash}
        ${unpack "@${name}/binding-${platform}" version bindings.${platform}}
        ${extra}
        makeWrapper ${nodejs}/bin/node "$out/bin/${name}" \
          ${lib.optionalString stdenv.hostPlatform.isLinux ''--prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath [ stdenv.cc.cc ]}"''} \
          --add-flags "$out/node_modules/${name}/bin/${name}"
        "$out/bin/${name}" --version
      '';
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
  oxfmt =
    cli "oxfmt" "0.83.0"
      "sha512-adO1lpcbDm74FxJyBCbVUmYGP7I2mNYk+7nph3lcKVgmRklELS3x2dXVB0Os/tVN3DxY/13bWqGaXxRcKismSA=="
      {
        darwin-arm64 = "sha512-dobCsYvoc0pVY8c0I8MDZRbAnqmqThbCw4m+wOWjcP1syaPrPXtE9rSHeD101nPIB5N9YEUCnCpN2lLReh/xyA==";
        linux-arm64-gnu = "sha512-RKiHnz+SS4st+OIWih1aUL167CVwtDgKC5qN79xorcthKS4CYU42m19kYHfXzTSDOiBBxcDs8e2KtgvTVRvd5g==";
        linux-x64-gnu = "sha512-KRyITNuZN+l3ESj5YChrfEwquNz8Zio3dAXk2/Xo3/MGPc10HVjVbGXAt1GETTHBHDboKHx0oWLluEx26i4AuQ==";
      }
      (
        unpack "tinypool" "2.2.0"
          "sha512-jBrmx4lYmaC9k/mgPbylxs7kBUxHtD8256up+HjLaDFfXScKJQyil+SWXSvhAtT7XHo+yTVlpB81PGmHP8oLSQ=="
      );
  oxlint =
    cli "oxlint" "1.98.0"
      "sha512-k/3NgYWuZy5u6bTZ0vM5Wp3lFF31iu5fiUZ5VCLE6YtwOigHNg9+KNZpVTVpV5uhwloUAcwrbB5D+xpYmJ+aiQ=="
      {
        darwin-arm64 = "sha512-1BJPex6tudFE8Y6vsW8U1Iq3xBY1IjuNPpzd8oCfjAfuhiUkjcQibNgHcxZSNiex8dnaw8rr7XetxlbMIp+jQQ==";
        linux-arm64-gnu = "sha512-zWr9H7hDK0NcjITzPjhiFzmnp7rbjrC+v3IAkw4j5FF5WY6IA6x3dFpFVq59SASSLCA5gE62LINAdZAKv+kzNA==";
        linux-x64-gnu = "sha512-r6A3IyTU7U113qPuv/UsBexArktO8KUVk3ohboIi15H/IoxzjVgO45P+CAyBkv3cYqXBd/YMuJUd7JGkTLJmew==";
      }
      "";
}
