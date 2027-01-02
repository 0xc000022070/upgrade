{
  pkgs,
  src,
  pipeline,
}:

let
  inherit (pkgs) lib;

  systems = [ "x86_64-linux" ];
  generated = [
    "check"
    "test"
    "analyze"
  ];
  gates = [
    "check"
    "test"
    "analyze"
    "engine-gate"
    "chat-gate"
    "quic-gate"
    "pub-verify"
  ];

  program =
    name: exe: runtimeInputs: text:
    pkgs.runCommand name { } ''
      mkdir -p $out/bin
      ln -s ${
        lib.getExe (pkgs.writeShellApplication { inherit name runtimeInputs text; })
      } $out/bin/${exe}
    '';

  deploy =
    program "pipeline-deploy" "build"
      [
        pkgs.nix
        pkgs.git
        pkgs.coreutils
        pkgs.gnused
        pkgs.gawk
        pkgs.jdk21
      ]
      ''
        handsets=d6b7cdfb8d0a5c0017e317b7db27f3fb3ce0b3f650f28ca6b989c4582f5d7e5e
        die() {
          echo "deploy: $*" >&2
          exit 1
        }

        for secret in keystore keystore-password; do
          [[ -s ''${CHI_SECRETS:?}/$secret ]] || die "no $secret secret; chi looks it up as ''${CHI_REPO//\//.}.$CHI_ENV.$secret"
        done
        export ANDROID_USER_HOME=$CHI_SECRETS/android
        mkdir -p "$ANDROID_USER_HOME"
        cp "$CHI_SECRETS/keystore" "$ANDROID_USER_HOME/debug.keystore"
        have=$(keytool -list -v -keystore "$ANDROID_USER_HOME/debug.keystore" -storepass:file "$CHI_SECRETS/keystore-password" -alias androiddebugkey |
          awk '/SHA256:/ {print $2; exit}' | tr -d : | tr A-F a-f) ||
          die "the keystore secret does not open with keystore-password as a debug keystore holding androiddebugkey"
        [[ $have == "$handsets" ]] ||
          die "the keystore secret signs as $have; the handsets hold builds signed as $handsets by the debug keystore on nyx, and an apk under any other key installs only after an uninstall, which wipes their real data. Refusing to build it"

        if [[ -z ''${CHI_COMMIT_COUNT:-} ]]; then
          [[ $(git rev-parse --is-shallow-repository 2>/dev/null) == false ]] ||
            die "no CHI_COMMIT_COUNT and no full git history here; the build number is the commit count at the commit plus 10, as tool/deploy.sh stamps it, and a guessed one downgrades or collides with what the handsets hold"
          CHI_COMMIT_COUNT=$(git rev-list --count "''${CHI_COMMIT:-HEAD}")
        fi
        name=$(sed -n 's/^version:[[:space:]]*\([^+[:space:]]\{1,\}\).*$/\1/p' pubspec.yaml)
        code=$((CHI_COMMIT_COUNT + 10))
        sha=''${CHI_COMMIT:?}
        sha=''${sha:0:7}
        nix develop path:${src} -c tool/deploy.sh compile path:${src} "$name" "$code" "$sha" "''${CHI_OUT:?}/upgrade-$name-$code-$sha.apk"
        echo "$name+$code" >"$CHI_OUT/version"
      '';

  recipe =
    name: runtimeInputs: text:
    lib.nameValuePair "recipe-${name}" (program "recipe-${name}" "run" runtimeInputs text);
in
{
  pipelines.deploy = {
    on.push.branches = [ "main" ];
    env = "development";
    inherit systems;
    secrets = [
      "keystore"
      "keystore-password"
    ];
    apps = [
      {
        id = "dev.luisnquin.upgrade";
        platform = "android";
        artifact = "*.apk";
      }
    ];
    install = "auto";
    steps = true;
  };

  routines = {
    deps-update = {
      on.cron = "0 9 */2 * *";
      skill = "deps-update";
      timeout = 3600;
      output = "pr";
      recipes = [ "audit" ] ++ gates;
    };
    review = {
      on.event = "push";
      skill = "review";
      timeout = 1800;
      output = "note";
      recipes = [
        "check"
        "test"
      ];
    };
  };

  steps = pipeline.mkPipeline {
    name = "pipeline-deploy-steps";
    steps = [ (pipeline.steps.releaseNotes { }) ];
  };

  recipes = lib.genAttrs ([ "audit" ] ++ gates) (_: {
    inherit systems;
  });

  packages = {
    pipeline-deploy = deploy;
  }
  // lib.listToAttrs (
    map (
      gate:
      recipe gate [
        pkgs.nix
        pkgs.git
      ] ''
        ${lib.optionalString (lib.elem gate generated) "nix develop path:${src} -c sh -c 'just pub-build && (cd widgetbook && flutter pub get) && just gen'"}
        nix develop path:${src} -c just ${gate}
      ''
    ) gates
    ++ [
      (recipe "audit" [ pkgs.osv-scanner ] ''
        lockfiles=()
        shopt -s nullglob
        for lockfile in pubspec.lock */pubspec.lock packages/*/pubspec.lock */Cargo.lock; do
          lockfiles+=(--lockfile "$lockfile")
        done
        osv-scanner scan source "''${lockfiles[@]}"
      '')
    ]
  );

  check = pkgs.runCommand "pipeline-deploy-refusals" { nativeBuildInputs = [ pkgs.jdk21 ]; } ''
    export CHI_SECRETS=$PWD/secrets CHI_REPO=0xc000022070/upgrade CHI_ENV=development
    mkdir "$CHI_SECRETS"
    ! ${deploy}/bin/build 2>err
    grep -q 'no keystore secret; chi looks it up as 0xc000022070.upgrade.development.keystore' err
    keytool -genkeypair -keystore "$CHI_SECRETS/keystore" -storepass android -keypass android \
      -alias androiddebugkey -keyalg RSA -dname CN=other -validity 1
    echo android >"$CHI_SECRETS/keystore-password"
    ! ${deploy}/bin/build 2>err
    grep -q 'Refusing to build it' err
    touch $out
  '';
}
