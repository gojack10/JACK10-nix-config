{ pkgs, lib, ... }:

let
  version = "16.0.0";

  # Upstream ripgrep 16.0.0 requires rustc 1.96 (newer than our pinned nixpkgs
  # rustc 1.94.1) and adds RIPGREP_THREADS + --in/--in0. Package BurntSushi's
  # official release tarballs (with PCRE2 + NEON/SIMD) and apply a native C
  # binary wrapper defaulting RIPGREP_THREADS=4 so every harness—including
  # sandboxed Loop Discovery, which strips env vars—stays thread-capped while
  # allowing explicit -j N or RIPGREP_THREADS=N overrides.
  platformSources = {
    aarch64-darwin = {
      url = "https://github.com/BurntSushi/ripgrep/releases/download/${version}/ripgrep-${version}-aarch64-apple-darwin.tar.gz";
      hash = "sha256-WhRWVtUGcUQAG/zmZIdn/TJUWZqnNvH/23+5B3YLjKE=";
    };
    x86_64-darwin = {
      url = "https://github.com/BurntSushi/ripgrep/releases/download/${version}/ripgrep-${version}-x86_64-apple-darwin.tar.gz";
      hash = "sha256-qpGDsOC/rAPFgYiVrRi3UAHEAtIwBjiYq/5aWM1BPKo=";
    };
    x86_64-linux = {
      url = "https://github.com/BurntSushi/ripgrep/releases/download/${version}/ripgrep-${version}-x86_64-unknown-linux-musl.tar.gz";
      hash = "sha256-VCaKtGQ8AKKQopsAhgZtZLP1YjbdgF7GRimob5vSn9A=";
    };
    aarch64-linux = {
      url = "https://github.com/BurntSushi/ripgrep/releases/download/${version}/ripgrep-${version}-aarch64-unknown-linux-gnu.tar.gz";
      hash = "sha256-Cwvdz69Cvh88Vr+SnXDe/RotlvJXeuy9cCmjc03bR0A=";
    };
  };

  source = platformSources.${pkgs.stdenv.hostPlatform.system}
    or (throw "ripgrep ${version} is not packaged for ${pkgs.stdenv.hostPlatform.system}");

  ripgrep16 = pkgs.stdenv.mkDerivation {
    pname = "ripgrep";
    inherit version;

    src = pkgs.fetchurl source;

    nativeBuildInputs = [
      pkgs.makeBinaryWrapper
    ] ++ lib.optionals (pkgs.stdenv.isLinux && pkgs.stdenv.hostPlatform.isAarch64) [
      pkgs.autoPatchelfHook
    ];

    dontBuild = true;
    dontConfigure = true;

    installPhase = ''
      runHook preInstall

      install -Dm755 rg "$out/bin/rg"
      wrapProgram "$out/bin/rg" --set-default RIPGREP_THREADS 4

      install -Dm644 doc/rg.1 "$out/share/man/man1/rg.1"
      install -Dm644 complete/rg.bash "$out/share/bash-completion/completions/rg.bash"
      install -Dm644 complete/_rg "$out/share/zsh/site-functions/_rg"
      install -Dm644 complete/rg.fish "$out/share/fish/vendor_completions.d/rg.fish"

      runHook postInstall
    '';

    meta = with lib; {
      description = "ripgrep ${version} with default RIPGREP_THREADS=4 wrapper";
      homepage = "https://github.com/BurntSushi/ripgrep";
      license = with licenses; [ unlicense mit ];
      mainProgram = "rg";
    };
  };
in {
  home.packages = [ ripgrep16 ];
}
