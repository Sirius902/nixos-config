{
  config,
  lib,
  ...
}: let
  email = "10891979+Sirius902@users.noreply.github.com";
in {
  options.chris.git.signCommits = lib.mkEnableOption "SSH commit signing";

  config.programs.git = {
    enable = true;

    signing = lib.mkMerge [
      {
        allowedSigners = lib.concatMapStringsSep "\n" (key: ''${email} namespaces="git" ${key}'') (
          import ./ssh-authorized-keys.nix
        );
      }
      (lib.mkIf config.chris.git.signCommits {
        key = "~/.ssh/id_ed25519.pub";
        signByDefault = true;
        format = "ssh";
      })
    ];

    settings = {
      user = {
        name = "Sirius902";
        inherit email;
      };
      init.defaultBranch = "main";
    };
  };
}
