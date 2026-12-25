{
  lib,
  rustPlatform,
  fetchFromGitHub,
  pkg-config,
  aws-lc,
}:
let
  version = "0.2.0-unstable-2026-12-15";
  rev = "10cfab29b5205755a65902305bdf5f796fd5d5ac";
in
rustPlatform.buildRustPackage {
  pname = "ael";
  inherit version;

  src = fetchFromGitHub {
    owner = "totto2727-org";
    repo = "ael";
    inherit rev;
    hash = "sha256-cRV/ruP85h8U9lNEnJ1jpN1sFoLof1Vx+9/08tbzHsg=";
  };

  cargoHash = "sha256-zJt7D6ReGqJwCTnd7U2WvZSsqW4cHLmjWl2sc16/zi8=";

  nativeBuildInputs = [
    pkg-config
  ];

  buildInputs = [
    aws-lc
  ];

  # Build the native CLI binary; exclude the wasm workspace member.
  cargoBuildFlags = [
    "-p"
    "ael-cli"
  ];

  doCheck = false;
  doInstallCheck = true;

  installCheckPhase = ''
    runHook preInstallCheck
    $out/bin/ael --version
    $out/bin/ael --help > /dev/null
    runHook postInstallCheck
  '';

  meta = {
    description = "Agentic Engineering Language (AEL) command-line interface";
    homepage = "https://github.com/totto2727-org/ael";
    license = lib.licenses.asl20;
    mainProgram = "ael";
    platforms = lib.platforms.linux ++ [ "aarch64-darwin" ];
  };
}
