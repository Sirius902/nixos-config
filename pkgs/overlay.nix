final: prev: let
  pkgs = import ./all-packages.nix {
    pkgs = final;
  };
  addGhidraExtensions = ghidraArg: scope:
    (scope.overrideScope (self: _: {
      gamecube-loader = self.callPackage ./ghidra-extensions/gamecube-loader/package.nix ghidraArg;
      xex-loader-wv = self.callPackage ./ghidra-extensions/xex-loader-wv/package.nix ghidraArg;
    }))
    // {
      override = args:
        addGhidraExtensions
        (ghidraArg // final.lib.optionalAttrs (args ? ghidra) {inherit (args) ghidra;})
        (scope.override args);
    };
in
  pkgs
  // {
    ghidra-extensions = addGhidraExtensions {} prev.ghidra-extensions;

    # nixpkgs' ghidra/with-extensions.nix calls ./extensions.nix directly
    # instead of reading pkgs.ghidra-extensions.
    ghidra = prev.ghidra.overrideAttrs (finalAttrs: prevAttrs: {
      passthru =
        prevAttrs.passthru
        // {
          withExtensions = f:
            prevAttrs.passthru.withExtensions (exts:
              f (exts
                // (let
                  extra = final.ghidra-extensions.override {ghidra = finalAttrs.finalPackage;};
                in {
                  inherit (extra) gamecube-loader xex-loader-wv;
                })));
        };
    });
  }
