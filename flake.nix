{
  description = "My NixOS and nix-darwin configurations";

  inputs = {
    # nixos-unstable with patches/nixpkgs applied.
    nixpkgs.url = "github:Sirius902/nixpkgs/nixos-config";
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    impermanence = {
      url = "github:nix-community/impermanence";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.home-manager.follows = "home-manager";
    };
    disko = {
      url = "github:nix-community/disko";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    sops-nix = {
      url = "github:Mic92/sops-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    secrets = {
      url = "git+ssh://git@github.com/Sirius902/nixos-secrets";
      inputs.nixpkgs.follows = "nixpkgs";
      inputs.sops-nix.follows = "sops-nix";
      inputs.flake-parts.follows = "flake-parts";
    };
    microvm = {
      url = "github:microvm-nix/microvm.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # Keep Aurora's own nixpkgs lock so its kernel, Mesa, audio, and Steam hit
    # pkgs.aurorasilicon.org/nixos-aurora/cache.
    aurora.url = "github:aurora-silicon/nixos-aurora/channel-testing";
    ssnpkgs = {
      url = "github:ssoudan/ssnpkgs";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = {
    self,
    flake-parts,
    ...
  } @ inputs:
    flake-parts.lib.mkFlake {inherit inputs;} {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
        "aarch64-darwin"
      ];

      flake = {
        lib = import ./lib/default.nix {inherit inputs;};

        nixosConfigurations = {
          sirius-lee = self.lib.nixosSystem {
            host = "sirius-lee";
          };

          nixtower = self.lib.nixosSystem {
            host = "nixtower";
          };

          nixybingus = self.lib.auroraNixosSystem {
            host = "nixybingus";
          };

          hee-ho = self.lib.nixosSystem {
            host = "hee-ho";
          };

          iso = self.lib.nixosSystem {
            host = "iso";
            setHostName = false;
          };

          kexec = self.lib.nixosSystem {
            host = "kexec";
            setHostName = false;
          };

          netboot = self.lib.nixosSystem {
            host = "netboot";
            setHostName = false;
          };

          raspberrypi = self.lib.nixosSystem {
            host = "raspberrypi";
          };

          nixypi = self.lib.nixosSystem {
            host = "nixypi";
          };

          sd = self.lib.nixosSystem {
            host = "sd";
            setHostName = false;
          };
        };

        darwinConfigurations = {
          Tralsebook-V2 = self.lib.darwinSystem {
            host = "Tralsebook-V2";
          };

          The-Rekening = self.lib.darwinSystem {
            host = "The-Rekening";
          };
        };

        homeModules = {
          chris-dev = ./homes/chris/dev.nix;
        };

        homeConfigurations = let
          devHome = system:
            self.lib.homeConfiguration {
              inherit system;
              extraModules = [
                ./homes/chris/dev.nix
                {
                  home = {
                    username = "chris";
                    homeDirectory =
                      if inputs.nixpkgs.lib.hasSuffix "-darwin" system
                      then "/Users/chris"
                      else "/home/chris";
                  };
                  programs.home-manager.enable = true;
                }
              ];
            };
        in {
          deck = self.lib.homeConfiguration {
            home = "deck";
            system = "x86_64-linux";
          };

          chris-dev = devHome "x86_64-linux";
          chris-dev-aarch64-linux = devHome "aarch64-linux";
          chris-dev-aarch64-darwin = devHome "aarch64-darwin";
        };
      };

      perSystem = {
        config,
        system,
        ...
      }: let
        pkgs = self.lib.pkgsFor system;
        inherit (pkgs) lib;

        allPackages = import ./pkgs/all-packages.nix {inherit pkgs;};
        overlayNames = let
          inherit (self.lib.nixpkgsConfig) overlays;
          tryGetNames = o: let
            result = builtins.tryEval (builtins.attrNames (o pkgs pkgs));
          in
            if result.success
            then result.value
            else [];
        in
          lib.unique (builtins.concatMap tryGetNames overlays);
        overlayPackages = let
          isDerivation = name: let
            result = builtins.tryEval (lib.isDerivation pkgs.${name});
          in
            result.success && result.value;
        in
          lib.genAttrs (builtins.filter isDerivation overlayNames) (name: pkgs.${name});

        ourPackages = lib.mapAttrs (name: _: pkgs.${name}) allPackages;

        packageSet = ourPackages // overlayPackages;

        # `nix flake check` builds `checks` but only evaluates `packages`, so a
        # `passthru.tests` entry runs nowhere until it is lifted here. Only
        # `pkgs/` is swept, since nixpkgs tests the packages we merely override.
        packageTests =
          lib.concatMapAttrs (
            name: pkg:
              lib.mapAttrs' (test: drv: lib.nameValuePair "${name}-${test}" drv)
              (lib.filterAttrs (_: lib.isDerivation) (pkg.passthru.tests or {}))
          )
          (lib.filterAttrs (_: p: p.meta.available or true) ourPackages);
        diskoHosts = lib.filterAttrs (_: c: c.options ? disko && c.config.disko.devices.disk != {}) self.nixosConfigurations;
        diskoHostsForSystem = lib.filterAttrs (_: c: c.pkgs.stdenv.hostPlatform.system == system) diskoHosts;
        mypyPython = pkgs.python3.withPackages (ps: [ps.mypy ps.httpx ps.mpyq]);
        updateApp = let
          mkUpdate = attr: drv:
            if isOurUpdate attr drv
            then let
              injectArgs = cmd:
                lib.replaceString "/bin/nix-update" ''/bin/nix-update "--flake" "--commit" "${attr}"''
                (toString cmd);

              cmd = injectArgs (lib.escapeShellArgs (lib.toList (drv.updateScript.command or drv.updateScript)));
            in ''
              update_${attr}() {
                ${cmd}
              }
            ''
            else "";

          isOurUpdate = _: drv: let
            passthru = drv.passthru or {};
            updatePos = builtins.unsafeGetAttrPos "updateScript" passthru;
          in
            updatePos != null && lib.hasPrefix (toString ./.) updatePos.file;
          updatableAttrs = lib.attrNames (lib.filterAttrs isOurUpdate config.legacyPackages);
        in
          pkgs.writeShellApplication {
            name = "update";
            text = ''
              ${lib.concatStringsSep "\n" (lib.mapAttrsToList mkUpdate config.legacyPackages)}

              updatable_attrs=(${lib.concatMapStringsSep " " lib.escapeShellArg updatableAttrs})

              git_bin=${lib.escapeShellArg (lib.getExe pkgs.gitMinimal)}
              repo_root="$("$git_bin" rev-parse --show-toplevel)"
              cd "$repo_root"

              worktree_status() {
                "$git_bin" -C "$repo_root" status --porcelain=v1 --untracked-files=all
              }

              status="$(worktree_status)"
              if [[ -n "$status" ]]; then
                echo "error: package updates require a clean worktree" >&2
                exit 1
              fi

              run_update() {
                local attr="$1"
                local status
                "update_$attr"

                status="$(worktree_status)"
                if [[ -n "$status" ]]; then
                  echo "error: updater '$attr' left the worktree dirty" >&2
                  exit 1
                fi
              }

              if [ "$#" -eq 0 ]; then
                for attr in "''${updatable_attrs[@]}"; do
                  run_update "$attr"
                done
              else
                for pattern in "$@"; do
                  if [[ "$pattern" == *[\*\?\[]* ]]; then
                    matched=0
                    for attr in "''${updatable_attrs[@]}"; do
                      # shellcheck disable=SC2053
                      if [[ "$attr" == $pattern ]]; then
                        run_update "$attr"
                        matched=1
                      fi
                    done
                    if [ "$matched" -eq 0 ]; then
                      echo "error: no packages matched '$pattern'" >&2
                      exit 1
                    fi
                  else
                    if declare -F "update_$pattern" >/dev/null; then
                      run_update "$pattern"
                    else
                      echo "error: unknown or non-updatable attr '$pattern'" >&2
                      exit 1
                    fi
                  fi
                done
              fi
            '';
          };
      in {
        formatter = pkgs.alejandra;

        apps = {
          update = {
            type = "app";
            program = lib.getExe updateApp;
            meta.description = "Updates packages and overlays for this flake.";
          };
        };

        legacyPackages = packageSet;

        # Keep unavailable packages out of `nix flake check`.
        packages =
          lib.filterAttrs (_: p: p.meta.available or true) packageSet
          // {
            windows-configs = let
              inherit ((self.lib.homeConfiguration {
                home = "windows";
                inherit system;
              }).config.xdg) configFile;
            in
              pkgs.runCommandLocal "windows-configs" {} ''
                install -Dm644 ${configFile."helix/config.toml".source} $out/helix/config.toml
                install -Dm644 ${configFile."helix/languages.toml".source} $out/helix/languages.toml
                install -Dm644 ${configFile."zellij/config.kdl".source} $out/Zellij/config/config.kdl
              '';
          };

        checks =
          packageTests
          // lib.optionalAttrs (diskoHostsForSystem != {}) {
            disko-scripts = pkgs.linkFarm "disko-scripts" (
              lib.mapAttrsToList (name: c: {
                inherit name;
                path =
                  if c.config.disko.checkScripts
                  then c.config.system.build.destroyFormatMount
                  else
                    (c.extendModules {
                      modules = [{disko.checkScripts = lib.mkForce true;}];
                    }).config.system.build.destroyFormatMount;
              })
              diskoHostsForSystem
            );
          }
          // {
            deadnix = pkgs.runCommandLocal "deadnix-check" {} ''
              ${lib.getExe pkgs.deadnix} --fail ${self}
              touch $out
            '';

            # `nix flake check` skips darwin/home outputs and only evaluates
            # nixos toplevels. Writing drvPaths checks evaluation without
            # building full closures.
            eval-configurations = pkgs.writeText "eval-configurations" (builtins.unsafeDiscardStringContext (lib.concatLines (
              lib.mapAttrsToList (_: c: c.config.system.build.toplevel.drvPath) self.darwinConfigurations
              ++ lib.mapAttrsToList (_: c: c.activationPackage.drvPath) self.homeConfigurations
              ++ lib.mapAttrsToList (_: c: c.config.system.build.destroyFormatMount.drvPath) diskoHosts
            )));

            formatting = pkgs.runCommandLocal "formatting-check" {} ''
              ${lib.getExe pkgs.alejandra} --check ${self}
              touch $out
            '';

            mypy = pkgs.runCommandLocal "mypy-check" {} ''
              export MYPY_CACHE_DIR="$(mktemp -d)"
              MYPYPATH=${self} ${mypyPython}/bin/mypy --config-file ${self}/mypy.ini ${self}
              touch $out
            '';

            nixpkgs-patch-updater-tests =
              pkgs.runCommandLocal "nixpkgs-patch-updater-tests" {
                nativeBuildInputs = [pkgs.python3 pkgs.gitMinimal];
              } ''
                PYTHONPATH=${self} python3 -B -m unittest discover -s ${self}/patches/nixpkgs -p 'test_*.py' -v
                touch $out
              '';

            # Enforce the fetched patch conventions in docs/patches.md.
            patch-urls = pkgs.runCommandLocal "patch-urls-check" {} ''
              status=0

              check() {
                local reason="$1" pattern="$2"
                local hits
                if hits="$(grep -rnE --include='*.nix' -e "$pattern" -- ${self})"; then
                  echo "error: $reason" >&2
                  echo "$hits" | sed 's|^${self}/|  |' >&2
                  status=1
                fi
              }

              check "use fetchpatch (v1), which strips the unstable index lines v2 keeps" \
                '\bfetchpatch2\b'
              check "GitHub patch URLs take no query parameters" \
                'https://github\.com/[^"]*\?'
              check "pin a commit SHA instead of a pull request URL, which follows the branch" \
                'https://github\.com/[^"]*/pull/[0-9]+\.(diff|patch)'
              check "fetch GitHub patches as .diff, not .patch" \
                'https://github\.com/[^"]*\.patch'

              if [ "$status" -ne 0 ]; then
                echo "see docs/patches.md" >&2
                exit 1
              fi

              touch $out
            '';

            ruff = pkgs.runCommandLocal "ruff-check" {} ''
              ${lib.getExe pkgs.ruff} check --no-cache --config ${self}/ruff.toml ${self}
              touch $out
            '';

            ruff-format = pkgs.runCommandLocal "ruff-format-check" {} ''
              ${lib.getExe pkgs.ruff} format --check --no-cache --config ${self}/ruff.toml ${self}
              touch $out
            '';

            shellcheck = pkgs.runCommandLocal "shellcheck-check" {} ''
              find ${self} -name '*.sh' -exec ${lib.getExe pkgs.shellcheck} {} +
              touch $out
            '';

            statix = pkgs.runCommandLocal "statix-check" {} ''
              ${lib.getExe pkgs.statix} check ${self} --config ${self}/statix.toml
              touch $out
            '';

            # `nix flake check` doesn't build apps; building it here runs its shellcheck.
            update-app = updateApp;
          };

        devShells.default = pkgs.mkShell {
          packages = [pkgs.alejandra pkgs.cargo pkgs.deadnix pkgs.just mypyPython pkgs.pv pkgs.ruff pkgs.rustfmt pkgs.shellcheck pkgs.statix];
        };
      };
    };
}
