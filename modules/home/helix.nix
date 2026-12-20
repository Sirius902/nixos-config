{
  programs.helix = {
    enable = true;
    defaultEditor = true;
    settings = {
      theme = "kanagawa";
      editor = {
        line-number = "relative";
        insert-final-newline = true;
        trim-trailing-whitespace = true;
        indent-guides.render = true;
      };
      keys.normal = {
        Y = "yank_joined";
      };
      keys.select.Y = "yank_joined";
      # TODO(Sirius902) Enable sticky context once this is resolved.
      # https://github.com/helix-editor/helix/issues/396
    };
    # TODO(Sirius902) Remove once this is fixed in taplo.
    # https://github.com/helix-editor/helix/pull/9915#issuecomment-2214001123
    languages.language = [
      {
        name = "toml";
        roots = ["."];
      }
    ];
  };
}
