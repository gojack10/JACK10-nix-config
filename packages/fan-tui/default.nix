{
  lib,
  stdenv,
  fetchurl,
  nodejs,
  fan-daemon ? null,
}:

let
  lock = builtins.fromJSON (builtins.readFile ./package-lock.json);
  npmPackages = lib.filterAttrs (
    name: pkg: lib.hasPrefix "node_modules/" name && pkg ? resolved && pkg ? integrity
  ) lock.packages;
  fetchedNpmPackages = lib.mapAttrs (
    _: pkg:
    fetchurl {
      url = pkg.resolved;
      hash = pkg.integrity;
    }
  ) npmPackages;
in
stdenv.mkDerivation {
  pname = "fan-tui";
  version = lock.version or "0.1.0";

  src = lib.cleanSourceWith {
    src = ./.;
    filter =
      path: _type:
      let
        base = baseNameOf path;
      in
      base != ".build" && base != "node_modules" && base != "default.nix";
  };

  buildPhase = ''
    runHook preBuild
    $CC -O2 -Wall -Wextra -Werror -framework IOKit -framework CoreFoundation \
      native/fan-sense.c -o fan-sense
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall

    share="$out/share/fan-tui"
    libexec="$out/libexec/fan-tui"
    mkdir -p "$share" "$libexec" "$out/bin"

    install -Dm755 fan-sense "$libexec/fan-sense"
    cp package.json "$share/package.json"
    cp -R src "$share/src"

    ${lib.concatStringsSep "\n" (
      lib.mapAttrsToList (pkgPath: tarball: ''
        mkdir -p "$share/${pkgPath}"
        tar -xzf ${tarball} --strip-components=1 -C "$share/${pkgPath}"
      '') fetchedNpmPackages
    )}

    {
      cat <<'EOF'
    #!/usr/bin/env bash
    set -euo pipefail
    export COLORTERM="''${COLORTERM:-truecolor}"
    if [ -z "''${TERM:-}" ] || [ "''${TERM}" = "dumb" ]; then
      export TERM="xterm-256color"
    fi
    EOF
      printf 'export FAN_TUI_SENSE="''${FAN_TUI_SENSE:-%s}"\n' "$libexec/fan-sense"
      ${lib.optionalString (fan-daemon != null) ''
        printf 'export FAN_TUI_PROBE="''${FAN_TUI_PROBE:-%s}"\n' '${fan-daemon}/bin/fan-daemon'
      ''}
      printf 'exec %q %q "$@"\n' '${nodejs}/bin/node' "$share/src/app.ts"
    } > "$out/bin/fan-tui"
    chmod 0755 "$out/bin/fan-tui"

    runHook postInstall
  '';

  doInstallCheck = true;
  installCheckPhase = ''
    runHook preInstallCheck

    now=$(date +%s)
    cat > "$TMPDIR/normal.status" <<STATUS
    updated_epoch=$now
    pid=1234
    mode=auto
    state=active
    reason=die
    cpu_max_c=64.2
    gpu_max_c=52.1
    die_max_c=64.2
    chassis_max_c=31.0
    fw_req_rpm=1350
    thermal_pressure=0
    thermal_pressure_label=nominal
    demand_rpm=2600
    target_rpm=2600
    max_cap_rpm=5500
    base_cap_rpm=5500
    boost_cap_rpm=6500
    boost_tier=0
    fan_count=2
    fan0_rpm=2598
    fan0_target=2600
    fan0_min=1350
    fan0_max=5349
    fan0_mode=manual
    fan1_rpm=2604
    fan1_target=2600
    fan1_min=1350
    fan1_max=5777
    fan1_mode=manual
    STATUS

    out_wide=$(FAN_TUI_SENSE=off "$out/bin/fan-tui" --test --cols 100 --rows 30 --status-file "$TMPDIR/normal.status")
    echo "$out_wide" | grep -q "2,601 rpm"
    echo "$out_wide" | grep -q "cap 5,500"
    echo "$out_wide" | grep -q "3,000 rpm"

    out_narrow=$(FAN_TUI_SENSE=off "$out/bin/fan-tui" --test --cols 56 --rows 34 --status-file "$TMPDIR/normal.status")
    echo "$out_narrow" | grep -q "longevity curve"

    cat > "$TMPDIR/boost.status" <<STATUS
    updated_epoch=$now
    pid=1234
    mode=auto
    state=active
    reason=thermal-boost
    cpu_max_c=88.5
    gpu_max_c=82.0
    die_max_c=88.5
    chassis_max_c=38.4
    fw_req_rpm=5349
    thermal_pressure=1
    thermal_pressure_label=fair
    demand_rpm=6000
    target_rpm=6000
    max_cap_rpm=6000
    base_cap_rpm=5500
    boost_cap_rpm=6500
    boost_tier=1
    fan_count=2
    fan0_rpm=5990
    fan0_target=6000
    fan0_min=1350
    fan0_max=5349
    fan0_mode=manual
    fan1_rpm=6010
    fan1_target=6000
    fan1_min=1350
    fan1_max=5777
    fan1_mode=manual
    STATUS

    out_boost=$(FAN_TUI_SENSE=off "$out/bin/fan-tui" --test --cols 100 --rows 30 --status-file "$TMPDIR/boost.status")
    echo "$out_boost" | grep -q "AUTO · BOOST 1"
    echo "$out_boost" | grep -q "cap 6,000 (boost 1)"
    echo "$out_boost" | grep -q "fair"

    runHook postInstallCheck
  '';

  meta = {
    description = "Spinning-rotor terminal UI for macOS AppleSMC fan control";
    mainProgram = "fan-tui";
    platforms = lib.platforms.darwin;
  };
}
