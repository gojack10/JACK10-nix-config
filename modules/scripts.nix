{ config, lib, pkgs, configSource, hostname, ... }:

let
  tmux = config.programs.tmux.package;
  # The tmux build: a GitHub source names its owner/repo@commit (Jack's fork).
  tmuxSource = lib.optionalString (tmux.src ? owner && tmux.src ? rev)
    " ${tmux.src.owner}/${tmux.src.repo}@${lib.substring 0 7 tmux.src.rev}";
  # The Ultra pilot approves the original apps, not an OAuth client copied
  # into a fork. Keep these exact release binaries out of the normal Pi PATH.
  ultraEnabled = hostname == "m5-max";
  ultraApps = pkgs.runCommand "pi-ultra-1.12.0-fx-0.0.21" {
    pi = pkgs.fetchurl {
      url = "https://github.com/earendil-works/pi/releases/download/v1.12.0/pi-darwin-arm64.tar.gz";
      hash = "sha256-+/SouvVF0/Agx19pvEpCIsytXDClJsF9VHFtfHBp8gg=";
    };
    fx = pkgs.fetchurl {
      url = "https://github.com/vercel-labs/fx/releases/download/v0.0.21/fx-macos-aarch64.tar.gz";
      hash = "sha256-ofeZy3jUMZjeIKoeykkv28yaKR2/oksqGDovgPqB0+s=";
    };
  } ''
    mkdir -p "$out/meter"
    tar -xzf "$pi" -C "$out"
    tar -xzf "$fx" -C "$out/meter"
  '';
  # Run fx login and usage in the same private, non-project directory. No
  # inherited API keys, Pi login, unrelated fx workspace or paid fallback.
  ultraFx = pkgs.writeShellScript "pi-ultra-fx" ''
    set -eu
    umask 077
    dir="$HOME/.local/share/pi-ultra/meter"
    mkdir -p "$dir"
    cd "$dir"
    exec /usr/bin/env -i HOME="$dir" PATH=/usr/bin:/bin TERM="''${TERM:-xterm-256color}" \
      FX_PROVIDER=google ${ultraApps}/meter/fx "$@"
  '';
  piUltra = pkgs.writeShellScript "pi-ultra" (''
    ULTRA_PI=${ultraApps}/pi
    ULTRA_FX=${ultraFx}
    ULTRA_REFRESH=${agentQuotaRefresh}
  '' + builtins.readFile ../scripts/pi-ultra);
  # Reads every agent's plan quota for tmux-oil's footer. tmux-oil runs it in
  # the background; Claude Code's status line runs the ~/.local/bin copy. It
  # loads Pi's TypeScript refresh module, which needs Node's type stripping.
  agentQuotaRefresh = pkgs.writeShellScript "agent-quota-refresh" ''
    ${lib.optionalString ultraEnabled "export TMUX_OIL_FX=${ultraFx}"}
    exec ${pkgs.nodejs_24 or pkgs.nodejs}/bin/node ${../scripts/agent-quota-refresh} "$@"
  '';
  tmuxOil = pkgs.writeShellApplication {
    name = "tmux-oil";
    runtimeInputs = [ tmux pkgs.neovim ];
    # Consume the same shared editor preferences as the regular Nix editor,
    # then apply only the tree-menu-specific profile to the session buffer.
    text = ''
      export TMUX_OIL_SHARED_CONFIG=${./editor/files/shared.lua}
      export TMUX_OIL_TREE_MENU_CONFIG=${./editor/files/tree-menu-specific.lua}
      ${lib.optionalString ultraEnabled "export TMUX_OIL_ULTRA=1"}
      export TMUX_OIL_QUOTA_REFRESH=${agentQuotaRefresh}
      export TMUX_OIL_BUILD='${configSource} - tmux ${tmux.version}${tmuxSource}'
    '' + builtins.readFile ../scripts/tmux-oil;
  };
in {
  # Scripts sourced from ../scripts/ are managed by Home Manager and linked to ~/.local/bin.
  # Add new script entries below following the same pattern.

  home.file.".local/bin/worker" = {
    source = ../scripts/worker;
    executable = true;
    force = true;
  };

  home.file.".local/bin/cos" = {
    source = ../scripts/cos;
    executable = true;
    force = true;
  };

  home.file.".local/bin/cofounder" = {
    source = ../scripts/cofounder;
    executable = true;
    force = true;
  };

  home.file.".local/bin/jack" = {
    source = ../scripts/jack;
    executable = true;
    force = true;
  };

  home.file.".local/bin/rip" = {
    source = ../scripts/rip;
    executable = true;
    force = true;
  };

  home.file.".local/bin/music" = {
    source = ../scripts/music;
    executable = true;
    force = true;
  };

  home.file.".local/bin/transcribe" = {
    source = ../scripts/transcribe;
    executable = true;
    force = true;
  };

  home.file.".local/bin/hms" = {
    source = ../scripts/hms;
    executable = true;
    force = true;
  };

  home.file.".local/bin/pi-ultra" = lib.mkIf ultraEnabled {
    source = piUltra;
    executable = true;
  };

  home.file.".local/bin/pi-setup" = {
    source = ../scripts/pi-setup;
    executable = true;
    force = true;
  };

  home.file.".local/bin/pi-update" = {
    source = ../scripts/pi-update;
    executable = true;
    force = true;
  };

  home.file.".local/bin/pi-patches" = {
    source = ../scripts/pi-patches;
    executable = true;
    force = true;
  };

  home.file.".local/bin/pi-push" = {
    source = ../scripts/pi-push;
    executable = true;
    force = true;
  };

  home.file.".local/bin/tmux-oil" = {
    source = "${tmuxOil}/bin/tmux-oil";
    executable = true;
    force = true;
  };

  home.file.".local/bin/agent-quota-refresh" = {
    source = agentQuotaRefresh;
    executable = true;
    force = true;
  };

  home.file.".local/bin/stimulant" = lib.mkIf pkgs.stdenv.isDarwin {
    source = ../scripts/stimulant;
    executable = true;
    force = true;
  };

  home.file.".local/bin/tmux-restart" = {
    executable = true;
    force = true;
    text = ''
      #!/bin/sh
      set -eu

      bin='${config.programs.tmux.package}/bin/tmux'
      save='${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/save.sh'
      restore='${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/restore.sh'
      helper="__tmux_restore_$$"
      log="$HOME/.cache/tmux-restart.log"

      mkdir -p "$HOME/.cache"
      "$bin" set-option -g @resurrect-processes ':all:'
      "$save" quiet
      nohup sh -c '
        set -eu
        sleep 1
        TMUX= "$1" kill-server
        TMUX= "$1" new-session -d -c "$HOME" -s "$3" \
          "\"$1\" set-option -g @resurrect-processes :all:; exec \"$2\""
      ' sh "$bin" "$restore" "$helper" >"$log" 2>&1 &

      printf 'tmux saved; server will restart and restore. Reattach with: tmux attach\n'
    '';
  };
}
