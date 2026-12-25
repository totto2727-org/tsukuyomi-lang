{
  lib,
  rustPlatform,
  fetchFromGitLab,
  cmake,
  pkg-config,
  python3,
}:
let
  version = "5.5.0";
in
rustPlatform.buildRustPackage {
  pname = "fsl";
  inherit version;

  src = fetchFromGitLab {
    owner = "fsl-lang";
    repo = "fsl";
    rev = "d67ffaa46386596b4d1677bb38313e7c00278aca";
    hash = "sha256-1nxPSEv7Yb7g2B+8tEfgivfGZ5xRDFVt1of8lJCXwVE=";
  };

  cargoRoot = "rust";
  buildAndTestSubdir = "rust";
  cargoHash = "sha256-aR5/BSVYk4VEc/+E21bNjJ7edETK8rICBaE0HuWoKw4=";

  nativeBuildInputs = [
    cmake
    pkg-config
    python3
  ];

  dontUseCmakeConfigure = true;

  # Build the native CLI and LSP binaries; exclude the wasm workspace members.
  cargoBuildFlags = [
    "-p"
    "fslc-rust"
    "-p"
    "fsl-lsp"
  ];

  # The full workspace test suite exercises 400+ integration fixtures; run the
  # upstream release smoke checks (CLI version, Z3 verification, LSP handshake)
  # during installCheck instead.
  doCheck = false;
  doInstallCheck = true;

  installCheckPhase = ''
    runHook preInstallCheck
    test "$($out/bin/fslc --version)" = "fslc ${version}"
    $out/bin/fslc verify examples/pm/cancel_flow.fsl > /dev/null
    frame() { printf 'Content-Length: %s\r\n\r\n%s' "''${#1}" "$1"; }
    response=$({
      frame '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"processId":null,"rootUri":null,"capabilities":{}}}'
      frame '{"jsonrpc":"2.0","method":"initialized","params":{}}'
      frame '{"jsonrpc":"2.0","id":2,"method":"shutdown","params":null}'
      frame '{"jsonrpc":"2.0","method":"exit","params":null}'
    } | $out/bin/fslc-lsp)
    grep -q '"capabilities"' <<<"$response"
    runHook postInstallCheck
  '';

  meta = {
    description = "Formal Specification Language compiler, verifier, and language server";
    homepage = "https://gitlab.com/fsl-lang/fsl";
    changelog = "https://gitlab.com/fsl-lang/fsl/-/blob/v${version}/CHANGELOG.md";
    license = lib.licenses.asl20;
    mainProgram = "fslc";
    platforms = lib.platforms.linux ++ [ "aarch64-darwin" ];
  };
}
