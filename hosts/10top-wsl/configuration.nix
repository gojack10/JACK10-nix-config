{ pkgs, ... }:

{
  wsl = {
    enable = true;
    defaultUser = "jack";
  };

  networking.hostName = "10top-wsl";

  nixpkgs.config.allowUnfree = true;
  nix.settings.experimental-features = [ "nix-command" "flakes" ];
  # The Windows disk is 256 GB and shared with games.
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  programs = {
    zsh.enable = true;
    # Lets prebuilt Linux binaries such as the SiftText CLI find a loader.
    nix-ld.enable = true;
  };

  users.users.jack = {
    isNormalUser = true;
    uid = 1000;
    shell = pkgs.zsh;
    extraGroups = [ "wheel" ];
  };

  environment.systemPackages = with pkgs; [
    git
    # The custom Pi build needs Node 24.
    nodejs_24
  ];

  system.stateVersion = "26.05";
}
