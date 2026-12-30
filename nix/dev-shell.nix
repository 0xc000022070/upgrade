{ pkgs }:

let
  android = pkgs.callPackage ./android-sdk.nix { };
  sdkRoot = "${android.androidsdk}/libexec/android-sdk";
  ndkRoot = "${sdkRoot}/ndk/28.2.13676358";
  jdk = pkgs.jdk21;

  testfmt = pkgs.callPackage ./testfmt.nix { };
  prootAndroid = pkgs.callPackage ./proot-android.nix { };
  engineAndroid = pkgs.callPackage ./engine/android.nix { };
  chatAndroid = pkgs.callPackage ./chat/android.nix { };
  quicAndroid = pkgs.callPackage ./quic/android.nix { };
  tinyasrAndroid = pkgs.callPackage ./tinyasr/android.nix { };

  ghosttySrc = pkgs.callPackage ./ghostty-src.nix { };
  ghosttyVt = pkgs.callPackage ./engine/libghostty-vt.nix { };

  libghosttyRev = "3509e4219b2f47b0915c11214294c7b0d0cef601";
  libghosttySrc = pkgs.fetchFromGitHub {
    owner = "elias8";
    repo = "libghostty";
    rev = libghosttyRev;
    hash = "sha256-f6i8MMosvN2D+NdMfFGipo5CUUqv1Ilqt4mmw8dGXeQ=";
  };
in
pkgs.mkShell {
  name = "upgrade";

  packages = [
    pkgs.flutter
    pkgs.dart
    pkgs.sqlite
    pkgs.just
    pkgs.git
    testfmt
    jdk
    pkgs.cargo
    pkgs.rustc
    pkgs.clippy
    pkgs.rustfmt
    # ghostty refuses any zig but the one its build.zig names.
    pkgs.zig_0_16
    pkgs.zstd
  ];

  nativeBuildInputs = [
    pkgs.pkg-config
    pkgs.cmake
    pkgs.ninja
    pkgs.clang
  ];

  buildInputs = [
    pkgs.gtk3
    pkgs.glib
    pkgs.pcre2
    pkgs.libepoxy
    pkgs.libxkbcommon
    pkgs.libsecret
    pkgs.jsoncpp
    pkgs.dbus
    pkgs.at-spi2-core
    pkgs.libxtst
    pkgs.util-linux
    pkgs.xz
  ];

  LD_LIBRARY_PATH = pkgs.lib.makeLibraryPath [ pkgs.sqlite ];

  ANDROID_HOME = sdkRoot;
  ANDROID_SDK_ROOT = sdkRoot;
  ANDROID_NDK_ROOT = ndkRoot;
  ANDROID_NDK_HOME = ndkRoot;
  GHOSTTY_SRC = ghosttySrc;
  GHOSTTY_VT_LIB_DIR = "${ghosttyVt.dev}/lib";
  GHOSTTY_VT_INCLUDE_DIR = "${ghosttyVt.dev}/include";
  LIBGHOSTTY_SRC = libghosttySrc;
  LIBGHOSTTY_REV = libghosttyRev;
  JAVA_HOME = "${jdk}";
  PROOT_ANDROID_LIBS = prootAndroid;
  ENGINE_ANDROID_LIBS = engineAndroid;
  CHAT_ANDROID_LIBS = chatAndroid;
  QUIC_ANDROID_LIBS = quicAndroid;
  TINYASR_ANDROID_LIBS = tinyasrAndroid;
  DEPLOY_ZSTD_ANDROID = "${pkgs.pkgsCross.aarch64-multiplatform-musl.pkgsStatic.zstd.bin}/bin/zstd";

  shellHook = ''
    export UPGRADE_BUILD="$(${pkgs.git}/bin/git rev-parse --short HEAD 2>/dev/null || echo dev)"

    # Only these two keys are rewritten, because store paths move with the
    # flake lock. Every other key is kept: `flutter build` writes
    # flutter.versionCode into the same file for gradle to read back, and a
    # shell opening mid-build used to truncate it, costing the apk its version.
    if [ -d android ]; then
      props=android/local.properties
      tmp=$(mktemp "$props.XXXXXX")
      {
        printf 'sdk.dir=%s\n' ${sdkRoot}
        printf 'flutter.sdk=%s\n' ${pkgs.flutter}
        if [ -e "$props" ]; then
          ${pkgs.gnugrep}/bin/grep -vE '^(sdk\.dir|flutter\.sdk)=' "$props" || true
        fi
      } > "$tmp"
      chmod 644 "$tmp"
      mv -f "$tmp" "$props"
    fi
  '';
}
