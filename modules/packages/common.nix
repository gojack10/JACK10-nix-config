{ config, pkgs, ... }:

{
  home.packages = with pkgs; [
    # Terminal & Shell
    zsh
    fzf
    lf

    # Dev tools
    fastfetch
    htop
    neovim
    mpv
    python3
    jq
    tree
    git-filter-repo
    hcloud

    # Media tools
    ffmpeg
    spotdl
  ];
}
