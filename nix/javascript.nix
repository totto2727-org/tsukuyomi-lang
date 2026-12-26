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
  vpVersion = "1.12.0";
  vitePlusCoreVersion = "8.4.5000";
  cfVitePluginVersion = "2.2.3";
  lightningcssVersion = "1.33.0";
  yukuVersion = "0.30.2";
  tsrsVersion = "7.1.0";
  oxfmtVersion = "0.84.0";
  oxlintVersion = "1.99.0";
  vpBindings = {
    darwin-arm64 = "sha512-o0LryCQhmrpQZJtU15960PDJP4OWz534SjSA/o1OyQtMlPwlJE/ZUMmLGVA3MWIz8SOA/LyyAoNwq99yLTfGSg==";
    linux-arm64-gnu = "sha512-Z39gdQq5m25c3KpuMzR75SILsevns+G0slRAQRTJWCy3B7b76uxKzL3C+oGpTTWNKBoKsUpTi/EwMJ9VGuy5pA==";
    linux-x64-gnu = "sha512-nTWP6Gs6/qt2hamI5ZRSztic8mGSUOCN2T+IYYEh7cNWLGAChjnyWS1U1MvZlB3bXjf4gBcIM9cmSqTjnmafhw==";
  };
  lightningcssBindings = {
    darwin-arm64 = "sha512-Sciaz8eenNTKn9b3t7+xr0ipTp9YxKQY4npwQ3mrRuL0BAVHBLyZxofhaKBAVtzmtRZ/zTyo0/to4B1uWG/Djg==";
    linux-arm64-gnu = "sha512-j2v/itmy4HlNxlc6voKXYgBqNi0Ng2LShg4z7GufpEgs05P+2suBVyi9I6YHq5uoVFx9ETin3eCEhLVyXGQnKg==";
    linux-x64-gnu = "sha512-ar+Ju7LmcN0Jo4FpL4hpFybwNG9/3A/Br5KW2n2jyODg3MEZXaDYADdemoNS+BDNfMgKvylJLj4S5tyRActuAg==";
  };
  yukuBindings = {
    darwin-arm64 = "sha512-OiAT1wBr+OE73Z4Q95CysZUwMhKPxhdJ5HpdmsUSjtbttTxgjebQb7KJFp6o4Zw0tkSDXkKLjnu8PajmG5aUdg==";
    linux-arm64 = "sha512-/IfXZZCM1Uu9+tjMpba1NUqYsOCXg+4C2L5P8ZurcXK5tsIfsVaHhK9dXStc89GFOHVzNjGuLG1so84kwdp7Mw==";
    linux-x64 = "sha512-eBetIcKNwdauAAmTSX7NBvwip1xNHWRmtRUMZLJENYdtN/fTO9rjzcBj32gvgmRGN+H4U9CexafALqsIgLlznw==";
  };
  tsrsBindings = {
    darwin-arm64 = "sha512-n+Wyajwi6dKXjlyUS7Qh3LVUbJTgUEi1y6C+/s0hMt+zzq/E5F0gtqC8WhUHbxhJeYFR7XFD3TzZVO/hC6n3Qg==";
    linux-arm64-gnu = "sha512-/Ej76GLto1RIHJsQIKnkCqis0aIVi6BK0Y5WE+ZOAXCTlHiOOZFoQJP4BelIF5hM3wcO430xw/SkemjiuILPJw==";
    linux-x64-gnu = "sha512-V7kG7ZCcySzxBL5pGMbUhJjCkKvWqWLsnLijMHaaXMxTRl233RS2uezDWQEQPfn+fBtPSXDMCDmifLVh9G0Tvg==";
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
  unpackEffect =
    unpack "@noble/hashes" "2.0.1"
      "sha512-XlOlEbQcE9fmuXxrVTXCTlG2nlRXa9Rj3rr5Ue/+tX+nmkgbX720YHh0VR3hBF9xDvwnb8D2shVGOwNx+ulArw=="
    + unpack "effect" "4.1.5"
      "sha512-xyR20KhQI0vg2gD8ILUSQRTTESEYJ0JKdP+QD8J37xbwPTqXRxFM/l0+vUVD9fuSvoYruoTqyt33C4FZv1s4TQ==";
  unpackViteCore =
    unpackAs "@voidzero-dev/vite-plus-core" "vite" vitePlusCoreVersion
      "sha512-5kN7qyccFYGqSuC8mgjMw6laB071PtCHRegdIH4VEEqtJKBW08m/tKXD2e1e5AsUuXT9JTvIsmvt6zJDyVNMdA=="
    + ''
      mkdir -p "$out/node_modules/@voidzero-dev"
      ln -s ../vite "$out/node_modules/@voidzero-dev/vite-plus-core"
    ''
    + unpack "@oxc-project/types" "0.163.0"
      "sha512-qhrnX/CaAe5hmDfzReWpZifJ7hJ7hfR4ChsDF355GjyoQAJjB2wXy5aFvJqpNCu1sEevUO45REl7JgtF1X+y8w=="
    + unpack "lightningcss" lightningcssVersion
      "sha512-WkUDrojuJs0xkgGf2udWxa3yGBRxPtxUkB79i6aCZLRgc7PM8fZe9TosfPDcvEpQZbuFASnHYmRLBLUbmLOIIA=="
    + unpack "lightningcss-${platform}" lightningcssVersion lightningcssBindings.${platform}
    + unpack "detect-libc" "2.1.2"
      "sha512-Btj2BOOO83o3WyH59e8MgXsxEQVcarkUOpEYrubB0urwnN10yQ364rsiByU11nZlqWYZm05i/of7io4mzihBtQ=="
    + unpack "postcss" "8.5.35"
      "sha512-BcO2AITrmcLMT9E6ePMePF2b8zIO3bDQrwcojnCZFncJ0V5cdITS09TOST7mj1wm/lCCMPmwkYUX3kY5zdLifA=="
    + unpack "nanoid" "3.3.20"
      "sha512-uKdg2G3GNCKQn9byYOpxbGqrT2fGO5KRt5J/8b3pok8rT6qxGWF6hxMyJiEYtAf+FVyYuD9hRaDqX5uPFYJ4ZQ=="
    + unpack "picocolors" "1.1.1"
      "sha512-xceH2snhtb5M9liqDsmEw56le376mTZkEX/jEb/RxNFyegNul7eNslCXP9FDj/Lcu0X8KEyMceP2ntpaHrDEVA=="
    + unpack "source-map-js" "1.3.0"
      "sha512-pdUVfIWcK0kCgK831ibqkZDcL7I9zljjOu0TQFnA+fiQ6y1CYqYB7RkTOHHO45FGMg5P/Mvk/+4ToQ7gAYAL5Q=="
    + unpack "yuku" yukuVersion
      "sha512-kKeUUOX5Y8a0Yl21BVoNQKn0peozBH9TNmu2Y/8JR6ZaHwB4oMwhGq2MPbyvXt/ikIs0cSJo6BB8UATceEKW6A=="
    + unpack "@yuku-toolchain/${sharpPlatform}" yukuVersion yukuBindings.${sharpPlatform}
    + unpack "tsrs" tsrsVersion
      "sha512-6jCusprYTL125HEU/mbIkbNgGSz7WUCS5Hc6hWdRMffyNhJLOp/C0g83wl6To6woL+zIc7PKpHbMWSkQU+1DFA=="
    + unpack "@tsrs/${platform}" tsrsVersion tsrsBindings.${platform}
    + lib.optionalString stdenv.hostPlatform.isDarwin (
      unpack "fsevents" "2.3.3"
        "sha512-5xoDfX+fL7faATnagmWPpbFtwh/R77WmMMqqHGS65C3vvB0YHrgF+B1YmZ3441tMj5n63k0212XNoJwzlhffQw=="
    );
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
      "sha512-yzyRonQ9qjBl2nyeY0t5/7K6j54Liqfi7zPRCn+GH1a+sIAUG+PMatjpIeKyZKgphmKmvtl5nX7xa3J6RJMqgQ=="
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
  unpackCfVitePlugin =
    unpack "@cloudflare/vite-plugin" cfVitePluginVersion
      "sha512-Xys51p6qK30VVwFZXKW5mr0VTYUvWfpsFJ4sOn5VuzULRAWP1MubExcJAUj1s5UDi5duPaFOpvSOTBokqUvKeQ=="
    + unpack "@cloudflare/unenv-preset" "2.16.2"
      "sha512-JBP1+Z7ZSNG/d4mRP+y8VC5dka3tZVMLEZRvS+rzQ4DGV1EoxRFQckcJTTkXbHSQiTj0DtNI01Zwb/V2fX0mvQ=="
    + unpack "unenv" "2.0.0-rc.24"
      "sha512-i7qRCmY42zmCwnYlh9H2SvLEypEFGye5iRmEMKjcGi7zk9UquigRjFtTLz0TYqr0ZGLZhaMHl/foy1bZR+Cwlw=="
    + unpack "pathe" "2.0.3"
      "sha512-WUjGcAqP1gQacoQe+OBJsFA7Ld4DyXuUIjZ5cc75cLHvJ7dtNsTugphxIADwspS+AraAUePCKrSVtPLFj/F88w==";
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
  effect = runCommand "effect-4.1.5" { } unpackEffect;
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
      ${unpackViteCore}
      chmod +x \
        "$out/node_modules/vite-plus/bin/vp" \
        "$out/node_modules/vite/dist/vite/bin/vite.js" \
        "$out/node_modules/oxfmt/bin/oxfmt" \
        "$out/node_modules/oxlint/bin/oxlint"
      if [ -f "$out/node_modules/@tsrs/${platform}/tsrs" ]; then
        chmod +x "$out/node_modules/@tsrs/${platform}/tsrs"
      fi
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
      HOME="$smoke/home" "$out/bin/vp" dev --help >/dev/null
      printf '{\n  "name": "vp-smoke",\n  "private": true\n}\n' > "$smoke/package.json"
      printf 'export default {\n  fmt: { semi: false, singleQuote: true },\n  lint: {},\n}\n' > "$smoke/vite.config.mjs"
      printf 'export const ok = 1\n' > "$smoke/ok.mjs"
      (cd "$smoke" && HOME="$smoke/home" "$out/bin/vp" check --deny-warnings)
      rm -rf "$smoke"
      runHook postInstallCheck
    '';
    meta = {
      description = "Vite+ (vp) JS/TS/JSON formatter, linter, and dev server";
      homepage = "https://viteplus.dev";
      mainProgram = "vp";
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
  cfViteNodeModules = stdenv.mkDerivation {
    pname = "cf-vite-node-modules";
    version = "${cfVitePluginVersion}-vp-${vpVersion}";
    dontUnpack = true;
    dontBuild = true;
    dontStrip = true;
    nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [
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
      ${unpack "vite-plus" vpVersion "sha512-J0WhghI4/pbrmVAfdOOXcd7GdHJR2qyClgSLVPv/xY3OIw+vSmZ+WZctJTw2o2KMQfSvsSv1eFzHuR3q8vN+RA=="}
      ${unpack "@voidzero-dev/vite-plus-${platform}" vpVersion vpBindings.${platform}}
      ${unpackViteCore}
      ${unpackCfRuntime}
      ${unpackCfVitePlugin}
      ${unpackEffect}
      chmod +x \
        "$out/node_modules/vite-plus/bin/vp" \
        "$out/node_modules/vite/dist/vite/bin/vite.js" \
        "$out/node_modules/@cloudflare/workerd-${workerdPlatform}/bin/workerd"
      if [ -f "$out/node_modules/workerd/bin/workerd" ]; then
        chmod +x "$out/node_modules/workerd/bin/workerd"
      fi
      if [ -f "$out/node_modules/@tsrs/${platform}/tsrs" ]; then
        chmod +x "$out/node_modules/@tsrs/${platform}/tsrs"
      fi
      if [ -d "$out/node_modules/vite-plus/templates" ]; then
        find "$out/node_modules/vite-plus/templates" -type f -exec chmod a-x {} +
      fi
      mkdir -p "$out/node_modules/.bin"
      ln -s ../vite-plus/bin/vp "$out/node_modules/.bin/vp"
      ln -s ../vite/dist/vite/bin/vite.js "$out/node_modules/.bin/vite"
      ln -s ../workerd/bin/workerd "$out/node_modules/.bin/workerd"
      runHook postInstall
    '';
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck
      test ! -e "$out/node_modules/wrangler"
      ${nodejs}/bin/node --input-type=module -e '
        const base = process.argv[1];
        await import(base + "/vite/dist/vite/node/index.js");
        const plugin = await import(base + "/@cloudflare/vite-plugin/dist/index.mjs");
        if (typeof plugin.cloudflare !== "function") throw new Error("missing cloudflare export");
        await import(base + "/miniflare/dist/src/index.js");
        await import(base + "/effect/dist/index.js");
        console.log("cf-vite-node-modules check ok");
      ' "$out/node_modules"
      "$out/node_modules/@cloudflare/workerd-${workerdPlatform}/bin/workerd" --version
      runHook postInstallCheck
    '';
    meta = {
      description = "Offline node_modules bundle for Vite+ dev server with @cloudflare/vite-plugin (no wrangler)";
      homepage = "https://github.com/cloudflare/workers-sdk";
      platforms = [
        "aarch64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    };
  };
}
