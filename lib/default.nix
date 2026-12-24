{inputs}: let
  nixpkgsConfig = {
    overlays = import ../overlays/default.nix {inherit inputs;};
    config = {
      allowUnfree = true;
    };
  };

  pkgsFor = system:
    import inputs.nixpkgs ({inherit system;} // nixpkgsConfig);
in {
  inherit nixpkgsConfig pkgsFor;

  nixosSystem = {
    host,
    setHostName ? true,
    extraModules ? [],
  }:
    inputs.nixpkgs.lib.nixosSystem {
      specialArgs = {inherit inputs;};
      modules =
        [
          (../. + "/hosts/${host}/configuration.nix")

          ({lib, ...}: {
            networking.hostName = lib.mkIf setHostName host;
            nix.settings.experimental-features = ["nix-command" "flakes"];
            nixpkgs = nixpkgsConfig;
          })
        ]
        ++ extraModules;
    };

  auroraNixosSystem = {
    host,
    setHostName ? true,
    extraModules ? [],
  }:
    inputs.aurora.inputs.nixpkgs.lib.nixosSystem {
      specialArgs = {inherit inputs;};
      modules =
        [
          inputs.aurora.inputs.apple-silicon.nixosModules.default
          inputs.aurora.nixosModules.default
          inputs.aurora.nixosModules.installed
          (../. + "/hosts/${host}/configuration.nix")

          ({lib, ...}: {
            networking.hostName = lib.mkIf setHostName host;
            nix.settings.experimental-features = ["nix-command" "flakes"];
            nixpkgs = {
              overlays =
                [
                  inputs.aurora.inputs.apple-silicon.overlays.default
                  inputs.aurora.overlays.default
                ]
                ++ nixpkgsConfig.overlays;
              inherit (nixpkgsConfig) config;
            };
          })
        ]
        ++ extraModules;
    };

  darwinSystem = {
    host,
    extraModules ? [],
  }:
    inputs.nix-darwin.lib.darwinSystem {
      specialArgs = {inherit inputs;};
      modules =
        [
          (../. + "/hosts/${host}/configuration.nix")

          {
            nix.settings.experimental-features = ["nix-command" "flakes"];
            nixpkgs = nixpkgsConfig;
          }
        ]
        ++ extraModules;
    };

  # `homeManagerConfiguration` re-exports the overlays and config of the `pkgs`
  # it is handed, so `pkgsFor` is all this needs to carry `nixpkgsConfig` in.
  homeConfiguration = {
    home ? null,
    system,
    extraModules ? [],
  }:
    inputs.home-manager.lib.homeManagerConfiguration {
      pkgs = pkgsFor system;
      extraSpecialArgs = {inherit inputs;};
      modules =
        inputs.nixpkgs.lib.optional (home != null) (../. + "/homes/${home}/default.nix")
        ++ extraModules;
    };
}
