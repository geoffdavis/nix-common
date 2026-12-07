# Builder: a script that mints a short-lived GitHub App installation token
# and writes it as a nix.conf fragment (`access-tokens = github.com=<token>`).
#
# Exported as `lib.nixGithubTokenMint`. Used by homeModules.nix-github-token
# (launchd agent / systemd user timer) and by consumers' system-level timers
# (e.g. nix-personal's NAS hosts, which mint from their runner App's key).
#
#   nix-common.lib.nixGithubTokenMint {
#     inherit pkgs;
#     appId = 123456;
#     installationId = 7890123;
#     keyFile = "/run/secrets/app-key";
#     tokenFile = "/run/nix-github-token/access-tokens.conf";
#     repositories = ["some-public-repo"];   # optional; [] = whole installation
#     permissions = {metadata = "read";};    # optional; the default. {} for an App
#                                            # that has no permissions at all
#     fileMode = "0444";                     # optional; default 0600
#     metricsFile = "/var/lib/prometheus-node-exporter/nix-github-token.prom"; # optional
#   }
#
# ## Why an App and not a PAT
#
# Fine-grained PATs have a mandatory expiry and no API to create or renew
# them, so a PAT-based setup lapses silently on a date nobody is watching
# (it did, 2026-12-07). An installation token is minted on demand from the
# App's private key, lives 60 minutes, and is re-minted every 30, so there
# is no expiry to track.
#
# ## The token never carries more than metadata:read
#
# By default the request asks for `permissions = { metadata = "read"; }`,
# which down-scopes an App that has more (a CI runner App). An App created
# with NO permissions must ask for none (`permissions = {}`): GitHub answers
# 422 when a token asks for a permission the App lacks, and returns
# `"permissions": {}` for a plain request. Either way the script REFUSES a
# token whose returned permissions are not a subset of metadata:read, or
# whose repositories differ from the ones asked for. That is what makes the token
# safe to leave in a world-readable file: it can read public repositories
# (any valid token can, measured 2026-12-07: 200 on a third-party repo's
# commits API, 302 on a nixpkgs tarball, x-ratelimit-limit 5000) and
# metadata of the listed repositories, nothing more. A private repo's
# contents return 404. So even an App key with wider rights (a CI runner
# App) yields a token that grants only rate limit.
#
# ## Fail-safe to anonymous
#
# A stale token is WORSE than none: nix sends it, GitHub answers 401 "Bad
# credentials", and every `nix flake update` fails outright. Anonymous
# access merely has a lower rate limit. So the expiry of the last good token
# is kept next to the token file (`<tokenFile>.expires`); when a mint fails
# (or the key file is missing) and that token is within two minutes of
# expiry, the token file is deleted and nix falls back to anonymous. The
# consumer's `!include` (not `include`) tolerates the missing file.
#
# MINT_ATTEMPTS (env, default 3) bounds the retries; activation-time callers
# set it to 1 so an offline switch does not stall.
{
  pkgs,
  appId,
  installationId,
  keyFile,
  tokenFile,
  repositories ? [],
  permissions ? {metadata = "read";},
  fileMode ? "0600",
  metricsFile ? null,
  name ? "nix-github-token-mint",
}: let
  inherit (pkgs) lib;
  esc = lib.escapeShellArg;
  request =
    builtins.toJSON ({inherit permissions;}
      // lib.optionalAttrs (repositories != []) {inherit repositories;});
  wantRepos = lib.concatStringsSep "," (lib.sort lib.lessThan repositories);
in
  pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [pkgs.gh-token pkgs.curl pkgs.jq pkgs.coreutils];
    text = ''
      umask 077
      token_file=${esc tokenFile}
      state="$token_file.expires"
      dir=$(dirname "$token_file")
      mkdir -p "$dir"

      write_metrics() { # $1 = mint success (0/1)
        ${lib.optionalString (metricsFile != null) ''
        local m=${esc metricsFile} exp=""
        [ -r "$state" ] && exp=$(cat "$state")
        {
          echo "# HELP nix_github_token_expiry_timestamp_seconds Unix time at which the current nix access token expires."
          echo "# TYPE nix_github_token_expiry_timestamp_seconds gauge"
          if [ -n "$exp" ] && [ -e "$token_file" ]; then
            echo "nix_github_token_expiry_timestamp_seconds $exp"
          fi
          echo "# HELP nix_github_token_mint_success Whether the last token mint succeeded."
          echo "# TYPE nix_github_token_mint_success gauge"
          echo "nix_github_token_mint_success $1"
        } >"$m.tmp"
        chmod 0644 "$m.tmp"
        mv -f "$m.tmp" "$m"
      ''}
        :
      }

      # Called on every failure path: drop a token that is (nearly) expired.
      drop_if_stale() {
        if [ -e "$token_file" ]; then
          exp=0
          [ -r "$state" ] && exp=$(cat "$state")
          if [ "$(date +%s)" -ge $((exp - 120)) ]; then
            rm -f "$token_file" "$state"
            echo "${name}: cached token expired; removed it (nix falls back to anonymous)" >&2
          fi
        fi
        write_metrics 0
      }

      if [ ! -r ${esc keyFile} ]; then
        echo "${name}: no App key at ${keyFile}; not minting" >&2
        drop_if_stale
        exit 0
      fi

      attempts=''${MINT_ATTEMPTS:-3}
      delay=5
      resp=""
      for i in $(seq 1 "$attempts"); do
        # A 2-minute App JWT, never on a command line: curl reads the
        # header from stdin (-K -).
        if jwt=$(gh-token generate --jwt --duration 2 --key ${esc keyFile} --app-id ${toString appId}) \
          && resp=$(printf 'header = "Authorization: Bearer %s"\n' "$jwt" \
            | curl -fsS --max-time 30 -K - -X POST \
              -H 'Accept: application/vnd.github+json' \
              -H 'X-GitHub-Api-Version: 2022-11-28' \
              --data-binary ${esc request} \
              https://api.github.com/app/installations/${toString installationId}/access_tokens); then
          break
        fi
        resp=""
        if [ "$i" -lt "$attempts" ]; then
          echo "${name}: attempt $i/$attempts failed, retrying in ''${delay}s" >&2
          sleep "$delay"
          delay=$((delay * 3))
        fi
      done
      if [ -z "$resp" ]; then
        echo "${name}: no token after $attempts attempt(s)" >&2
        drop_if_stale
        exit 1
      fi

      # Refuse anything wider than asked for: the file may be world-readable.
      if ! jq -e '.permissions | type == "object" and (to_entries | all(.key == "metadata" and .value == "read"))' <<<"$resp" >/dev/null; then
        echo "${name}: token carries permissions beyond metadata:read; refusing it" >&2
        drop_if_stale
        exit 1
      fi
      ${lib.optionalString (repositories != []) ''
        if [ "$(jq -r '[.repositories[]?.name] | sort | join(",")' <<<"$resp")" != ${esc wantRepos} ]; then
          echo "${name}: token not scoped to exactly ${wantRepos}; refusing it" >&2
          drop_if_stale
          exit 1
        fi
      ''}

      token=$(jq -er '.token' <<<"$resp")
      expires=$(jq -er '.expires_at | fromdateiso8601' <<<"$resp")

      # Atomic: nix must never read a partial file.
      tmp=$(mktemp "$dir/.access-tokens.XXXXXX")
      printf 'access-tokens = github.com=%s\n' "$token" >"$tmp"
      chmod ${esc fileMode} "$tmp"
      mv -f "$tmp" "$token_file"
      printf '%s\n' "$expires" >"$state"
      write_metrics 1
    '';
  }
