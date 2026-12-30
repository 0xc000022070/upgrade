{
  lib,
  config,
  path,
  stdenv,
  fetchFromGitHub,
  runCommand,
}:

let
  android = import path {
    inherit config;
    localSystem = stdenv.buildPlatform;
    crossSystem = lib.systems.examples.aarch64-android-prebuilt // {
      androidSdkVersion = "24";
    };
  };
  tinyasr = android.rustPlatform.buildRustPackage {
    pname = "tinyasr";
    version = "0.1.0";

    src = fetchFromGitHub {
      owner = "dkaraush";
      repo = "tinyasr";
      rev = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84";
      sparseCheckout = [
        "src"
        "include"
      ];
      hash = "sha256-8jUS5RIQDTKAw7uI62+yPXsKlNElJyXKREMPZa+gKt8=";
    };

    cargoLock.lockFile = ./Cargo.lock;
    postPatch = ''
      ln -s ${./Cargo.lock} Cargo.lock
      substituteInPlace Cargo.toml \
        --replace-fail '"rlib", "staticlib"' '"cdylib"'
    '';
    buildFeatures = [ "c-api" ];
    doCheck = false;
    dontFixup = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 target/*/release/libtinyasr.so $out/lib/libtinyasr.so
      runHook postInstall
    '';
  };
in
runCommand "tinyasr-android" { } ''
  install -Dm755 ${tinyasr}/lib/libtinyasr.so $out/arm64-v8a/libtinyasr.so
''
