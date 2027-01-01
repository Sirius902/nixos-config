{
  config,
  lib,
  ...
}: let
  cfg = config.my.games;
  wrap = pkg: lib.foldl' (p: f: f p) pkg cfg.wrappers;
in {
  options.my.games = {
    packages = lib.mkOption {
      type = lib.types.listOf lib.types.package;
      default = [];
      description = "Game packages installed into home.packages through my.games.wrappers.";
    };

    wrappers = lib.mkOption {
      type = lib.types.listOf (lib.types.functionTo lib.types.package);
      default = [];
      description = "Wrappers applied to every entry in my.games.packages in list order (innermost first, outermost last; use lib.mkAfter to run before earlier wrappers at launch).";
    };
  };

  config.home.packages = map wrap cfg.packages;
}
