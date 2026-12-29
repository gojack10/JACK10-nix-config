{ pkgs, lib, ... }:

let
  version = "10.5.2";

  # Package sharkdp/fd 10.5.2 official release tarballs with a tiny compiled
  # C wrapper that defaults to --threads=4 across every harness (including
  # sandboxed Loop Discovery) while letting explicit -j/--threads flags
  # override it and bypassing injection for --gen-completions.
  platformSources = {
    aarch64-darwin = {
      url = "https://github.com/sharkdp/fd/releases/download/v${version}/fd-v${version}-aarch64-apple-darwin.tar.gz";
      hash = "sha256-gb+YoW09cjDkqRI/zt4kPXHqMaV3ETR27UPxzfR3MWI=";
    };
    x86_64-darwin = {
      url = "https://github.com/sharkdp/fd/releases/download/v${version}/fd-v${version}-x86_64-apple-darwin.tar.gz";
      hash = "sha256-DwLmAAqMiWzSVM9NzMfaHmBOd6MsZ4Ngnu1eTLB3heM=";
    };
    x86_64-linux = {
      url = "https://github.com/sharkdp/fd/releases/download/v${version}/fd-v${version}-x86_64-unknown-linux-musl.tar.gz";
      hash = "sha256-fi0H+iuIB2QqrsZ7filyqfvk2yb8s0CnNyOS20KyZpQ=";
    };
    aarch64-linux = {
      url = "https://github.com/sharkdp/fd/releases/download/v${version}/fd-v${version}-aarch64-unknown-linux-gnu.tar.gz";
      hash = "sha256-SxRPOL1zUs1MlQILWOjldUduYO3N8dxeBzPj0B77pt0=";
    };
  };

  source = platformSources.${pkgs.stdenv.hostPlatform.system}
    or (throw "fd ${version} is not packaged for ${pkgs.stdenv.hostPlatform.system}");

  fdWrapped = pkgs.stdenv.mkDerivation {
    pname = "fd";
    inherit version;

    src = pkgs.fetchurl source;

    nativeBuildInputs = lib.optionals (pkgs.stdenv.isLinux && pkgs.stdenv.hostPlatform.isAarch64) [
      pkgs.autoPatchelfHook
    ];

    dontConfigure = true;

    buildPhase = ''
      runHook preBuild

      cat > fd-wrapper.c <<'C_EOF'
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
  int inject = 1;
  for (int i = 1; i < argc; i++) {
    if (strcmp(argv[i], "--") == 0) break;
    if (strcmp(argv[i], "--gen-completions") == 0 ||
        strncmp(argv[i], "--gen-completions=", 18) == 0) {
      inject = 0;
      break;
    }
  }
  char **nargv = malloc((size_t)(argc + 2) * sizeof(char *));
  if (!nargv) _exit(127);
  int k = 0;
  nargv[k++] = argv[0];
  if (inject) nargv[k++] = "--threads=4";
  for (int i = 1; i < argc; i++) nargv[k++] = argv[i];
  nargv[k] = NULL;
  execv(FD_REAL_BIN, nargv);
  _exit(127);
}
C_EOF
      $CC -O2 -DFD_REAL_BIN="\"$out/bin/.fd-wrapped\"" fd-wrapper.c -o fd-wrapper

      runHook postBuild
    '';

    installPhase = ''
      runHook preInstall

      install -Dm755 fd "$out/bin/.fd-wrapped"
      install -Dm755 fd-wrapper "$out/bin/fd"

      install -Dm644 fd.1 "$out/share/man/man1/fd.1"
      install -Dm644 autocomplete/fd.bash "$out/share/bash-completion/completions/fd.bash"
      install -Dm644 autocomplete/_fd "$out/share/zsh/site-functions/_fd"
      install -Dm644 autocomplete/fd.fish "$out/share/fish/vendor_completions.d/fd.fish"

      runHook postInstall
    '';

    meta = with lib; {
      description = "fd ${version} with default --threads=4 wrapper";
      homepage = "https://github.com/sharkdp/fd";
      license = with licenses; [ asl20 mit ];
      mainProgram = "fd";
    };
  };
in {
  home.packages = [ fdWrapped ];
}
