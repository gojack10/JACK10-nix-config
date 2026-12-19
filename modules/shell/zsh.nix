{ config, pkgs, lib, settings, ... }:

let
  isNixOS = settings.isNixOS or false;
in {
  programs.zsh = {
    enable = true;
    autosuggestion.enable = true;
    syntaxHighlighting.enable = true;
    # Keep readline/emacs line editing even when EDITOR/VISUAL=nvim is inherited
    # by tmux/new shells. Otherwise zsh defaults to viins, making Ctrl-A/E
    # self-insert instead of beginning/end-of-line.
    defaultKeymap = "emacs";
    # Plain Up/Down should always walk history. The substring-search plugin makes
    # arrows look "blocked" when the current buffer has no match.
    historySubstringSearch.enable = false;
    completionInit = "autoload -U compinit && compinit -C";

    plugins = lib.optionals (!isNixOS) [
      {
        name = "fzf-tab";
        src = pkgs.fetchFromGitHub {
          owner = "Aloxaf";
          repo = "fzf-tab";
          rev = "v1.1.2";
          sha256 = "sha256-Qv8zAiMtrr67CbLRrFjGaPzFZcOiMVEFLg1Z+N6VMhg=";
        };
      }
    ];

    history = {
      size = 100000;
      save = 100000;
      ignoreDups = true;
      ignoreAllDups = true;
      share = true;
      extended = true;
    };

    shellAliases = {
      # Opened from outside tmux, so quitting tmux-oil without picking a
      # session detaches instead of leaving you in the one tmux attached.
      ts = "tmux attach-session \\; display-popup -d \"$HOME\" -e TMUX_OIL_ON_QUIT=detach -B -s 'bg=#000000,fg=#e4e4e4' -w 100% -h 100% -E \"$HOME/.local/bin/tmux-oil\"";
      claudeyolo = "claude --dangerously-skip-permissions";
      # agy has no --bypass-permissions; this is its auto-approve flag
      agy = "agy --dangerously-skip-permissions";
      plainpi = "command pi --no-extensions --no-skills --no-prompt-templates --no-tools --system-prompt '' -e $HOME/.pi/agent/extensions/context-session-footer.ts -e $HOME/.pi/agent/extensions/plain.ts --plain";
      rsync = "rsync -ah --info=progress2 --no-i-r --stats";
      fastfetch = "fastfetch --logo-position top";

      # Search — always exhaustive (gitignore, hidden files, binaries)
      fd = "fd -u";
      rg = "rg -uuu";

      # Git aliases (replaces oh-my-zsh git plugin)
      g = "git";
      ga = "git add";
      gaa = "git add --all";
      gau = "git add --update";
      gapa = "git add --patch";
      gb = "git branch";
      gbd = "git branch --delete";
      gbD = "git branch --delete --force";
      gba = "git branch --all";
      gbl = "git blame -w";
      gc = "git commit --verbose";
      gca = "git commit --verbose --all";
      gcam = "git commit --all --message";
      gcmsg = "git commit --message";
      gco = "git checkout";
      gcb = "git checkout -b";
      gcp = "git cherry-pick";
      gd = "git diff";
      gds = "git diff --staged";
      gf = "git fetch";
      gl = "git pull";
      glog = "git log --oneline --decorate --graph";
      glg = "git log --stat";
      glgg = "git log --graph";
      gm = "git merge";
      gp = "git push";
      grb = "git rebase";
      grbi = "git rebase --interactive";
      grhh = "git reset --hard";
      gss = "git status --short";
      gst = "git status";
      gsta = "git stash push";
      gstp = "git stash pop";
    } // lib.optionalAttrs (pkgs.stdenv.isLinux && settings.desktop != "xfce") {
      open = "xdg-open";
      # Power management (polkit authorizes wheel group)
      zzz = "echo gn && loginctl suspend && echo 'im up bro'";
      ZZZ = "echo gn && loginctl hibernate && echo 'im up bro'";
      bye = "echo cya && loginctl poweroff";
      rrr = "echo 'ok brb' && loginctl reboot";
      fixnet = if isNixOS
        then "echo 'Restarting iwd...' && sudo systemctl restart iwd && echo 'Done'"
        else "echo 'Restarting iwd...' && sudo sv restart iwd && echo 'Done'";
    } // lib.optionalAttrs (pkgs.stdenv.isLinux && settings.desktop != "xfce" && !isNixOS) {
      brave-update = "cd ~/void-packages && git -C ./srcpkgs/brave-bin pull && ./xbps-src pkg brave-bin && sudo xbps-install -R hostdir/binpkgs -u brave-bin && cd -";
    } // lib.optionalAttrs (pkgs.stdenv.isLinux && settings.desktop == "xfce") {
      open = "xdg-open";
      zzz = "echo gn && loginctl suspend && echo 'im up bro'";
      bye = "echo cya && loginctl poweroff";
      rrr = "echo 'ok brb' && loginctl reboot";
    };

    # .zprofile - runs on login shell
    profileExtra = if pkgs.stdenv.isLinux && settings.desktop != "xfce" && !isNixOS then ''
      # XDG_RUNTIME_DIR for Wayland/Sway
      if [ -z "$XDG_RUNTIME_DIR" ]; then
        export XDG_RUNTIME_DIR=/tmp/$(id -u)-runtime-dir
        mkdir -p "$XDG_RUNTIME_DIR"
        chmod 700 "$XDG_RUNTIME_DIR"
      fi

      # Fix PATH order - /usr/bin before nix paths (fixes dlopen issues with libclang)
      export PATH="$HOME/.opencode/bin:$HOME/.cargo/bin:$HOME/.local/bin:/usr/bin:/bin:$HOME/.nix-profile/bin:/nix/var/nix/profiles/default/bin"

      # Session selector on login (TTY or lidm shell session)
      # Skip if: already in sway/fbterm, sway-session launching, SSH, or tmux
      if [[ -o login ]] && [[ -z "$SWAY_SESSION" ]] && [[ -z "$WAYLAND_DISPLAY" ]] && [[ -z "$FBTERM" ]] && [[ -z "$SSH_CONNECTION" ]] && [[ -z "$TMUX" ]]; then
        echo ""
        echo "  1) sway"
        echo "  2) fbterm"
        echo ""
        printf "  session: "
        read -r session_choice
        case "$session_choice" in
          1|sway)
            exec sway &> "''${HOME}/.local/share/sway.log"
            ;;
          2|fbterm|"")
            if command -v fbterm &>/dev/null; then
              exec fbterm
            else
              echo "fbterm not found"
            fi
            ;;
        esac
      fi
    '' else "";

    initContent = ''
      ${lib.optionalString pkgs.stdenv.isLinux ''
      # fbterm advertises TERM=fbterm which most apps don't recognize;
      # override to xterm-256color so CLI tools get proper color support
      [[ "$TERM" == "fbterm" ]] && export TERM=xterm-256color
      ''}

      jack10_flake() {
        local -a candidates
        local candidate found

        candidates=()
        [[ -n "$JACK10_NIX_CONFIG_FLAKE" ]] && candidates+=("$JACK10_NIX_CONFIG_FLAKE")
        candidates+=(
          "$HOME/.config/JACK10-nix-config"
          "$HOME/.config/home-manager"
          "$HOME/projects/JACK10-nix-config"
        )

        for candidate in "''${candidates[@]}"; do
          if [[ -n "$candidate" && -f "$candidate/flake.nix" ]]; then
            printf '%s\n' "$candidate"
            return 0
          fi
        done

        echo "Could not find JACK10-nix-config. Set JACK10_NIX_CONFIG_FLAKE to the flake path." >&2
        return 1
      }

      hmu() {
        local flake
        flake=$(jack10_flake) || return 1
        nix flake update --flake "$flake"
      }

      # `hms` is installed as a script via modules/scripts.nix (source:
      # scripts/hms). It's a checked-in file rather than a shell function so
      # it's usable during bootstrap, before a first home-manager generation.

      # Word navigation in insert mode
      bindkey -e                         # source-safe: restore emacs/readline editing on reload
      bindkey '^[[1;5D' backward-word   # Ctrl+Left
      bindkey '^[[1;5C' forward-word    # Ctrl+Right
      bindkey '^[[1;3D' backward-word   # Alt+Left
      bindkey '^[[1;3C' forward-word    # Alt+Right
      bindkey '^[b' backward-word       # Option/Alt+Left in macOS terminals
      bindkey '^[f' forward-word        # Option/Alt+Right in macOS terminals
      bindkey '^?' backward-delete-char # Delete/Backspace
      bindkey '^H' backward-delete-char # Ctrl-H/alternate Backspace

      # Up/Down: normal history on an empty prompt, prefix history after typing
      # (`ssh ` + Up cycles previous ssh commands). Ships with zsh; no plugin needed.
      autoload -Uz up-line-or-beginning-search down-line-or-beginning-search
      zle -N up-line-or-beginning-search
      zle -N down-line-or-beginning-search
      bindkey '^[[A' up-line-or-beginning-search
      bindkey '^[OA' up-line-or-beginning-search
      bindkey '^[[B' down-line-or-beginning-search
      bindkey '^[OB' down-line-or-beginning-search

      # Home Manager's fzf shell integration loads after fzf-tab and steals Tab
      # for fzf-completion. Put fzf-tab back as the normal Tab completion UI.
      if (( $+widgets[fzf-tab-complete] )); then
        bindkey -M emacs '^I' fzf-tab-complete
        bindkey -M viins '^I' fzf-tab-complete
      fi

      # Quality of life
      setopt AUTO_CD
      setopt NO_CORRECT
      setopt NO_BEEP
      setopt HIST_VERIFY
      setopt HIST_EXPIRE_DUPS_FIRST

      # mise version manager (lazy-load: activates on first use)
      if command -v mise &>/dev/null; then
        mise() {
          unfunction mise
          eval "$(command mise activate zsh)"
          mise "$@"
        }
      fi

      # Editor
      export EDITOR=nvim
      export VISUAL=nvim

      # Personal pi secrets, if present
      if [[ -f "$HOME/.config/pi-secrets/env" ]]; then
        source "$HOME/.config/pi-secrets/env"
      fi

      ${lib.optionalString (pkgs.stdenv.isLinux && settings.desktop != "xfce") ''
      # Sudo askpass for GUI prompts (enables sudo -A)
      export SUDO_ASKPASS="$HOME/.local/bin/askpass-wofi"
      ''}

      # Native macOS locally; tmux owns clipboard forwarding inside tmux.
      # Do not wrap OSC 52 in passthrough: allow-passthrough is off by default.
      pbcopy() {
        if [[ -z "$SSH_TTY" ]] && command -v /usr/bin/pbcopy &>/dev/null; then
          /usr/bin/pbcopy
        elif [[ -n "$TMUX" ]]; then
          tmux load-buffer -w -
        elif [[ -n "$SSH_TTY" ]]; then
          local data=$(base64 | tr -d '\n')
          printf '\033]52;c;%s\007' "$data"
        else
          local data=$(base64 | tr -d '\n')
          printf '\033]52;c;%s\007' "$data"
        fi
      }

      # Temporary passwordless sudo for 1 hour
      tempsudo() {
        local file="/etc/sudoers.d/zz-tempsudo-$(whoami)"
        sudo bash -c "echo '$(whoami) ALL=(ALL) NOPASSWD: ALL' > $file && chmod 440 $file" && \
        nohup bash -c "sleep 3600 && sudo rm -f $file" >/dev/null 2>&1 &
        disown
        echo "Passwordless sudo enabled for 1 hour."
      }

      ${lib.optionalString (pkgs.stdenv.isLinux && !isNixOS) ''
      # Foreign-distro PATH order for libraries installed under /usr.
      export PATH="$HOME/.opencode/bin:$HOME/.cargo/bin:$HOME/.local/bin:/usr/bin:/bin:$HOME/.nix-profile/bin:/nix/var/nix/profiles/default/bin"
      ''}
      ${lib.optionalString pkgs.stdenv.isDarwin ''
      # Nix before system paths (macOS path_helper puts /usr/bin first, which
      # shadows nix-installed tools like rsync 3.x with Apple's BSD rsync 2.6.9)
      export PATH="$HOME/.nix-profile/bin:/nix/var/nix/profiles/default/bin:$PATH"

      # Fast Rust-backed HF downloads (XET transfer backend)
      export HF_XET_HIGH_PERFORMANCE=1

      # zsh's `log` builtin (the watch-list login reporter) shadows Apple's
      # unified-log CLI, so `log show ...` fails with "too many arguments".
      # A function outranks the builtin and survives shell snapshots.
      log() { /usr/bin/log "$@" }
      ''}

      # Git helper functions (replaces oh-my-zsh git lib)
      git_main_branch() {
        command git rev-parse --git-dir &>/dev/null || return
        local ref
        for ref in refs/{heads,remotes/{origin,upstream}}/{main,trunk,mainline,default,stable,master}; do
          if command git show-ref -q --verify "$ref"; then
            echo "''${ref:t}"
            return 0
          fi
        done
        echo master
      }

      gcm() { git checkout "$(git_main_branch)"; }

      # Prompt - replaces oh-my-zsh eastwood-custom theme
      autoload -Uz colors && colors

      _git_prompt_info() {
        local branch
        branch=$(command git symbolic-ref --quiet --short HEAD 2>/dev/null) || \
          branch=$(command git rev-parse --short HEAD 2>/dev/null) || return
        local dirty=""
        if [[ -n $(command git status --porcelain --ignore-submodules=dirty 2>/dev/null | tail -n 1) ]]; then
          dirty="%{$fg[red]%}*%{$reset_color%}"
        fi
        echo "''${dirty}%{$fg[green]%}[''${branch}]%{$reset_color%}"
      }

      setopt PROMPT_SUBST
      PROMPT='%F{green}%n@%m%f $(_git_prompt_info)%{$fg[cyan]%}[%~% ]%{$reset_color%}%B$%b '
    '';
  };

  programs.fzf = {
    enable = true;
    enableZshIntegration = true;
  };
}
