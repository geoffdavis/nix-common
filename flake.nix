{
  description = "Shared nix modules and pinned inputs for personal multi-host configs";

  inputs = {
    # darwin channel — for nix-darwin (macOS) hosts
    nixpkgs-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";
    # nixos channel — for NixOS systems and standalone home-manager on Linux
    nixpkgs-nixos.url = "github:NixOS/nixpkgs/nixos-26.05";

    # unstable channel — for individual packages that must track upstream
    # faster than the stable release allows (e.g. netbird, historically
    # frozen several minor versions behind on the stable channel). Consumers
    # follow this pin and cherry-pick packages from it; whole systems stay on
    # the stable channels.
    nixpkgs-unstable.url = "github:NixOS/nixpkgs/nixos-unstable";

    home-manager-darwin.url = "github:nix-community/home-manager/release-26.05";
    home-manager-darwin.inputs.nixpkgs.follows = "nixpkgs-darwin";

    home-manager-nixos.url = "github:nix-community/home-manager/release-26.05";
    home-manager-nixos.inputs.nixpkgs.follows = "nixpkgs-nixos";

    darwin.url = "github:nix-darwin/nix-darwin/nix-darwin-26.05";
    darwin.inputs.nixpkgs.follows = "nixpkgs-darwin";

    lazyvim.url = "github:pfassina/lazyvim-nix";

    # OpenDeck (Stream Deck software) built from source. Deliberately NO
    # nixpkgs follows — upstream README warns of FOD hash mismatches when
    # the pin changes. (A 2026-07/08 deno-registry hash drift forced a
    # temporary fork pin — #97/#125; upstream fixed it and the pin retired.)
    opendeck-nix.url = "github:Kitt3120/opendeck-nix";

    # Stream Deck mute-button plugin for teams-for-linux (HM module + package).
    opendeck-teams-for-linux.url = "github:geoffdavis/opendeck-teams-for-linux";
    opendeck-teams-for-linux.inputs.nixpkgs.follows = "nixpkgs-nixos";

    # Prebuilt nix-index database — powers the shell command-not-found handler
    # (name the nixpkgs package providing a missing command) and comma (`,`,
    # run a program from nixpkgs without installing). Fetched prebuilt and
    # refreshed upstream weekly so hosts never run `nix-index` by hand. Wired
    # via homeModules.nix-index.
    nix-index-database.url = "github:nix-community/nix-index-database";
    nix-index-database.inputs.nixpkgs.follows = "nixpkgs-nixos";

    # Hermes keeps its own nixpkgs pin: its uv2nix environment is resolved
    # against that package set and cannot safely follow our stable channels.
    # Fetched as a shallow git clone, not `github:`: the repo is ~1.3 GB and
    # codeload.github.com 429s ("too many requests from your network") when
    # asked to build a tarball for a fresh commit, regardless of access token.
    hermes-agent.url = "git+https://github.com/NousResearch/hermes-agent?shallow=1";
    hermes-nixpkgs.follows = "hermes-agent/nixpkgs";
  };

  outputs = inputs: let
    inherit (inputs.nixpkgs-nixos) lib;
    systems = ["x86_64-linux" "aarch64-linux" "x86_64-darwin" "aarch64-darwin"];
    pkgsFor = system:
      if lib.hasSuffix "-darwin" system
      then inputs.nixpkgs-darwin.legacyPackages.${system}
      else inputs.nixpkgs-nixos.legacyPackages.${system};
    forAllSystems = f: lib.genAttrs systems (system: f (pkgsFor system));

    # 1Password CLI + GUI from the unstable channel. The stable channel
    # freezes both several releases behind the vendor (26.05: cli 2.34.0,
    # gui 8.12.21) and config/cache written by a newer build is unreadable
    # by an older one -- which bites because the same account is driven from
    # apt/Homebrew machines that track the vendor. Unstable is close enough
    # (cli 2.39.0 == vendor current, gui one release behind) while leaving
    # the packaging upstream's job: a repackaged vendor tarball used to live
    # in modules/shared/onepassword-packages.nix, and broke every time
    # 1Password moved a file inside it (8.12.36 renamed
    # resources/1password.desktop).
    #
    # Applied by nixosModules.common, so NixOS consumers and their
    # useGlobalPkgs home-manager get it with no host-side wiring. Darwin
    # installs 1Password from Homebrew casks, so it is not applied there.
    onepasswordUnstable = _final: prev: let
      unstable = import inputs.nixpkgs-unstable {
        inherit (prev.stdenv.hostPlatform) system;
        # Carries the host's allowUnfreePredicate; both packages are unfree.
        inherit (prev) config;
      };
    in {
      inherit (unstable) _1password-cli _1password-gui;
    };
  in {
    overlays.onepassword-unstable = onepasswordUnstable;
    # Dev helper, single source of truth for the reusable-workflow pin rewrite.
    # Consumers call `nix run github:geoffdavis/nix-common#sync-pin` from their
    # Taskfile (after `nix flake update nix-common`) instead of carrying the
    # shell inline. It reads the *consumer's* flake.lock in CWD, so the locked
    # rev — not this flake's version — is what lands in the workflows.
    # Body in scripts/sync-pin.sh; writeShellApplication shellchecks it at
    # build time, which the old inline '' '' string could not be.
    apps = forAllSystems (pkgs: {
      sync-pin = {
        type = "app";
        program = "${pkgs.writeShellApplication {
          name = "sync-pin";
          runtimeInputs = with pkgs; [coreutils diffutils findutils gnugrep gnused jq];
          text = builtins.readFile ./scripts/sync-pin.sh;
        }}/bin/sync-pin";
        meta.description = "Rewrite a consumer's nix-common workflow pins to match its flake.lock";
      };
    });

    # Dev shell for building/iterating the teams-for-linux checkout that
    # homeModules.teams-for-linux's devOverlay consumes. The module FHS-wraps
    # the *output* of `npm run pack`; this shell provides the build-time
    # toolchain to produce it (the missing piece — without a C compiler the
    # native-module rebuild dies with "gcc: command not found").
    #
    #   nix develop github:geoffdavis/nix-common#teams-for-linux
    #   # or, from the checkout's parent dir, an .envrc with:
    #   #   use flake "$HOME/src/nix/nix-common#teams-for-linux"
    #
    # Linux-only: the dev workflow targets the NixOS host (birdrock).
    devShells = forAllSystems (
      pkgs:
        lib.optionalAttrs pkgs.stdenv.isLinux {
          teams-for-linux = pkgs.mkShell {
            # node-gyp / @electron/rebuild compile native modules (cbor-extract)
            # from source during `npm run pack`.
            nativeBuildInputs = with pkgs; [
              nodejs_22
              python3
              gcc
              gnumake
              pkg-config
              electron_44
            ];

            # Make the checkout's own node_modules/.bin/electron launch the
            # nixpkgs-wrapped Electron (matching package.json's pinned major 44)
            # for `npm run start:dev`. The npm shim joins this dir with
            # "electron", so point at the wrapper in $out/bin — NOT the raw
            # libexec binary, which SIGILLs without the wrapper's GTK/GIO/pixbuf/
            # sandbox environment.
            ELECTRON_OVERRIDE_DIST_PATH = "${pkgs.electron_44}/bin";

            shellHook = ''
              echo "teams-for-linux dev: node $(node --version), gcc $(gcc -dumpversion), electron ${pkgs.electron_44.version}"
              echo "  build:   npm run pack        (home-manager switch then picks up dist/linux-unpacked)"
              echo "  iterate: npm run start:dev   (--no-sandbox; the Nix store sandbox binary isn't SUID)"
            '';
          };
        }
    );

    # Scaffolding for the two most common "new thing" operations. See
    # docs/module-contract.md and templates/*/README.md.
    #   nix flake new -t github:geoffdavis/nix-common#consumer ./my-config
    #   nix flake init -t github:geoffdavis/nix-common#home-module
    templates = {
      consumer = {
        path = ./templates/consumer;
        description = "Standalone home-manager repo that consumes nix-common (flake, Taskfile, CI, pre-commit, AGENTS/CLAUDE).";
      };
      home-module = {
        path = ./templates/home-module;
        description = "Skeleton for a new shared home-manager module following the nix-common module contract.";
      };
      default = {
        path = ./templates/consumer;
        description = "Alias for the consumer template.";
      };
    };

    darwinModules.common = ./modules/darwin/common.nix;
    # Opt-in scheduled GC + store optimisation for Determinate-managed Macs
    # (nix.enable = false), where darwinModules.common's nix.gc is inert.
    darwinModules.determinate-gc = ./modules/darwin/determinate-gc.nix;

    # Stop the NetBird app writing /etc/ssh/ssh_config.d/99-netbird.conf, and
    # delete the copy it already wrote — suppressing generation alone leaves an
    # existing block loaded forever, which is the whole exposure.
    # DARWIN ONLY, and that asymmetry is the point: Apple's /etc/ssh/ssh_config
    # does `Include /etc/ssh/ssh_config.d/*`, so root's ssh loads that block on
    # every remote build, while NixOS's generated ssh_config does not include
    # the directory at all and never sees it.
    darwinModules.netbird-ssh-config = ./modules/darwin/netbird-ssh-config.nix;
    # Scheduled restic backups to the NAS rest-server, darwin equivalent of
    # nixosModules.nas-backup (no services.restic on nix-darwin, so this
    # schedules restic directly via launchd).
    darwinModules.nas-backup = ./modules/darwin/nas-backup.nix;
    # NAS binary cache + x86_64-linux remote builder for system-level consumers
    # (nix-darwin + NixOS). Same file — both platforms share these option
    # namespaces (nix.settings, nix.buildMachines, programs.ssh.extraConfig).
    darwinModules.nas-cache = ./modules/nas-cache.nix;
    # Opt-in build-output push to the nas-sdg cache (same file as
    # nixosModules.cache-push). Pairs with nas-cache on the pushing host.
    darwinModules.cache-push = ./modules/cache-push.nix;
    nixosModules.common = {
      imports = [./modules/nixos/common.nix];
      # See the onepasswordUnstable comment above.
      nixpkgs.overlays = [onepasswordUnstable];
    };
    # NAS binary cache for NixOS hosts (same file as darwinModules.nas-cache).
    nixosModules.nas-cache = ./modules/nas-cache.nix;
    # Opt-in build-output push to the nas-sdg cache (same file as
    # darwinModules.cache-push). Pairs with nas-cache on the pushing host.
    nixosModules.cache-push = ./modules/cache-push.nix;
    nixosModules.onepassword = ./modules/nixos/onepassword.nix;
    # Opt-in Steam client + 32-bit GL + controller udev for desktop hosts
    # (my.steam.enable, off by default). Contributes its own unfree allowances.
    nixosModules.steam = ./modules/nixos/steam.nix;
    # Reusable local `ansible` automation account (SSH key + NOPASSWD sudo),
    # separate from human/break-glass logins. Enable with my.ansibleUser.enable.
    nixosModules.ansible-user = ./modules/nixos/ansible-user.nix;
    # netbird overlay spoke (daemon + identity restore + enrollment),
    # promoted from nix-personal (#124). sops-agnostic by design.
    nixosModules.netbird = ./modules/nixos/netbird.nix;
    # IODD virtual-drive USB tooling (iodd-cp / iodd-mkvhd), promoted from
    # nix-personal (#124).
    nixosModules.iodd = ./modules/nixos/iodd.nix;
    nixosModules.nas-backup = ./modules/nixos/nas-backup.nix;
    # Per-device hidraw uaccess udev rules for VIA/Vial keyboard configurator
    # support (my.via-keyboard.enable / .devices).
    nixosModules.via-keyboard = ./modules/nixos/via-keyboard.nix;
    # Opt-in distrobox + rootless podman backend (my.distrobox.enable, off by
    # default) for running a mutable FHS distro against the host's $HOME.
    nixosModules.distrobox = ./modules/nixos/distrobox.nix;
    # Raspberry Pi 5 board config for linux-rpi via U-Boot (my.rpi5.enable),
    # promoted from nix-personal's torrey so the pi-talos-home-ops cluster
    # shares it. Consumer imports nixos-hardware's raspberry-pi-5 itself.
    nixosModules.rpi5 = ./modules/nixos/rpi5.nix;
    # Prune stale GPU firmware off a Pi's FAT partition
    # (my.rpiFirmwarePrune.enable); rpi5 imports it, Pi 2/3/4 hosts use it alone.
    nixosModules.rpi-firmware-prune = ./modules/nixos/rpi-firmware-prune.nix;
    # OpenDeck app + udev rules + pkgs.opendeck overlay (programs.opendeck.enable).
    nixosModules.opendeck = inputs.opendeck-nix.nixosModules.default;
    homeModules.cli-tools = ./modules/home/cli-tools.nix;
    homeModules.pre-commit-hooks = ./modules/home/pre-commit-hooks.nix;
    homeModules.neovim = ./modules/home/neovim.nix;
    homeModules.profile = ./modules/home/profile.nix;
    homeModules.desktop-base = ./modules/home/desktop-base.nix;
    homeModules.git = ./modules/home/git.nix;
    homeModules.zsh = ./modules/home/zsh.nix;
    homeModules.ssh = ./modules/home/ssh.nix;
    homeModules.gnome-dconf = ./modules/home/gnome-dconf.nix;
    homeModules.graphics = ./modules/home/graphics.nix;
    homeModules.hyprland = ./modules/home/hyprland.nix;
    homeModules.linux-headless-base = ./modules/home/linux-headless-base.nix;
    homeModules.gnome-desktop-base = ./modules/home/gnome-desktop-base.nix;
    homeModules.unfree-desktop = ./modules/home/unfree-desktop.nix;
    homeModules.op-json-secrets = ./modules/home/op-json-secrets.nix;
    homeModules.op-file-secrets = ./modules/home/op-file-secrets.nix;
    # Authenticated `github:` fetches for the user's nix client (my.nixGithubToken).
    homeModules.nix-github-token = ./modules/home/nix-github-token.nix;
    # Needs flake inputs (the plugin's HM module), hence the import-with-args.
    homeModules.teams-for-linux = import ./modules/home/teams-for-linux.nix inputs;
    # Needs flake inputs (the prebuilt-database HM module), hence import-with-args.
    homeModules.nix-index = import ./modules/home/nix-index.nix inputs;
    homeModules.ai-tools = ./modules/home/ai-tools.nix;
    # Hermes' upstream Home Manager module with the local-first Mnemosyne
    # memory provider included and selected by default.
    homeModules.hermes-agent = import ./modules/home/hermes-agent.nix inputs;
    # Claude Code skills, installed into ~/.claude/skills so they load in EVERY
    # session regardless of cwd (a repo-local .claude/skills/ loads only when
    # the session is rooted in that repo — see the module header for the
    # incident behind that argument). Imported by ai-tools.nix, so hosts
    # installing claude-code get them automatically; exported here for
    # consumers wanting the skills without the AI packages.
    homeModules.claude-skills = ./modules/home/claude-skills.nix;
    # docx2pdf via pipx — macOS only, requires Microsoft Word. opt-in per host.
    homeModules.doc-tools = ./modules/home/doc-tools.nix;
    homeModules.onepassword = ./modules/home/onepassword.nix;
    homeModules.terraform = ./modules/home/terraform.nix;
    # Obsidian wrapped to clear stale Chromium caches after an Electron bump
    # (my.obsidian; package overridable for nixGL hosts).
    homeModules.obsidian = ./modules/home/obsidian.nix;
    homeModules.yazi = ./modules/home/yazi.nix;
    # NAS binary cache (substituter only) for standalone home-manager on
    # Linux. buildMachines is not a home-manager option; system-level
    # consumers should use nixosModules.nas-cache / darwinModules.nas-cache.
    homeModules.nas-cache = ./modules/home/nas-cache.nix;

    # The shared interactive zsh aliases/functions as a builder, so
    # SYSTEM-level consumers (nix-personal's headless NAS shell, where the
    # humans are FreeIPA users with no home-manager) can reuse the exact same
    # source home/zsh.nix does — no copy-paste drift. Call as
    #   nix-common.lib.zshInteractiveInit { inherit pkgs; profile = "nas"; }
    lib.zshInteractiveInit = import ./modules/shell/interactive-aliases.nix;

    # The GitHub App token minter behind homeModules.nix-github-token, for
    # SYSTEM-level consumers that mint from a key root holds (e.g. a CI
    # runner App on a NixOS host). Returns a writeShellApplication; see the
    # file header for arguments.
    #   nix-common.lib.nixGithubTokenMint { inherit pkgs; appId = …; … }
    lib.nixGithubTokenMint = import ./modules/shell/nix-github-token-mint.nix;
  };
}
