{ stdenv, fetchurl, autoPatchelfHook }:
stdenv.mkDerivation rec {
  pname = "wasmtime";
  version = "52.0.1";
  src = fetchurl {
    url = "https://github.com/bytecodealliance/wasmtime/releases/download/v${version}/wasmtime-v${version}-aarch64-linux.tar.xz";
    hash = "sha256-WBSa55Mz6FmQgATf7qw0ZIv0e2moLiVaeXFpM2X4Kco=";
  };
  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = [ stdenv.cc.cc.lib ];
  dontBuild = true;
  installPhase = ''
    install -Dm755 wasmtime "$out/bin/wasmtime"
    install -Dm644 LICENSE "$out/share/licenses/wasmtime/LICENSE"
  '';
  doInstallCheck = true;
  installCheckPhase = ''
    "$out/bin/wasmtime" --version | grep -F "wasmtime ${version} "
  '';
  meta.platforms = [ "aarch64-linux" ];
}
