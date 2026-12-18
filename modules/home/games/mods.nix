{
  lib,
  pkgs,
}: let
  inherit (pkgs) stdenv;
in {
  # Link each archive individually rather than the mods directory so
  # hand-dropped mods and runtime extraction caches alongside them survive.
  mkModLinks = {
    linuxDirs,
    darwinDirs,
    mods,
  }: let
    dirs =
      if stdenv.hostPlatform.isDarwin
      then darwinDirs
      else linuxDirs;
    links = lib.listToAttrs (lib.concatMap (dir:
        lib.mapAttrsToList (name: source:
          lib.nameValuePair "${dir}/${name}" {
            inherit source;
          })
        mods)
      dirs);
  in {
    dataFile = lib.optionalAttrs stdenv.hostPlatform.isLinux links;
    homeFile = lib.optionalAttrs stdenv.hostPlatform.isDarwin links;
  };
}
