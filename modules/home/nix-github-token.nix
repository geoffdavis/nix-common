# Home-manager module: authenticate the user's nix client for `github:`
# fetches, with a GitHub App installation token that rotates itself.
#
# `nix flake update` (and any `github:owner/repo` without a rev) resolves refs
# against api.github.com. Anonymous, that is 60 requests/hour per source IP —
# shared with every other machine behind the same NAT — and it fails as:
#
#   warning: unable to download 'https://api.github.com/repos/<o>/<r>/commits/HEAD':
#   HTTP error 403 ... API rate limit exceeded for <ip>.
#
# With `access-tokens = github.com=<token>` the same calls are metered against
# the token's owner (5000/hour). Flake inputs are fetched by the nix CLIENT,
# not the daemon, so the user's own ~/.config/nix/nix.conf is enough — this
# works the same on standalone HM (Ubuntu) and under nix-darwin/NixOS, with no
# root and no daemon restart.
#
# ...PROVIDED the client runs as the user. `sudo darwin-rebuild switch`
# evaluates the flake as root (darwin-rebuild forces HOME=~root), so this file
# is never read and every fetch is anonymous. Build as the user and sudo only
# to activate — `nixos-rebuild --sudo` on NixOS, and the consumers' `task
# switch` on nix-darwin (see README "Updating consumers").
#
# ## Why an App, not a PAT
#
# This module used to render a fine-grained PAT from 1Password. PATs have a
# mandatory expiry and GitHub has no API to create or renew them, so the
# token lapsed silently (2026-12-07) and every `nix flake update` failed with
# a 401 — a stale token is worse than none. Now a dedicated GitHub App mints
# 60-minute installation tokens every 30 minutes (lib.nixGithubTokenMint),
# so there is nothing to renew by hand.
#
# Create the App with NO permissions at all: any valid token can read public
# repositories, which is all nix needs. Installed on an account, such an App
# offers no repository picker ("read access to public resources") and its
# tokens come back with `"permissions": {}`. The minter refuses any token
# wider than metadata:read, so a mis-configured App fails closed.
#
# ## Shape
#
#   ~/.config/nix/nix.conf             HM-managed (store symlink), contains
#                                      `!include <tokenFile>`
#   ~/.config/nix/github-app-key.pem   0600, the App's private key, written
#                                      at every `switch` from app.privateKeyOpRef
#                                      (op-file-secrets; skipped with a warning
#                                      if op is locked — the previous key stays)
#   ~/.config/nix/access-tokens.conf   0600, `access-tokens = github.com=<token>`,
#                                      re-minted by a launchd agent (darwin) or
#                                      systemd user timer (linux), and once at
#                                      every switch
#
# `!include` (not `include`) ignores a missing file, so a host with no key
# yet, or one whose minting has failed past the token's expiry (the minter
# then deletes the file), just stays anonymous instead of breaking nix.
#
# The key on disk is the trade for unattended minting: launchd/systemd cannot
# unlock 1Password. It is acceptable because the App can do nothing but mint
# metadata-only tokens; revoke the key in the App's settings if a machine is
# lost.
#
# ## nix.package
#
# Home-manager only writes nix.conf when `nix.package` is set; it uses the
# package to validate the generated file and does NOT install it. Set one
# step BELOW mkDefault (mkOverride 1001): the package type refuses two
# definitions at equal priority, and nas-cache already sets it at mkDefault —
# so any other setter wins and this only fills the gap.
{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.nixGithubToken;
  inherit (pkgs.stdenv) isDarwin isLinux;

  mint = import ../shell/nix-github-token-mint.nix {
    inherit pkgs;
    inherit (cfg.app) appId installationId repositories permissions;
    keyFile = cfg.app.privateKeyFile;
    inherit (cfg) tokenFile;
  };
  logFile = "${config.xdg.stateHome}/nix-github-token.log";
in {
  imports = [
    ./op-file-secrets.nix
    (lib.mkRemovedOptionModule ["my" "nixGithubToken" "opRef"] ''
      The PAT-based token (which expired silently) is replaced by a GitHub App
      that mints short-lived tokens: set my.nixGithubToken.app.{appId,
      installationId,privateKeyOpRef} instead. See modules/home/nix-github-token.nix.
    '')
  ];

  options.my.nixGithubToken = {
    enable = lib.mkEnableOption "a self-rotating GitHub App token for the nix client's github: fetches";

    tokenFile = lib.mkOption {
      type = lib.types.str;
      default = "${config.xdg.configHome}/nix/access-tokens.conf";
      defaultText = lib.literalExpression ''"''${config.xdg.configHome}/nix/access-tokens.conf"'';
      description = ''
        nix.conf fragment holding `access-tokens = github.com=<token>`,
        pulled in with `!include` and rewritten by the minter. Must stay
        outside the nix store.
      '';
    };

    interval = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1800;
      description = "Seconds between mints. Tokens live 3600 s; keep this well under that.";
    };

    app = {
      appId = lib.mkOption {
        type = lib.types.ints.positive;
        description = "The GitHub App's ID (not secret).";
      };
      installationId = lib.mkOption {
        type = lib.types.ints.positive;
        description = "The App installation's ID (not secret; the number at the end of its settings URL).";
      };
      repositories = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [];
        description = ''
          Repository names to scope each token to. Empty = every repository
          the installation covers (none, for an App with no permissions).
        '';
      };
      permissions = lib.mkOption {
        type = lib.types.attrsOf (lib.types.enum ["read"]);
        default = {};
        example = {metadata = "read";};
        description = ''
          Permissions each token asks for. `{}` (the default) suits an App
          created with no permissions; `{ metadata = "read"; }` down-scopes
          an App that has more. Tokens wider than metadata:read are refused.
        '';
      };
      privateKeyOpRef = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "op://<vault>/<item>/private_key";
        description = ''
          1Password reference to the App's PEM private key, written to
          privateKeyFile at every switch. Null = manage privateKeyFile yourself.
        '';
      };
      privateKeyFile = lib.mkOption {
        type = lib.types.str;
        default = "${config.xdg.configHome}/nix/github-app-key.pem";
        defaultText = lib.literalExpression ''"''${config.xdg.configHome}/nix/github-app-key.pem"'';
        description = "Where the App's private key lives (0600, outside the store).";
      };
    };
  };

  config = lib.mkIf cfg.enable (lib.mkMerge [
    {
      nix.package = lib.mkOverride 1001 pkgs.nix;
      nix.extraOptions = ''
        !include ${cfg.tokenFile}
      '';

      op-file-secrets = lib.optional (cfg.app.privateKeyOpRef != null) {
        dest = cfg.app.privateKeyFile;
        ref = cfg.app.privateKeyOpRef;
        suffix = "\n";
      };

      # Mint once per switch so a fresh key takes effect now, not at the next
      # timer tick. One attempt and never fatal: an offline switch must not
      # stall or fail on this.
      home.activation.nixGithubTokenMint = lib.hm.dag.entryAfter ["writeBoundary" "opFileSecrets"] ''
        if [ -z "''${DRY_RUN:-}" ]; then
          MINT_ATTEMPTS=1 ${lib.getExe mint} || echo "[nix-github-token] mint failed; the timer will retry" >&2
        fi
      '';
    }

    (lib.mkIf isDarwin {
      launchd.agents.nix-github-token = {
        enable = true;
        config = {
          ProgramArguments = [(lib.getExe mint)];
          StartInterval = cfg.interval;
          RunAtLoad = true;
          ProcessType = "Background";
          StandardOutPath = logFile;
          StandardErrorPath = logFile;
        };
      };
    })

    (lib.mkIf isLinux {
      systemd.user.services.nix-github-token = {
        Unit.Description = "Mint a GitHub App token for nix's github: fetches";
        Service = {
          Type = "oneshot";
          ExecStart = lib.getExe mint;
        };
      };
      systemd.user.timers.nix-github-token = {
        Unit.Description = "Refresh nix's GitHub App token";
        Timer = {
          OnStartupSec = "1min";
          OnUnitActiveSec = "${toString cfg.interval}s";
        };
        Install.WantedBy = ["timers.target"];
      };
    })
  ]);
}
