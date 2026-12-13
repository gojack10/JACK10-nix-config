{ config, pkgs, lib, hostname, ... }:

let
  home = config.home.homeDirectory;
  logDir = "${home}/Library/Logs";

  rift = pkgs.stdenv.mkDerivation rec {
    pname = "rift";
    version = "0.9.0";

    src = pkgs.fetchurl {
      url = "https://github.com/acsandmann/rift/releases/download/v${version}/rift-app-universal-macos-${version}.tar.gz";
      hash = "sha256-B8ldfU/k3gH8WuoS40Yh7G4LipcRyODWgM3aSrdIWHo=";
    };

    sourceRoot = ".";
    dontBuild = true;
    # Preserve the upstream code signature on Rift.app so macOS Accessibility
    # permissions (TCC) recognize the bundle cleanly across rebuilds.
    dontFixup = true;

    installPhase = ''
      mkdir -p "$out/Applications" "$out/bin"
      cp -R Rift.app "$out/Applications/Rift.app"
      install -m755 rift-cli "$out/bin/rift-cli"
      ln -s ../Applications/Rift.app/Contents/MacOS/rift "$out/bin/rift"
    '';

    meta = {
      description = "Tiling window manager for macOS";
      homepage = "https://github.com/acsandmann/rift";
      platforms = lib.platforms.darwin;
    };
  };

  tinycast = pkgs.stdenv.mkDerivation rec {
    pname = "tinycast";
    version = "0.19.1";

    src = pkgs.fetchurl {
      url = "https://github.com/abue-ammar/tinycast/releases/download/v${version}/Tinycast-${version}.zip";
      hash = "sha256-hH7q9iI/oFViRpWsKl9dPUzZALejUXnSf7mXYHgn4Lc=";
    };

    nativeBuildInputs = [ pkgs.unzip ];
    dontUnpack = true;
    dontBuild = true;
    # Preserve the upstream Apple Developer ID signature and notarization ticket.
    dontFixup = true;

    installPhase = ''
      mkdir -p "$out/Applications"
      unzip -q "$src" -d "$out/Applications"
    '';

    meta = {
      description = "Native open-source macOS app launcher and Spotlight replacement";
      homepage = "https://github.com/abue-ammar/tinycast";
      platforms = lib.platforms.darwin;
    };
  };

  riftCompanion = pkgs.stdenv.mkDerivation {
    pname = "rift-companion";
    version = "0.1.0";

    src = builtins.path {
      path = ../../scripts/system/rift-companion.m;
      name = "rift-companion.m";
    };
    dontUnpack = true;

    buildPhase = ''
      runHook preBuild
      $CC -O2 -Wall -Wextra -fobjc-arc \
        -framework AppKit \
        -framework ApplicationServices \
        -framework CoreGraphics \
        -framework CoreFoundation \
        "$src" -o rift-companion
      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall
      install -Dm755 rift-companion "$out/bin/rift-companion"
      runHook postInstall
    '';

    meta = {
      description = "Rift companion for fullscreen menu bar hiding and minimized window restore";
      platforms = lib.platforms.darwin;
    };
  };

  riftConfig = ''
    # Managed by Home Manager (modules/darwin/rift.nix)
    # Port of the 10top Sway setup (modules/wayland/sway.nix + mouse.nix)

    [settings]
    animate = false
    animation_duration = 0.2
    animation_fps = 0.0
    animation_easing = "ease_in_out"

    # Tile Spaces automatically on startup (Alt+Z pauses/resumes current Space)
    default_disable = false

    # Match 10top Sway focus-follows-mouse + cursor centering without hiding cursor
    focus_follows_mouse = true
    mouse_follows_focus = true
    mouse_hides_on_focus = false

    auto_switch_workspace_on_activation = true
    auto_focus_blacklist = [
      "com.apple.dock",
      "com.apple.systemuiserver",
      "com.apple.SecurityAgent",
      "com.apple.Spotlight",
      "com.abueammar.tinycast",
    ]
    run_on_start = [
      "${riftCompanion}/bin/rift-companion daemon ${rift}/bin/rift-cli ${pkgs.jankyborders}/bin/borders",
    ]
    hot_reload = true

    [settings.layout]
    mode = "traditional"
    window_insertion_point = "next_to_selection"
    exit_fullscreen_on_move_focus = false

    [settings.layout.traditional]
    equalize_nodes = true

    [settings.layout.stack]
    # 0.0 offset + top stack_line gives Sway-like tabbed containers
    stack_offset = 0.0
    default_orientation = "horizontal"

    [settings.layout.gaps.outer]
    top = 6
    left = 6
    bottom = 6
    right = 6

    [settings.layout.gaps.inner]
    horizontal = 10
    vertical = 10

    [settings.ui.mission_control]
    enabled = false

    [settings.ui.menu_bar]
    enabled = true
    show_empty = false
    show_binding_mode = true
    mode = "all"
    active_label = "name"
    display_style = "label"
    show_fullscreen_indicator = true

    [settings.ui.stack_line]
    enabled = true
    hover = "hover"
    horiz_placement = "top"
    vert_placement = "left"
    thickness = 22.0
    spacing = 0.0

    [settings.gestures]
    enabled = false

    [settings.drag_drop]
    enabled = true
    modifier = "fn"
    action1 = "move"
    action2 = "resize"
    drop_action = "swap"
    drop_zone_fraction = 0.25
    preview = true

    [virtual_workspaces]
    # Global workspaces across displays (matches Sway's workspace model)
    mode = "global"
    enabled = true
    default_workspace_count = 9
    default_workspace = 0
    auto_assign_windows = true
    preserve_focus_per_workspace = true
    restore_windows_to_active_workspace = true
    workspace_auto_back_and_forth = false
    switch_back_when_empty = false
    prevent_wrapping = false
    reapply_app_rules_on_title_change = false
    workspace_names = ["1", "2", "3", "4", "5", "6", "7", "8", "9"]
    workspace_rules = []
    app_rules = [
      { app_id = "com.abueammar.tinycast", manage = false },
      { app_id = "com.apple.systempreferences", floating = true },
      { app_id = "com.apple.calculator", floating = true },
      { app_id = "com.apple.archiveutility", floating = true },
      { ax_subrole = "AXDialog", floating = true },
      { ax_subrole = "AXSystemDialog", floating = true },
      { ax_subrole = "AXSheet", floating = true },
      # Wine/GPTK/CrossOver game windows:
      # - Standard boot windows (e.g. Frostbite's initial AXStandardWindow) float
      #   so Rift doesn't resize/tile them mid-DX11 init.
      # - Large borderless windows report AXSubrole=AXUnknown, which Rift skips by
      #   default; manage=true + floating=true adopts them into a workspace at native
      #   borderless size while rift-companion hides the menu bar.
      { app_name = "wine", ax_role = "AXWindow", ax_subrole = "AXStandardWindow", floating = true, focus = true },
      { app_name = "CrossOver", ax_role = "AXWindow", ax_subrole = "AXStandardWindow", floating = true, focus = true },
      { app_name = "wine", ax_role = "AXWindow", ax_subrole = "AXUnknown", size = { w = ">=600", h = ">=400" }, manage = true, floating = true, focus = true },
      { app_name = "CrossOver", ax_role = "AXWindow", ax_subrole = "AXUnknown", size = { w = ">=600", h = ">=400" }, manage = true, floating = true, focus = true },
    ]

    [keys]
    # Core 10top Sway bindings (Mod = Alt / Option so Cmd shortcuts keep working)
    "Alt + Enter" = { exec = ["/usr/bin/open", "-na", "${pkgs.ghostty-bin}/Applications/Ghostty.app"] }
    "Alt + D" = { exec = ["/usr/bin/open", "${tinycast}/Applications/Tinycast.app"] }
    "Alt + Shift + Q" = "close_window"
    "Alt + F" = "toggle_fullscreen"
    "Alt + Shift + F" = "toggle_fullscreen_within_gaps"
    "Alt + U" = { exec = ["${riftCompanion}/bin/rift-companion", "unminimize"] }
    "Alt + E" = "toggle_orientation"
    "Alt + W" = "toggle_stack"
    "Alt + Shift + Space" = "toggle_window_floating"
    "Alt + Space" = "toggle_focus_floating"
    "Alt + Shift + R" = "reload_config"
    "Alt + Z" = "toggle_space_activated"
    "Alt + B" = "balance"

    # Focus (hjkl)
    "Alt + H" = { move_focus = "left" }
    "Alt + J" = { move_focus = "down" }
    "Alt + K" = { move_focus = "up" }
    "Alt + L" = { move_focus = "right" }

    # Move window (Shift+hjkl)
    "Alt + Shift + H" = { move_node = "left" }
    "Alt + Shift + J" = { move_node = "down" }
    "Alt + Shift + K" = { move_node = "up" }
    "Alt + Shift + L" = { move_node = "right" }

    # Nest/unjoin containers
    "Alt + Shift + Left" = { join_window = "left" }
    "Alt + Shift + Down" = { join_window = "down" }
    "Alt + Shift + Up" = { join_window = "up" }
    "Alt + Shift + Right" = { join_window = "right" }
    "Alt + Ctrl + E" = "unjoin_windows"

    # Multi-monitor (Ctrl+hl move+follow; Meta+hl focus display)
    "Alt + Ctrl + H" = [{ move_window_to_display = { selector = "left" } }, { focus_display = "left" }]
    "Alt + Ctrl + L" = [{ move_window_to_display = { selector = "right" } }, { focus_display = "right" }]
    "Alt + Meta + H" = { focus_display = "left" }
    "Alt + Meta + L" = { focus_display = "right" }

    # Workspaces 1-9 (0-based indices)
    "Alt + 1" = { switch_to_workspace = 0 }
    "Alt + 2" = { switch_to_workspace = 1 }
    "Alt + 3" = { switch_to_workspace = 2 }
    "Alt + 4" = { switch_to_workspace = 3 }
    "Alt + 5" = { switch_to_workspace = 4 }
    "Alt + 6" = { switch_to_workspace = 5 }
    "Alt + 7" = { switch_to_workspace = 6 }
    "Alt + 8" = { switch_to_workspace = 7 }
    "Alt + 9" = { switch_to_workspace = 8 }

    "Alt + Shift + 1" = { move_window_to_workspace = 0 }
    "Alt + Shift + 2" = { move_window_to_workspace = 1 }
    "Alt + Shift + 3" = { move_window_to_workspace = 2 }
    "Alt + Shift + 4" = { move_window_to_workspace = 3 }
    "Alt + Shift + 5" = { move_window_to_workspace = 4 }
    "Alt + Shift + 6" = { move_window_to_workspace = 5 }
    "Alt + Shift + 7" = { move_window_to_workspace = 6 }
    "Alt + Shift + 8" = { move_window_to_workspace = 7 }
    "Alt + Shift + 9" = { move_window_to_workspace = 8 }

    "Alt + Tab" = "switch_to_last_workspace"

    # Resize mode
    "Alt + R" = { binding_mode = "resize" }

    [binding_modes.resize]
    "H" = { resize_window_shrink = "horizontal" }
    "L" = { resize_window_grow = "horizontal" }
    "K" = { resize_window_shrink = "vertical" }
    "J" = { resize_window_grow = "vertical" }
    "Shift + H" = { resize_window_grow = "horizontal" }
    "Shift + L" = { resize_window_shrink = "horizontal" }
    "Shift + K" = { resize_window_grow = "vertical" }
    "Shift + J" = { resize_window_shrink = "vertical" }
    "Escape" = { binding_mode = "default" }
    "Enter" = { binding_mode = "default" }
  '';
in
lib.mkIf (hostname == "m5-max") {
  home.packages = [
    rift
    riftCompanion
    tinycast
    pkgs.jankyborders
  ];

  xdg.configFile."rift/config.toml".text = riftConfig;

  home.activation.prepare-rift-logs = lib.hm.dag.entryBetween [ "setupLaunchAgents" ] [ "writeBoundary" ] ''
    mkdir -p ${lib.escapeShellArg logDir}
  '';

  launchd.agents.rift = {
    enable = true;
    config = {
      Label = "com.jack.rift";
      ProgramArguments = [
        "${rift}/Applications/Rift.app/Contents/MacOS/rift"
        "--config"
        "${home}/.config/rift/config.toml"
      ];
      LimitLoadToSessionType = "Aqua";
      ProcessType = "Interactive";
      RunAtLoad = true;
      KeepAlive = { SuccessfulExit = false; };
      ThrottleInterval = 5;
      StandardOutPath = "${logDir}/rift.log";
      StandardErrorPath = "${logDir}/rift.err.log";
    };
  };

  launchd.agents.jankyborders = {
    enable = true;
    config = {
      Label = "com.jack.jankyborders";
      ProgramArguments = [
        "${pkgs.jankyborders}/bin/borders"
        "active_color=0xff6f6f6f"
        "inactive_color=0xff3a3a3a"
        "width=3.0"
        "style=round"
        "hidpi=on"
        "blacklist=wine64-preloader,wine-preloader,wine64,CrossOver"
      ];
      LimitLoadToSessionType = "Aqua";
      ProcessType = "Interactive";
      RunAtLoad = true;
      KeepAlive = { SuccessfulExit = false; };
      ThrottleInterval = 5;
      StandardOutPath = "${logDir}/jankyborders.log";
      StandardErrorPath = "${logDir}/jankyborders.err.log";
    };
  };

  launchd.agents.tinycast = {
    enable = true;
    config = {
      Label = "com.jack.tinycast";
      ProgramArguments = [
        "${tinycast}/Applications/Tinycast.app/Contents/MacOS/Tinycast"
      ];
      LimitLoadToSessionType = "Aqua";
      ProcessType = "Interactive";
      RunAtLoad = true;
      KeepAlive = { SuccessfulExit = false; };
      ThrottleInterval = 5;
      StandardOutPath = "${logDir}/tinycast.log";
      StandardErrorPath = "${logDir}/tinycast.err.log";
    };
  };
}
