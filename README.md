# JACK10-nix-config

JACK10-nix-config is my cross-machine configuration workflow, tracked in the open. I use Nix and Home Manager to keep my shell, editor, packages, scripts, and machine-specific setup declarative and repeatable across the systems I work on. This is a personal repo, it's shared openly so people can borrow ideas or fork it. It's not intended to be a community-managed project.

## Bootstrap

```sh
git clone https://github.com/gojack10/JACK10-nix-config ~/.config/JACK10-nix-config
cd ~/.config/JACK10-nix-config
./scripts/bootstrap <host>   # e.g. litetop, 10top, desktop, m2-air
```

`scripts/bootstrap` is a small POSIX script that:

1. Checks that `nix` is on PATH (prints install instructions and exits if not — it won't touch system internals for you).
2. Ensures `experimental-features = nix-command flakes` is set in user-scope `~/.config/nix/nix.conf` (never `/etc/nix/nix.conf`).
3. Delegates to `scripts/hms <host>`, which runs `home-manager switch --flake .#<host>` (falling back to `nix run home-manager -- switch` on first use).

Every step is check-then-act, so re-running is safe.

After the first switch, `hms` is installed to `~/.local/bin/hms` and can be invoked from anywhere. The flake path is resolved in this order: `$JACK10_NIX_CONFIG_FLAKE`, `~/.config/JACK10-nix-config`, `~/.config/home-manager`, `~/projects/JACK10-nix-config`.

## Local SSH defaults

Committed config never stores private SSH hosts, users, ports, or forwards. Put real SSH details in `~/.ssh/config`, then put local-only aliases/defaults in this gitignored file:

```sh
~/.config/JACK10-nix-config/local/ssh.env
```

Example shape:

```sh
JACK10_SSH_TARGET=my-host-alias
JACK10_REVERSE_SSH_TUNNEL_REMOTE_FORWARDS='remote_port:localhost:local_port'

# Optional overrides when not already handled by ~/.ssh/config:
# JACK10_SSH_PORT=22
# JACK10_PI_PUSH_TARGET=my-host-alias
# JACK10_PI_AGENT_TARGET=my-host-alias
# JACK10_BROWSER_HARNESS_TARGET=my-host-alias
```

`hms`, the generic reverse SSH LaunchAgent, `pi-push`, `pi-update`, `pi-setup`, and browser-harness activation all read this shared local env when present.

## Google AI Ultra in Pi (m5-max)

`pi-ultra login` opens **two** user-approved sign-ins. Use the same personal
Ultra account for stock Pi and Vercel fx. `pi-ultra` starts Pi (initial model:
Neon); resume with `pi-ultra -c` or `pi-ultra --session <id>`. Use `pi-ultra`
instead of a bare `pi` in printed resume commands: ordinary `pi` is a separate,
patched checkout. Never copy the Ultra profile or its credentials into it.
The [pilot](https://aistudio.google.com/docs/google-ai-plan-in-other-apps) uses
Unpaid Services data terms; don't send confidential code.

Oil reads the shared **monthly** balance via [fx usage](https://fx.sh/docs/using-fx/usage-and-costs),
not an inference request or Pi's token. `pi-ultra usage` prints the live report;
`pi-ultra meter-login` renews just the meter. The profile, isolated fx home and
balance cache live under `~/.local/share/pi-ultra/`. Direct Claude disappears
when readings are over a day old and all resets have passed. A fresh Claude
Code reading or `agent-quota-refresh claude` brings it back. The AGY Claude
quota is separate. Run `scripts/test-tmux-oil quota` to test without accounts.
