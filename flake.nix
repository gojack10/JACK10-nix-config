{
  description = "Jack's home-manager config";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nixos-wsl = {
      url = "github:nix-community/NixOS-WSL/main";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = { self, nixpkgs, home-manager, nixos-wsl, ... }:
    let
      # This configuration's GitHub source and commit, shown in tmux-oil's usage
      # header; "-dirty" when built from a working tree with uncommitted edits.
      configSource = "gojack10/JACK10-nix-config@${self.shortRev or self.dirtyShortRev or "unknown"}";

      # Machine-specific settings
      # Each machine has a `system` field and optional font/sway overrides.
      linuxDefaults = {
        system = "x86_64-linux";
        username = "jack";
        homeDirectory = "/home/jack";
        gitName = "jack";
        gitEmail = "gojack10@gmail.com";
        fontSize = 11.0;
        fontSizeFoot = 11.5;
        fontSizeWaybar = 11.0;
        useSystemSway = true;
        profile = "full";
        desktop = "sway";
      };

      darwinDefaults = {
        system = "aarch64-darwin";
        username = "jack";
        homeDirectory = "/Users/jack";
        gitName = "jack";
        gitEmail = "gojack10@gmail.com";
        fontSize = 11.0;
        fontSizeFoot = 11.5;
        fontSizeWaybar = 11.0;
        useSystemSway = true;
        profile = "full";
        desktop = "darwin";
      };

      machines = {
        # Linux hosts
        litetop = linuxDefaults // { fontSize = 9.5; fontSizeWaybar = 9.5; };
        "10top" = linuxDefaults // {
          fontSizeWaybar = 11.5;
          useSystemSway = false;
          isNixOS = true;
          profile = "minimal";
        };
        desktop = linuxDefaults;
        setzer = linuxDefaults // {
          profile = "minimal";
          desktop = "xfce";
          fontSize = 10.0;
        };
        # Darwin hosts
        m2-air = darwinDefaults;
        m5-max = darwinDefaults;
        work-mac = darwinDefaults // {
          username = "jack.tenbosch";
          homeDirectory = "/Users/jack.tenbosch";
          gitName = null;
          gitEmail = null;
          fontSizeGhostty = 12;
        };
      };

      # Modules shared by the full workstation profiles.
      fullSharedModules = [
        ./home.nix
        ./modules/ssh/default.nix
        ./modules/packages/bootstrap-tools.nix
        ./modules/packages/browser-harness.nix
        ./modules/packages/common.nix
        ./modules/packages/ripgrep.nix
        ./modules/packages/fd.nix
        ./modules/packages/notion-cli.nix
        ./modules/scripts.nix
        ./modules/shell/zsh.nix
        ./modules/shell/tmux.nix
        ./modules/shell/git.nix
        ./modules/shell/lf.nix
        ./modules/editor/nvim.nix
      ];

      # Small profile for storage-constrained machines. Heavy media, browser
      # automation, Node, and workstation scripts stay out.
      minimalSharedModules = [
        ./home.nix
        ./modules/packages/setzer.nix
        ./modules/packages/ripgrep.nix
        ./modules/packages/fd.nix
        ./modules/shell/zsh.nix
        ./modules/shell/tmux.nix
        ./modules/shell/git.nix
        ./modules/shell/lf.nix
        ./modules/editor/nvim.nix
      ];

      # Linux-only modules
      linuxModules = [
        ./modules/packages/linux.nix
        ./modules/linux/desktop.nix
        ./modules/linux/fbterm.nix
        ./modules/wayland/sway.nix
        ./modules/wayland/waybar.nix
        ./modules/wayland/foot.nix
        ./modules/wayland/wofi.nix
        ./modules/wayland/mako.nix
        ./modules/wayland/mouse.nix
        ./modules/wayland/battery-monitor.nix
      ];

      # Darwin-only modules
      darwinModules = [
        ./modules/packages/darwin.nix
        ./modules/packages/ghostty.nix
        ./modules/darwin/defaults.nix
        ./modules/darwin/fan.nix
        ./modules/darwin/gpu-over-50.nix
        ./modules/darwin/m5-max-dashboard.nix
        ./modules/darwin/rift.nix
        ./modules/darwin/local-llm.nix
        ./modules/darwin/llm-client-tunnel.nix
        ./modules/darwin/reverse-ssh-tunnel.nix
      ];

      mkHome = hostname: settings:
        let
          isLinux = settings.system == "x86_64-linux";
          pkgs = nixpkgs.legacyPackages.${settings.system};
          sharedModules = if settings.profile == "minimal" then minimalSharedModules else fullSharedModules;
          platformModules =
            if settings.desktop == "xfce" then [ ./modules/linux/xfce.nix ]
            else if isLinux then linuxModules
            else darwinModules;
        in home-manager.lib.homeManagerConfiguration {
          inherit pkgs;
          extraSpecialArgs = {
            inherit hostname settings configSource;
            inherit (settings) fontSize fontSizeFoot fontSizeWaybar useSystemSway;
          };
          modules = sharedModules ++ platformModules;
        };

    in {
      homeConfigurations = builtins.mapAttrs mkHome machines;

      nixosConfigurations."10top" =
        let settings = machines."10top";
        in nixpkgs.lib.nixosSystem {
          system = settings.system;
          specialArgs = { inherit settings; };
          modules = [
            ./hosts/10top/configuration.nix
            home-manager.nixosModules.home-manager
            {
              home-manager = {
                useGlobalPkgs = true;
                useUserPackages = true;
                extraSpecialArgs = {
                  hostname = "10top";
                  inherit settings configSource;
                  inherit (settings) fontSize fontSizeFoot fontSizeWaybar useSystemSway;
                };
                users.jack.imports = minimalSharedModules ++ linuxModules;
              };
            }
          ];
        };

      # The ThinkPad itself runs Windows since November 2026; this is its
      # Linux side, a NixOS distribution inside WSL. No desktop modules.
      nixosConfigurations."10top-wsl" =
        let settings = machines."10top";
        in nixpkgs.lib.nixosSystem {
          system = settings.system;
          specialArgs = { inherit settings; };
          modules = [
            nixos-wsl.nixosModules.default
            ./hosts/10top-wsl/configuration.nix
            home-manager.nixosModules.home-manager
            {
              home-manager = {
                useGlobalPkgs = true;
                useUserPackages = true;
                extraSpecialArgs = {
                  hostname = "10top-wsl";
                  inherit settings configSource;
                  inherit (settings) fontSize fontSizeFoot fontSizeWaybar useSystemSway;
                };
                users.jack.imports = minimalSharedModules;
              };
            }
          ];
        };
    };
}
