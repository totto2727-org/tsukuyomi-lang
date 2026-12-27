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
  unpackAs =
    pkgName: destName: version: hash:
    let
      tarball = fetchurl {
        url = "https://registry.npmjs.org/${pkgName}/-/${baseNameOf pkgName}-${version}.tgz";
        inherit hash;
      };
    in
    ''
      mkdir -p "$out/node_modules/${destName}"
      tar -xzf ${tarball} --strip-components=1 -C "$out/node_modules/${destName}"
    '';
  unpack = name: version: hash: unpackAs name name version hash;
  unpackTo =
    destRoot: pkgName: destName: version: hash:
    let
      tarball = fetchurl {
        url = "https://registry.npmjs.org/${pkgName}/-/${baseNameOf pkgName}-${version}.tgz";
        inherit hash;
      };
    in
    ''
      mkdir -p "${destRoot}/node_modules/${destName}"
      tar -xzf ${tarball} --strip-components=1 -C "${destRoot}/node_modules/${destName}"
    '';
  platform =
    {
      aarch64-darwin = "darwin-arm64";
      aarch64-linux = "linux-arm64-gnu";
      x86_64-linux = "linux-x64-gnu";
    }
    .${stdenv.hostPlatform.system};
  workerdPlatform =
    {
      aarch64-darwin = "darwin-arm64";
      aarch64-linux = "linux-arm64";
      x86_64-linux = "linux-64";
    }
    .${stdenv.hostPlatform.system};
  sharpPlatform =
    {
      aarch64-darwin = "darwin-arm64";
      aarch64-linux = "linux-arm64";
      x86_64-linux = "linux-x64";
    }
    .${stdenv.hostPlatform.system};
  oxfmtVersion = "0.84.0";
  oxlintVersion = "1.99.0";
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
  cfVersion = "1.4.0";
  workerdVersion = "1.20261217.1";
  sharpVersion = "0.35.5";
  sharpLibvipsVersion = "1.3.4";
  workerdBindings = {
    darwin-arm64 = "sha512-J1i6nu3XecojgFjm1/CPP7/FapGyEjBd5gnexK2S0XepQdrUZ634WtoVhdYFGlIpM5BnbXtxuuu+5hI9TQNeiA==";
    linux-arm64 = "sha512-TmJ1AnmaTfeU+I1dMbUMuKN6fzD+y2eAcDDqVC4jntuuEwuNjMjqDIJDsqEuJ/HgbgKqvNO8/e9mWR/+RmkSMQ==";
    linux-64 = "sha512-6ireDdUoF4mykvpddXSOxGRAnsYAAtEHTNhKgM5fJOinZalq27RsMBib6pkKtEIhhsrECpRr3kO/T/fe/hOEWA==";
  };
  sharpBindings = {
    darwin-arm64 = "sha512-QRUlFQ0WxvdWyqqG/WtI3iupfD5rBzmCHXSdPsY91sAtVtTo7Q4cb6zOccZ3gqEqkr0f1As1ehLqmEpDsRf+lg==";
    linux-arm64 = "sha512-LYVx5JTsOM2CBzmxreh+nl64/3H6Xb09iSLknqH47z2T2DFFxDeFLP5y4dJwe6H7uGQlHPyEEtIqyo3DYsRwdQ==";
    linux-x64 = "sha512-SxFtLTeJInhAA9Q836kux2vZNeOBQEx658qvbboZScr0wIARym3IcGmW7KpVD5sbVg0Ojy+udFQdayYIZyoNog==";
  };
  sharpLibvipsBindings = {
    darwin-arm64 = "sha512-5R89nBYiRdUlSWJxPhO+GVtaXzXSxKnRu/xqMn3KTA3L9EB9Oy/P+Nn2f2vlhPuUdy/Zusb2DarbyTpGCfEDuw==";
    linux-arm64 = "sha512-Y3dgX/6lE2QhQb+Gxy0WZxfg9MEm/JBjamZpS2IklP7xIQoKN4hzAm7KcMVGtaVDt3neE9OKBC7vAfonA/Lr1A==";
    linux-x64 = "sha512-GJ//SSXbnwSDes02umB3nDJLFcQzw8a18V8fyhqr6tV515tOEMdImjjxj1AoafMRz56F3PHgftnj1QEKSU1zkw==";
  };
  unpackEffectTo =
    destRoot:
    unpackTo destRoot "@noble/hashes" "@noble/hashes" "2.0.1"
      "sha512-XlOlEbQcE9fmuXxrVTXCTlG2nlRXa9Rj3rr5Ue/+tX+nmkgbX720YHh0VR3hBF9xDvwnb8D2shVGOwNx+ulArw=="
    + unpackTo destRoot "effect" "effect" "4.1.5"
      "sha512-xyR20KhQI0vg2gD8ILUSQRTTESEYJ0JKdP+QD8J37xbwPTqXRxFM/l0+vUVD9fuSvoYruoTqyt33C4FZv1s4TQ==";
  unpackCfRuntime =
    unpack "workerd" workerdVersion
      "sha512-J39scuU5NNaULJ3AeKl3zziWCGkP/hnKg3z5qUtukfPp/3rZoQpOyrDkc9y7FAEOPKvkP5t5A2bWP7WimtyNhg=="
    + unpack "sharp" sharpVersion
      "sha512-Ywn4OnzGukp7CDMrp08RQ50YKmuwG47brZgIVPTvBaaAfQlRlygrRqSrxdCiL9M+LlzLBiJ68IR1QqvzHyjC7g=="
    + unpack "@cloudflare/workerd-${workerdPlatform}" workerdVersion workerdBindings.${workerdPlatform}
    + unpack "@img/sharp-${sharpPlatform}" sharpVersion sharpBindings.${sharpPlatform}
    + unpack "@img/sharp-libvips-${sharpPlatform}" sharpLibvipsVersion sharpLibvipsBindings.${sharpPlatform}
    + unpack "miniflare" "5.20261217.1"
      "sha512-xNIKST4w1j9IE/NVn+WCTErvaoPL7MhU+SWT/yEg04roRe7DhbwrS7dktBoX7RAMH5Sl4kdO/uX1edZnnQNAQQ=="
    + unpack "@cloudflare/config" "1.3.1"
      "sha512-XuJYzezQmH6S7mE5kEzvdFmoya2kvHTfn7PdAus2vu2ff8UuBVR3Hih3WYxwcsbkhg+gFlyOITcF/5dxN5LmBw=="
    + unpack "@cloudflare/runtime-types" "1.0.8"
      "sha512-wrnb8s99VlYKGFmdgxECQaHuYFRAf+jOQyCskBUrfRleSZ/VEv27DZwu94wSFhwFqPVSKLs2kxvMA/AKKZG5vQ=="
    + unpack "@cloudflare/build-output-utils" "1.0.5"
      "sha512-S6U7ySLsQqHHoPkliyd97G1JSzdklSb5WXzjmXkJhhAQWRbdLMBWvWI08Kt6Xk245HZ/MPqXWcYKPpEEFFt69A=="
    + unpack "@cloudflare/workers-types" "5.20261217.1"
      "sha512-0Mav2trcrOoKasQhMZ23WjvmwMMRGfM2obbKsn24dWEq6i/75pZHy/4qNLkqrPQZjNG1N02o3zZokwbw74Zdqg=="
    + unpack "undici" "8.13.1"
      "sha512-Kt7EaPjh0s93lJH/PmW3d5rhkcpUa6fS3jqZ7+YGxNd9L7Xy/i827xe4C2uhhq+pJebM4tQOl5AgHmW11G5Skg=="
    + unpack "undici-types" "8.14.1"
      "sha256-ngXrNXkc9NuGo19pYgkEDQlkN4xtpCjDLZm0bNKbGZI="
    + unpack "ws" "8.23.1"
      "sha512-1rzWDSN0NOi3tpwgHsQExjWRoKUGtjCkJ2gZRaaRtzhYLboMytOI9pj9PU7yCgY37auqdd4OyLofZDbkeuZmPA=="
    + unpack "@types/ws" "8.5.10"
      "sha512-vmQSUcfalpIq0R9q7uTo2lXs6eGIpt9wtnLdMv9LVpIjCA/+ufZRozlVoVelIYixx1ugCBKDhn89vnsEGOCx9A=="
    + unpack "@types/node" "26.6.12"
      "sha512-h66s0eBOU3ft10iH445vz5xkINr7pxStqYUwrKDsTPlSFX8cpr95NvPL7//EXRZSWHAS5lhQMp+sRWO5a3teXg=="
    + unpack "zod" "4.6.6"
      "sha512-4UmzQUF5fxvfcYHlbjBmejU+w+hbDnWFx4aS8kBx7nPBHcO2SqPbpAG8snbdg+Xse4pRefR98hgjFgIMCI/UhA=="
    + unpack "semver" "7.8.6"
      "sha512-9lpSSU4Mly3mrtruwLs1eLK6+gzbzqeBFwRNjIjE+9LuDpWdYctrQlQ3ej1Ilgi7gknpsTRnPoLP8DpCHqHIJw=="
    + unpack "@img/colour" "1.1.0"
      "sha512-Td76q7j57o/tLVdgS746cYARfSyxk8iEfRxewL9h4OMzYhbW4TAcppl0mT4eyqXddh6L/jwoM75mo7ixa/pCeQ=="
    + unpack "detect-libc" "2.1.2"
      "sha512-Btj2BOOO83o3WyH59e8MgXsxEQVcarkUOpEYrubB0urwnN10yQ364rsiByU11nZlqWYZm05i/of7io4mzihBtQ=="
    + unpack "@cspotcode/source-map-support" "0.8.1"
      "sha512-IchNf6dN4tHoMFIn/7OE8LWZ19Y6q/67Bmf6vnGREv8RSbBVb9LPJxEcnwrcwX6ixSvaiGoomAUvu4YSxXrVgw=="
    + unpack "@jridgewell/trace-mapping" "0.3.9"
      "sha512-3Belt6tdc8bPgAtbcmdtNJlirVoTmEb5e2gC94PnkwEW9jI6CAHUeoG85tjWP5WquqfavoMtMwiG4P926ZKKuQ=="
    + unpack "@jridgewell/resolve-uri" "3.1.3"
      "sha512-lhTtjtoEArWBjismtfS761S9Hlyn+nIZqOZVYoZ1Xn82PMNMVnk+jj/NhC4fAXGTs7ydONcJiR5vyQBTMDu27g=="
    + unpack "@jridgewell/sourcemap-codec" "1.6.0"
      "sha512-T7jf+5zgsZHwNJ4lvQ7/aezbyk0nNX+zJVWpmHA7VYsEx7a7qr5Rg5IbtJFqkgze5Y2sruq1RUY8Q837Od7iFw=="
    + unpack "youch" "4.1.0-beta.10"
      "sha512-rLfVLB4FgQneDr0dv1oddCVZmKjcJ6yX6mS4pU82Mq/Dt9a3cLZQ62pDBL4AUO+uVrCvtWz3ZFUL2HFAFJ/BXQ=="
    + unpack "youch-core" "0.3.3"
      "sha512-ho7XuGjLaJ2hWHoK8yFnsUGy2Y5uDpqSTq1FkHLK4/oqKtyUU1AFbOOxY4IpC9f0fTLjwYbslUz0Po5BpD1wrA=="
    + unpack "cookie" "1.1.1"
      "sha512-ei8Aos7ja0weRpFzJnEA9UHJ/7XQmqglbRwnf2ATjcB9Wq874VKH9kfjjirM6UhU2/E5fFYadylyhFldcqSidQ=="
    + unpack "@poppinss/colors" "4.1.6"
      "sha512-H9xkIdFswbS8n1d6vmRd8+c10t2Qe+rZITbbDHHkQixH5+2x1FDGmi/0K+WgWiqQFKPSlIYB7jlH6Kpfn6Fleg=="
    + unpack "@poppinss/dumper" "0.7.0"
      "sha512-0UTYalzk2t6S4rA2uHOz5bSSW2CHdv4vggJI6Alg90yvl0UgXs6XSXpH96OH+bRkX4J/06djv29pqXJ0lq5Kag=="
    + unpack "@poppinss/exception" "1.2.3"
      "sha512-dCED+QRChTVatE9ibtoaxc+WkdzOSjYTKi/+uacHWIsfodVfpsueo3+DKpgU5Px8qXjgmXkSvhXvSCz3fnP9lw=="
    + unpack "@speed-highlight/core" "1.2.24"
      "sha512-qeW2e1l78afw8VhRPfPQ1Gjj+KU5XFQ/OFV5ti6eTa9bruO7mJyZtA4vw0ofqmA3tKCkROE9xLk3VZoeRc98nw=="
    + unpack "error-stack-parser-es" "1.0.5"
      "sha512-5qucVt2XcuGMcEGgWI7i+yZpmpByQ8J1lHhcL7PwqCwu9FPP3VUXzT4ltHe5i2z9dePwEHcDVOAfSnHsOlCXRA=="
    + unpack "kleur" "4.1.5"
      "sha512-o+NO+8WrRiQEE4/7nwRJhN1HWpVmJm511pBHUxPLtp0BUISzlBplORYSmTclCnJvQq2tKu/sgl3xVpkc7ZWuQQ=="
    + unpack "@sindresorhus/is" "7.2.0"
      "sha512-P1Cz1dWaFfR4IR+U13mqqiGsLFf1KbayybWwdd2vfctdV6hDpUkgCY0nKOLLTMSoRd/jJNjtbqzf13K8DCCXQw=="
    + unpack "supports-color" "10.2.2"
      "sha512-SS+jx45GF1QjgEXQx4NJZV9ImqmO2NPz5FNsIHrsDjh2YsHnawpan7SNQ1o8NuhrbHZy9AZhIoCUiCeaW/C80g==";
  rolldownCli = runCommand "rolldown-cli-${rolldown.version}" {
    nativeBuildInputs = [ makeWrapper ];
    meta.mainProgram = "rolldown";
  } ''
    makeWrapper ${nodejs}/bin/node "$out/bin/rolldown" \
      --add-flags "${rolldown}/lib/node_modules/rolldown/bin/cli.mjs"
    "$out/bin/rolldown" --version
  '';
in
{
  inherit rolldownCli;
  effect = runCommand "effect-4.1.5" { } (unpackEffectTo "$out");
  oxfmt = stdenv.mkDerivation {
    pname = "oxfmt";
    version = oxfmtVersion;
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
      ${unpack "oxfmt" oxfmtVersion "sha512-KqySqB7PaApbMHyfqV2b1k44MkNYgRB6SxHdA/kTFvZoe5a+5rMEy9ctAi6F9xPeNfMd8ZYqNwBj8LloSn1eww=="}
      ${unpack "@oxfmt/binding-${platform}" oxfmtVersion oxfmtBindings.${platform}}
      ${unpack "tinypool" "2.2.0" "sha512-jBrmx4lYmaC9k/mgPbylxs7kBUxHtD8256up+HjLaDFfXScKJQyil+SWXSvhAtT7XHo+yTVlpB81PGmHP8oLSQ=="}
      chmod +x "$out/node_modules/oxfmt/bin/oxfmt"
      mkdir -p "$out/bin"
      makeWrapper ${nodejs}/bin/node "$out/bin/oxfmt" \
        --prefix PATH : "${lib.makeBinPath [ nodejs ]}" \
        --add-flags "$out/node_modules/oxfmt/bin/oxfmt"
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      smoke=$(mktemp -d)
      HOME="$smoke/home" "$out/bin/oxfmt" --version | grep -F "${oxfmtVersion}"
      printf '{\n  "semi": false,\n  "singleQuote": true\n}\n' > "$smoke/.oxfmtrc.json"
      printf 'export const ok = 1\n' > "$smoke/ok.mjs"
      (cd "$smoke" && HOME="$smoke/home" "$out/bin/oxfmt" --check ok.mjs)
      rm -rf "$smoke"
      runHook postInstallCheck
    '';
    meta = {
      description = "OxFMT standalone JS/TS/JSON/Markdown formatter";
      homepage = "https://oxc.rs";
      mainProgram = "oxfmt";
      platforms = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    };
  };
  oxlint = stdenv.mkDerivation {
    pname = "oxlint";
    version = oxlintVersion;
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
      ${unpack "oxlint" oxlintVersion "sha512-0zssG4TwCY0FtIsaSfanm4t/vPwb1jMhF0b58OMvQk/gwdC+Zexe3s074qfQrIGVN1sIORH0qNONfebafe9MqA=="}
      ${unpack "@oxlint/binding-${platform}" oxlintVersion oxlintBindings.${platform}}
      ${unpack "@oxlint/plugins" oxlintVersion "sha512-CjStYF1dca8eRftFH/oCDUCYSBOngmO191mve1OuDX4uPQKiHOHaG9zIeip1DTedkzXDyPfrQT5YuqLU0aalZw=="}
      chmod +x "$out/node_modules/oxlint/bin/oxlint"
      mkdir -p "$out/bin"
      makeWrapper ${nodejs}/bin/node "$out/bin/oxlint" \
        --prefix PATH : "${lib.makeBinPath [ nodejs ]}" \
        --add-flags "$out/node_modules/oxlint/bin/oxlint"
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      smoke=$(mktemp -d)
      HOME="$smoke/home" "$out/bin/oxlint" --version | grep -F "${oxlintVersion}"
      printf '{}\n' > "$smoke/.oxlintrc.json"
      printf 'export const ok = 1\n' > "$smoke/ok.mjs"
      (cd "$smoke" && HOME="$smoke/home" "$out/bin/oxlint" --deny-warnings ok.mjs)
      rm -rf "$smoke"
      runHook postInstallCheck
    '';
    meta = {
      description = "OxLint standalone JS/TS linter";
      homepage = "https://oxc.rs";
      mainProgram = "oxlint";
      platforms = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    };
  };
  cf = stdenv.mkDerivation {
    pname = "cf";
    version = cfVersion;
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
    preFixup = lib.optionalString stdenv.hostPlatform.isLinux ''
      addAutoPatchelfSearchPath "$out/node_modules/@img/sharp-libvips-${sharpPlatform}/lib"
    '';
    installPhase = ''
      runHook preInstall
      ${unpack "cf" cfVersion "sha512-GTnhtXyZ8DxHu0Gm7Y1sR+Aqu40M8v1ywq1S6VYVAwMq4lx2+Sjqa7r/y89W63IOspZ25RwDqnE0j2/rv0Shxg=="}
      ${unpackCfRuntime}
      chmod +x \
        "$out/node_modules/cf/bin/cf" \
        "$out/node_modules/@cloudflare/workerd-${workerdPlatform}/bin/workerd"
      mkdir -p "$out/bin"
      makeWrapper ${nodejs}/bin/node "$out/bin/cf" \
        --prefix PATH : "${lib.makeBinPath [ nodejs ]}" \
        ${lib.optionalString stdenv.hostPlatform.isLinux ''--prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath [ stdenv.cc.cc.lib ]}:$out/node_modules/@img/sharp-libvips-${sharpPlatform}/lib"''} \
        --add-flags "$out/node_modules/cf/bin/cf"
      ln -s cf "$out/bin/cloudflare"
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      smoke=$(mktemp -d)
      HOME="$smoke/home" "$out/bin/cf" --version | grep -F "${cfVersion}"
      rm -rf "$smoke"
      runHook postInstallCheck
    '';
    meta = {
      description = "Official Cloudflare CLI (cf)";
      homepage = "https://github.com/cloudflare/cf";
      license = with lib.licenses; [
        mit
        asl20
      ];
      mainProgram = "cf";
      platforms = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    };
  };
  cfRuntime = stdenv.mkDerivation {
    pname = "cf-runtime";
    version = "miniflare-5.20261217.1-workerd-${workerdVersion}";
    dontUnpack = true;
    dontBuild = true;
    dontStrip = true;
    # rolldownCli runs strictly at build time to pre-bundle effect for workerd.
    nativeBuildInputs = [
      makeWrapper
      rolldownCli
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
    preFixup = lib.optionalString stdenv.hostPlatform.isLinux ''
      addAutoPatchelfSearchPath "$out/node_modules/@img/sharp-libvips-${sharpPlatform}/lib"
    '';
    installPhase = ''
      runHook preInstall
      ${unpackCfRuntime}
      chmod +x "$out/node_modules/@cloudflare/workerd-${workerdPlatform}/bin/workerd"
      if [ -f "$out/node_modules/workerd/bin/workerd" ]; then
        chmod +x "$out/node_modules/workerd/bin/workerd"
      fi
      # Pre-bundle effect@4.1.5 into a single self-contained ESM module for workerd.
      effect_src="$TMPDIR/effect-src"
      mkdir -p "$effect_src" "$out/node_modules/@tsukuyomi"
      ${unpackEffectTo "$TMPDIR/effect-src"}
      printf 'export * from "./node_modules/effect/dist/index.js";\n' > "$effect_src/entry.mjs"
      rolldown \
        --input="$effect_src/entry.mjs" \
        --file="$out/node_modules/@tsukuyomi/effect-workerd.mjs" \
        --platform=browser \
        --format=esm \
        --minify \
        --no-codeSplitting
      mkdir -p "$out/bin" "$out/node_modules/.bin"
      makeWrapper "$out/node_modules/@cloudflare/workerd-${workerdPlatform}/bin/workerd" "$out/bin/workerd" \
        ${lib.optionalString stdenv.hostPlatform.isLinux ''--prefix LD_LIBRARY_PATH : "${lib.makeLibraryPath [ stdenv.cc.cc.lib ]}:$out/node_modules/@img/sharp-libvips-${sharpPlatform}/lib"''}
      ln -s ../workerd/bin/workerd "$out/node_modules/.bin/workerd"
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      test ! -e "$out/node_modules/wrangler"
      test ! -e "$out/node_modules/vite"
      test ! -e "$out/node_modules/vite-plus"
      test ! -e "$out/node_modules/@cloudflare/vite-plugin"
      test -s "$out/node_modules/@tsukuyomi/effect-workerd.mjs"
      ${nodejs}/bin/node --input-type=module -e '
        const base = process.argv[1];
        const mf = await import(base + "/miniflare/dist/src/index.js");
        if (typeof mf.Miniflare !== "function") throw new Error("missing Miniflare export");
        const bo = await import(base + "/@cloudflare/build-output-utils/dist/index.mjs");
        if (typeof bo.readBuildOutput !== "function") throw new Error("missing readBuildOutput export");
        const eff = await import(base + "/@tsukuyomi/effect-workerd.mjs");
        for (const k of ["Context", "Data", "Effect", "Option", "Result"]) {
          if (!(k in eff)) throw new Error("missing effect export: " + k);
        }
        console.log("cf-runtime check ok");
      ' "$out/node_modules"
      "$out/bin/workerd" --version
      runHook postInstallCheck
    '';
    meta = {
      description = "Direct miniflare + workerd runtime bundle for Build Output v1 local dev (zero vp, zero wrangler)";
      homepage = "https://github.com/cloudflare/workers-sdk";
      platforms = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    };
  };
}
