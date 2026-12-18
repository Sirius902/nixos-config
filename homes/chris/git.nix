{
  config,
  lib,
  ...
}: {
  options.chris.git.signCommits = lib.mkEnableOption "SSH commit signing";

  config.programs.git = {
    enable = true;

    signing = lib.mkIf config.chris.git.signCommits {
      key = "~/.ssh/id_ed25519.pub";
      signByDefault = true;
      format = "ssh";
    };

    settings = {
      user = {
        name = "Sirius902";
        email = "10891979+Sirius902@users.noreply.github.com";
      };
      init.defaultBranch = "main";
    };
  };
}
