{
  config,
  lib,
  options,
  pkgs,
  ...
}: let
  cfg = config.my.librepods;
in {
  options.my.librepods.enable = lib.mkEnableOption "LibrePods";

  config = lib.mkIf cfg.enable (
    {
      programs.librepods.enable = true;

      # TODO(Sirius902) Drop once librepods drops its cap_net_admin GUI wrapper or
      # xdg-desktop-portal allows Settings reads for dumpable=0 processes; gtk3
      # reads gtk-3.0/settings.ini directly and librepods opens no file dialogs.
      security.wrappers.librepods.source = lib.mkForce (
        lib.getExe (
          pkgs.runCommand "librepods-gtk3" {
            nativeBuildInputs = [pkgs.makeBinaryWrapper];
            meta.mainProgram = "librepods";
          } ''
            mkdir -p $out/bin
            makeWrapper ${lib.getExe pkgs.librepods} $out/bin/librepods \
              --inherit-argv0 \
              --set QT_QPA_PLATFORMTHEME gtk3
          ''
        )
      );
    }
    // lib.optionalAttrs (options ? home-manager.sharedModules) {
      home-manager.sharedModules = [
        ({
          config,
          osConfig,
          ...
        }: {
          # LibrePods writes its own autostart entry pointing at the unwrapped store
          # binary, which lacks programs.librepods's cap_net_admin wrapper.
          xdg.configFile."autostart/librepods.desktop" =
            lib.mkIf (lib.elem "librepods" (osConfig.users.users.${config.home.username}.extraGroups or [])) {
              force = true;
              text = ''
                [Desktop Entry]
                Type=Application
                Name=LibrePods
                Exec=${osConfig.security.wrapperDir}/librepods --hide
                Icon=librepods
              '';
            };
        })
      ];
    }
  );
}
