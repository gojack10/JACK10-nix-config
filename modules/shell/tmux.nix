{ config, pkgs, lib, settings, ... }:

let
  isNixOS = settings.isNixOS or false;
  pasteFromMac = pkgs.writeShellScript "tmux-paste-from-mac" ''
    set -euo pipefail
    /usr/bin/pbpaste | ${config.programs.tmux.package}/bin/tmux load-buffer -
    exec ${config.programs.tmux.package}/bin/tmux paste-buffer -p -t "$1"
  '';

  # Smart prefix+Space layout switcher: equalize uneven panes in their current
  # orientation first; once symmetrical, rotate cleanly (even-horizontal <->
  # even-vertical for 2 panes; even-horizontal -> even-vertical -> tiled for
  # 3+ panes), skipping tmux's off-center main-* and mirrored presets.
  smartLayout = pkgs.writeShellScript "tmux-smart-layout" ''
    set -euo pipefail
    tmux=${config.programs.tmux.package}/bin/tmux
    win="$1"

    read -r panes zoomed border_status < <("$tmux" display-message -p -t "$win" '#{window_panes} #{window_zoomed_flag} #{pane-border-status}')
    [ "$panes" -ge 2 ] || exit 0

    if [ "$zoomed" = "1" ]; then
      "$tmux" resize-pane -Z -t "$win"
    fi

    # With pane-border-status on top/bottom, a fresh split-window -v on an even
    # window height leaves the two panes differing by 2 rows; treat that as even
    # so prefix+Space rotates immediately instead of nudging by 1 row.
    v_tol=1
    case "$border_status" in
      top|bottom) v_tol=2 ;;
    esac

    action=$("$tmux" list-panes -t "$win" -F '#{pane_left} #{pane_top} #{pane_width} #{pane_height}' | awk -v v_tol="$v_tol" '
      NR == 1 {
        min_x = max_x = $1
        min_y = max_y = $2
        min_w = max_w = $3
        min_h = max_h = $4
      }
      {
        if ($1 < min_x) min_x = $1
        if ($1 > max_x) max_x = $1
        if ($2 < min_y) min_y = $2
        if ($2 > max_y) max_y = $2
        if ($3 < min_w) min_w = $3
        if ($3 > max_w) max_w = $3
        if ($4 < min_h) min_h = $4
        if ($4 > max_h) max_h = $4
        n++
      }
      END {
        if (n < 2) {
          print "none"
        } else if (min_y == max_y && min_h == max_h) {
          if (max_w - min_w > 1) print "even-horizontal"
          else print "even-vertical"
        } else if (min_x == max_x && min_w == max_w) {
          if (max_h - min_h > v_tol) print "even-vertical"
          else if (n == 2) print "even-horizontal"
          else print "tiled"
        } else {
          print "tiled-or-h"
        }
      }
    ')

    case "$action" in
      none)
        ;;
      even-horizontal|even-vertical|tiled)
        "$tmux" select-layout -t "$win" "$action"
        ;;
      tiled-or-h)
        before=$("$tmux" display-message -p -t "$win" '#{window_layout}')
        "$tmux" select-layout -t "$win" tiled
        after=$("$tmux" display-message -p -t "$win" '#{window_layout}')
        if [ "$after" = "$before" ]; then
          "$tmux" select-layout -t "$win" even-horizontal
        fi
        ;;
    esac
  '';

  # tmux-resurrect does not save session or server user options, so tmux-oil's
  # @oil_group tags and @oil_groups header list are carried across restarts.
  oilGroupsFile = ''"''${XDG_STATE_HOME:-$HOME/.local/state}/tmux-oil/groups.tsv"'';
  oilGroupOrderFile = ''"''${XDG_STATE_HOME:-$HOME/.local/state}/tmux-oil/group-order.json"'';
  saveOilGroups = pkgs.writeShellScript "tmux-oil-save-groups" ''
    set -euo pipefail
    file=${oilGroupsFile}
    order_file=${oilGroupOrderFile}
    mkdir -p "$(dirname "$file")"
    ${config.programs.tmux.package}/bin/tmux list-sessions -F "#{session_name}"$'\t'"#{@oil_group}" \
      | awk -F '\t' '$2 != ""' > "$file.tmp"
    mv "$file.tmp" "$file"
    order=$(${config.programs.tmux.package}/bin/tmux show-option -sv @oil_groups 2>/dev/null || true)
    if [ -n "$order" ]; then
      printf '%s\n' "$order" > "$order_file.tmp"
      mv "$order_file.tmp" "$order_file"
    else
      rm -f "$order_file"
    fi
  '';
  restoreOilGroups = pkgs.writeShellScript "tmux-oil-restore-groups" ''
    set -euo pipefail
    file=${oilGroupsFile}
    order_file=${oilGroupOrderFile}
    if [ -f "$order_file" ]; then
      order=$(cat "$order_file")
      if [ -n "$order" ]; then
        ${config.programs.tmux.package}/bin/tmux set-option -s @oil_groups "$order" 2>/dev/null || true
      fi
    fi
    [ -f "$file" ] || exit 0
    while IFS=$'\t' read -r name group || [ -n "''${name:-}" ]; do
      [ -n "$name" ] && [ -n "$group" ] || continue
      # Sessions saved earlier may no longer exist.
      # Trailing colon is required for set-option to parse =name as an exact session target.
      ${config.programs.tmux.package}/bin/tmux set-option -t "=$name:" @oil_group "$group" 2>/dev/null || true
    done < "$file"
  '';

  # tmux-continuum normally injects its save hook into status-right, but
  # status-format[] bypasses status-right. Run the same hook invisibly instead.
  continuumSave = "#(${pkgs.tmuxPlugins.continuum}/share/tmux-plugins/continuum/scripts/continuum_save.sh)";

  # One entry per top-level agent chat, drawn like a tmux-oil row:
  # [✓] done, [~] busy, [ ] idle; π Pi, * Claude, Λ Antigravity. Pi, the Claude
  # Code hook and the Antigravity CLI bridge (~/.gemini/hooks/tmux-status.mjs)
  # publish @pi_cache_state; sessions with @pi_subagent_parent_id are workers.
  agentState = "#{@pi_cache_state}";
  # Loop publishes per pane rather than overwriting the other agents' aggregate.
  loopMarkers = "#{W:#{P:#{@sifttext_loop}}}";
  loopColour = "#{?#{m:*!*,#{@sifttext_loop}},red,#{?#{m:*~*,#{@sifttext_loop}},yellow,#{?#{m:*✓*,#{@sifttext_loop}},green,white}}}";
  loopEntries = "#{W:#{P:#{?@sifttext_loop,#[fg=${loopColour}]#{@sifttext_loop}#[fg=colour151]∞,}}}";
  agentEntry = nameColour: lib.concatStrings [
    "#{?#{m:*\"busyStartedAt\"*,${agentState}},#[fg=yellow][~],"
    "#{?#{m:*\"agentDone\":true*,${agentState}},#[fg=green][✓],"
    "#{?@pi_cache_state,#[fg=white][ ],#{?${loopMarkers},,#[fg=white][ ]}}}}"
    "#{?#{m:*\"pi\"*,${agentState}},#[fg=white]π,}"
    "#{?#{m:*\"claude\"*,${agentState}},#[fg=colour173]*,}"
    "#{?#{m:*\"antigravity\"*,${agentState}},#[fg=colour69]Λ,}"
    loopEntries
    " #[fg=${nameColour}]#{session_name}#[fg=white]  "
  ];
  topLevel = entry: "#{?@pi_subagent_parent_id,,${entry}}";
  # The second #{S:} format applies to the client's current session.
  agentChats = "#{S:${topLevel (agentEntry "white")},${topLevel (agentEntry "green")}}";
in {
  programs.tmux = {
    enable = true;
    # 3.8 contains upstream's literal-paste fix. Keep session ordering and
    # choose-tree UX without retaining the historical 3.5a version pin.
    package = if isNixOS then pkgs.tmux else pkgs.tmux.overrideAttrs (old: {
      version = "3.8";
      src = pkgs.fetchFromGitHub {
        owner = "gojack10";
        repo = "tmux";
        rev = "96407f5c124e3b54c8c8ed747d3d366f900bf82a"; # 3.8 + session UI, late-reply, and popup resize fixes
        hash = "sha256-FRZc92ngZaGYKg1FqMsw4EYi+8WW47aGS8VTV/Teq5c=";
      };
      patches = [];
      # Upstream recommends jemalloc for macOS allocation correctness.
      buildInputs = old.buildInputs ++ lib.optionals pkgs.stdenv.isDarwin [ pkgs.jemalloc ];
      configureFlags = old.configureFlags ++ lib.optionals pkgs.stdenv.isDarwin [ "--enable-jemalloc" ];
    });
    prefix = "C-Space";
    mouse = true;
    baseIndex = 1;
    escapeTime = 0;
    terminal = "tmux-256color";
    keyMode = "vi";
    plugins = with pkgs.tmuxPlugins; [
      {
        plugin = resurrect;
        extraConfig = ''
          set -g @resurrect-capture-pane-contents 'on'
          set -g @resurrect-strategy-nvim 'session'
          set -g @resurrect-strategy-vim 'session'
          set -g @resurrect-hook-post-save-all '${saveOilGroups}'
          set -g @resurrect-hook-post-restore-all '${restoreOilGroups}'
        '';
      }
      {
        plugin = continuum;
        extraConfig = ''
          set -g @continuum-save-interval '15'
          set -g @continuum-restore 'on'
          set -g @continuum-boot 'on'
        '';
      }
    ];
    extraConfig = ''
      # Clipboard
      set -as terminal-features ',*:clipboard'
      set -g set-clipboard on
      ${lib.optionalString pkgs.stdenv.isDarwin ''
        # Copy directly to this Mac, including when attached over SSH.
        set -s copy-command /usr/bin/pbcopy
        # Import at paste time so external Cmd-C never leaves a stale tmux paste.
        bind ] run-shell '${pasteFromMac} "#{pane_id}"'
        bind -T root MouseDown2Pane select-pane -t = \; if-shell -F '#{||:#{pane_in_mode},#{mouse_any_flag}}' {
          send-keys -M
        } {
          run-shell '${pasteFromMac} "#{pane_id}"'
        }
      ''}
      setw -g pane-base-index 1
      set -g renumber-windows on
      set -g repeat-time 600
      set -g extended-keys on
      # Use CSI-u for modified keys; bracketed paste bypasses key encoding.
      set -g extended-keys-format csi-u

      # Antigravity CLI (agy) has no prompt stash and gives ctrl+g and ctrl+s
      # one shared action, its external editor. C-s in an agy pane first arms
      # ~/.gemini/hooks/prompt-editor.sh (agy's `editor`), which then stashes
      # or restores the prompt instead of opening the editor. The key itself
      # passes through unchanged in every pane.
      #
      # agy leaves the alternate screen to run its editor, which flashes the
      # shell underneath. With alternate-screen off for one second tmux
      # ignores both switches, so agy's last frame stays up until it repaints.
      bind -T root C-s if-shell -F '#{==:#{pane_current_command},agy}' {
        set -p alternate-screen off
        run-shell -b -d 1 -C 'set -pu -t "#{pane_id}" alternate-screen'
        run-shell 'mkdir -p "$HOME/.gemini/prompt-stash" && date +%s > "$HOME/.gemini/prompt-stash/.armed-#{pane_id}"'
      } \; send-keys C-s

      # Session/pane persistence (tmux-resurrect + tmux-continuum)
      # Auto-save every 15 minutes and restore panes when a new tmux server
      # starts. Manual save/restore are available with prefix+S/R.
      bind S run-shell '${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/save.sh'
      bind R run-shell '${pkgs.tmuxPlugins.resurrect}/share/tmux-plugins/resurrect/scripts/restore.sh'

      # Copy mode bindings
      bind-key -T copy-mode-vi y send-keys -X copy-pipe-and-cancel
      bind-key -T copy-mode-vi v send-keys -X begin-selection
      bind-key -T copy-mode-vi Escape send-keys -X cancel

      # Pane navigation (hjkl)
      bind -r h select-pane -L
      bind -r j select-pane -D
      bind -r k select-pane -U
      bind -r l select-pane -R

      # Resize panes (HJKL)
      bind -r H resize-pane -L 5
      bind -r J resize-pane -D 5
      bind -r K resize-pane -U 5
      bind -r L resize-pane -R 5

      # Splits and new windows always start in ~
      bind | split-window -h -c "~"
      bind \\ split-window -h -c "~"
      bind - split-window -v -c "~"
      bind '"' split-window -v -c "~"
      bind % split-window -h -c "~"
      bind c new-window -c "~"
      ${lib.optionalString (!isNixOS) ''
      bind * new-pane -c "~"
      ''}
      # Rejoin a pane broken out with prefix+! into the previous window.
      bind @ join-pane -h -t ':!'
      # Smart layout: center uneven panes first, then rotate/cycle without main-* presets.
      bind Space run-shell '${smartLayout} "#{window_id}"'

      # Quick actions
      # NOTE: ~/.config/tmux/tmux.conf is a symlink to the Nix store —
      # it's the same config home-manager generates from this file, not a separate copy.
      bind r source-file ~/.config/tmux/tmux.conf \; display "Config reloaded"
      # When the session you are in ends (its last pane closes, its shell
      # exits, or something kills it), move to the most recently used
      # remaining session instead of dropping out of tmux.
      set -g detach-on-destroy off
      # prefix+x on a session's last pane closes the session, then opens
      # tmux-oil so you can pick where to go; quitting it without picking
      # detaches. With no other session left, it closes as before and tmux
      # exits.
      bind x if-shell -F '#{&&:#{==:#{window_panes},1},#{&&:#{==:#{session_windows},1},#{>:#{server_sessions},1}}}' {
        kill-pane
        display-popup -d "~" -e TMUX_OIL_ON_QUIT=detach -B -s 'bg=#000000,fg=#e4e4e4' -w 100% -h 100% -E '$HOME/.local/bin/tmux-oil'
      } {
        kill-pane
      }
      bind X kill-window
      # Keep choose-tree's terminal preview visible; -N starts hidden.
      # -Z zooms tree mode so the preview can use the whole client.
      set -g @session_tree_format '#{?pane_format,#{pane_index}: #{pane_current_command}#{?pane_active,*,}#{?@pi_cache_pane,  #{@pi_cache_pane},},#{?window_format,#{window_index}: #{window_name}#{window_flags}#{?@pi_cache_window,  #{@pi_cache_window},},#{?@pi_cache_session,#{@pi_cache_session}  ,}#{session_windows} windows#{?session_attached, (attached),}}}'
      bind s display-popup -d "~" -B -s 'bg=#000000,fg=#e4e4e4' -w 100% -h 100% -E '$HOME/.local/bin/tmux-oil'

      # Theme toggle: prefix + t flips between riced theme and tmux defaults
      # (replaces the built-in clock-mode binding).
      bind t if-shell -F '#{@theme_default}' {
        set -gu @theme_default
        source-file ~/.config/tmux/tmux.conf
        display "Theme: riced"
      } {
        set -g @theme_default 1
        set -gu pane-border-status
        set -gu pane-border-style
        set -gu pane-active-border-style
        set -gu pane-border-format
        set -gu status-style
        set -gu status-interval
        set -gu message-style
        set -gu status
        set -gu status-format
        display "Theme: default"
      }

      # F12: toggle between local (default) and passthrough
      # Passthrough: all keys go to inner/remote tmux
      # Local: prefix works on this tmux instance
      bind -T off F12 \
        set prefix C-Space \;\
        set key-table root \;\
        refresh-client -S
      bind -T root F12 \
        set prefix None \;\
        set key-table off \;\
        refresh-client -S

      # Start in local mode (prefix works on this tmux instance)
      # Press F12 to toggle to passthrough mode

      # Pane pip indicator (bottom-left of active pane only)
      set -g pane-border-status bottom
      set -g pane-border-style 'fg=white'
      set -g pane-active-border-style 'fg=white'
      set -g pane-border-format '#{?pane_active,#[fg=green] ● #[fg=white],}'

      # Status bar (basic 8 colors for TTY/framebuffer compatibility)
      set -g status-style 'bg=black fg=white'
      set -g message-style 'bg=black fg=white'

      set -g status on

      ${if pkgs.stdenv.isDarwin then ''
      # macOS: the menu bar shows machine stats, so the line shows only
      # top-level agent chats, plus PASS while F12 passthrough is on.
      # Every set-option redraws clients, so chat state appears immediately;
      # the interval only paces the continuum save check.
      set -g status-interval 60
      set -g status-format[0] '${continuumSave}#[align=left fg=white] ${agentChats}#[align=right]#{?#{==:#{client_key_table},off},#[fg=green]PASS ,}'
      '' else ''
      # Line 0: session+windows left, stats+date right
      set -g status-interval 1
      set -g status-format[0] '${continuumSave}#[align=left fg=white] #S #{W:#{?window_active,#[fg=green] #I:#W #[fg=white], #I:#W }}#[align=right fg=white]#{?#{==:#{client_key_table},off},#[fg=green]PASS#[fg=white],LOCAL} | #(~/.local/bin/tmux-status) '
      ''}

    '';
  };

  # Needed because sway bindsyms run without a TTY, so password-prompting sudo fails silently.
  home.file.".local/bin/fan-toggle" = lib.mkIf pkgs.stdenv.isLinux {
    executable = true;
    text = let
      fanMode = if settings.isNixOS or false
        then "/run/current-system/sw/bin/fan-mode"
        else "/usr/local/sbin/fan-mode";
    in ''
      #!/bin/sh
      if sudo -n ${fanMode} status 2>/dev/null | grep -q '^run:'; then
        sudo -n ${fanMode} full
        notify-send -t 2000 "Fan" "FULL BLAST" 2>/dev/null
      else
        sudo -n ${fanMode} normal
        notify-send -t 2000 "Fan" "Normal" 2>/dev/null
      fi
    '';
  };

  home.file.".local/bin/tmux-status" = lib.mkIf pkgs.stdenv.isLinux {
    executable = true;
    text = ''
      #!/bin/sh

      # Network (ethernet > wifi > disconnected)
      net=""
      ${if settings.desktop == "xfce" then ''
      net=$(/usr/bin/nmcli -t -f TYPE,STATE,CONNECTION device 2>/dev/null \
        | sed -n 's/^wifi:connected://p' | head -n 1)
      [ -n "$net" ] || net="DISCONNECTED"
      '' else ''
      if ip link show enp4s0 2>/dev/null | grep -q 'state UP'; then
        net="ETH"
      elif ${pkgs.iwd}/bin/iwctl station wlp0s20f3 show 2>/dev/null | grep -q 'Connected'; then
        ssid=$(${pkgs.iwd}/bin/iwctl station wlp0s20f3 show 2>/dev/null | grep 'Connected network' | sed 's/.*Connected network[[:space:]]*//; s/[[:space:]]*$//')
        net="$ssid"
      else
        net="DISCONNECTED"
      fi
      ''}

      # CPU (delta between runs via /tmp cache)
      prev=/tmp/.tmux-cpu-prev
      # Read /proc/stat with shell builtins
      read label cu cn cs ci cw cq csi _ < /proc/stat
      curr="$cu $cn $cs $ci $cw $cq $csi"
      if [ -f "$prev" ]; then
        read pu pn ps pi pw pq psi < "$prev"
        idle=$(( (ci - pi) + (cw - pw) ))
        total=$(( (cu-pu) + (cn-pn) + (cs-ps) + (ci-pi) + (cw-pw) + (cq-pq) + (csi-psi) ))
        if [ "$total" -gt 0 ]; then
          cpu=$(( (total - idle) * 100 / total ))
        else
          cpu=0
        fi
      else
        cpu="-"
      fi
      echo "$curr" > "$prev"

      # Memory (shell builtins, no awk)
      while read key val _; do
        case "$key" in
          MemTotal:) mt=$val ;;
          MemAvailable:) ma=$val; break ;;
        esac
      done < /proc/meminfo
      used_mb=$(( (mt - ma) / 1024 ))
      mem_int=$(( used_mb / 1024 ))
      mem_dec=$(( (used_mb % 1024) * 10 / 1024 ))
      mem="$mem_int.$mem_dec"

      # Battery (read builtins)
      bat=""
      cap=""
      bstat=""
      read cap < /sys/class/power_supply/BAT0/capacity 2>/dev/null
      read bstat < /sys/class/power_supply/BAT0/status 2>/dev/null
      if [ "$bstat" = "Full" ]; then
        bat="FULL"
      elif [ "$bstat" = "Charging" ]; then
        bat="#[fg=green]CHG $cap%#[fg=white]"
      elif [ -n "$cap" ]; then
        if [ "$cap" -le 10 ] 2>/dev/null; then
          bat="#[bg=red,fg=black] BAT $cap% #[bg=black,fg=white]"
        elif [ "$cap" -le 25 ] 2>/dev/null; then
          bat="#[bg=yellow,fg=black] BAT $cap% #[bg=black,fg=white]"
        else
          bat="BAT $cap%"
        fi
      fi

      # Date (shell builtin, %^a for uppercase day)
      dt=$(date "+%^a %Y-%m-%d %H:%M:%S")

      if [ -n "$bat" ]; then
        printf "%s | CPU %s%% | MEM %sG | %s | %s" "$net" "$cpu" "$mem" "$bat" "$dt"
      else
        printf "%s | CPU %s%% | MEM %sG | %s" "$net" "$cpu" "$mem" "$dt"
      fi
    '';
  };
}
