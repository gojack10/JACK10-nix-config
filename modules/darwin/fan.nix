{ pkgs, lib, ... }:

# macOS fan control. Builds the smc userspace client (scripts/system/smc.c),
# the longevity auto-curve daemon (scripts/system/fan-daemon.c), and the
# spinning-rotor TUI (packages/fan-tui) as Nix derivations, and installs the
# unified `fan` CLI/TUI entrypoint to ~/.local/bin/fan.
#
# Run `fan` in a terminal for the interactive TUI, `fan status` for a one-shot
# summary, or `fan install` once to install the root LaunchDaemon
# (`com.jack.fan-auto`) so the longevity curve stays active across reboots and
# sleep/wake.
#
# See scripts/system/smc.c and scripts/system/fan-daemon.c for details:
#   F0md/F1md = mode (0=auto, 1=manual)
#   F0Tg/F1Tg = target RPM

let
  smc = pkgs.stdenv.mkDerivation {
    pname = "smc";
    version = "0.1.0";

    src = builtins.path {
      path = ../../scripts/system/smc.c;
      name = "smc.c";
    };
    dontUnpack = true;

    buildPhase = ''
      runHook preBuild
      $CC -O2 -Wall -framework IOKit -framework CoreFoundation "$src" -o smc
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 smc $out/bin/smc
      runHook postInstall
    '';

    meta = {
      description = "Apple Silicon AppleSMC userspace client (read/write/list/info)";
      platforms = lib.platforms.darwin;
    };
  };

  fan-daemon = pkgs.stdenv.mkDerivation {
    pname = "fan-daemon";
    version = "0.1.0";

    src = builtins.path {
      path = ../../scripts/system/fan-daemon.c;
      name = "fan-daemon.c";
    };
    dontUnpack = true;

    buildPhase = ''
      runHook preBuild
      $CC -O2 -Wall -Wextra -Werror -framework IOKit -framework CoreFoundation "$src" -o fan-daemon
      runHook postBuild
    '';

    checkPhase = ''
      ./fan-daemon --self-test
    '';
    doCheck = true;

    installPhase = ''
      runHook preInstall
      install -Dm755 fan-daemon $out/bin/fan-daemon
      runHook postInstall
    '';

    meta = {
      description = "Longevity-focused Apple Silicon fan controller daemon";
      platforms = lib.platforms.darwin;
    };
  };

  fan-tui = pkgs.callPackage ../../packages/fan-tui {
    nodejs = pkgs.nodejs_24 or pkgs.nodejs;
    inherit fan-daemon;
  };

  fan-cli = pkgs.writeShellScript "fan" (''
    export SMC="''${SMC:-${smc}/bin/smc}"
    export FAN_DAEMON="''${FAN_DAEMON:-${fan-daemon}/bin/fan-daemon}"
    export FAN_TUI="''${FAN_TUI:-${fan-tui}/bin/fan-tui}"
  '' + builtins.readFile ../../scripts/system/fan-mac);
in
{
  home.packages = [ smc fan-daemon ];

  home.file.".local/bin/fan" = {
    source = fan-cli;
    executable = true;
    force = true;
  };
}
