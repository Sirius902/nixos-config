{
  dusklight,
  lib,
  nix-update-script,
  stdenv,
}:
(dusklight.override {
  nodVersion = "v2.0.0-alpha.10";
  nodHashes = {
    darwin = "sha256-8ZEejxksVgShNKUVRCBYaLOp9x/qOC9pAeVrElQUGUk=";
    linux = "sha256-FVQWECVA2gWdc+n5OQ/Tvwn8z0qdgjSd1WlFt5HKOec=";
  };
  nodSrcHash = "sha256-r8qDlOVxv5iKiFjJQrcBuL9HVoOM3yEjRVnQIMqaICs=";
  nodCargoHash = "sha256-ttn/on9iaWbRVf1DJXlBtweEyuLS4PBIIJbOF6+cNIY=";
  symgenVersion = "1.3.2";
  symgenHashes = {
    darwin = "sha256-A0SDjRZ03wnBfD7t3PJuuJwzP9uF39ePaK3ENgcOzL4=";
    linux = "sha256-69YvuWI6zJQrYpVgniMG+FpzBDsKihF/IHK3Yd0I5o8=";
  };
  symgenSrcHash = "sha256-2I455HAhDJek3BDGZT1xSwO/9i4ZnKzSizwVYzEip84=";
  symgenCargoHash = "sha256-2qoz6fWGQsrWj35VaZewyv3HUUDcptnDN6oHkIodh/E=";
  funchookVersion = null;
  rmluiUrl = "https://github.com/mikke89/RmlUi/archive/f9b8c9e2935d5df2c7dff2c190d3968e99b0c3dc.tar.gz";
  rmluiHash = "sha256-g4O/JZUrrcseOz8o2QJRt+2CeuiLnVeuDJc906xvuIg=";
  tracyUrl = "https://github.com/wolfpld/tracy/archive/6789e7d6f9a65ec98926b602097a33a9676d2606.tar.gz";
  tracyHash = "sha256-Xxyd7G/mnXEPpN+ehmwl0AkAhS3CwObpJNDgcqbdUJg=";
})
.overrideAttrs (finalAttrs: prevAttrs: {
  pname = "dusklight-tphd";
  version = "0-unstable-2026-08-11";
  src = prevAttrs.src.override {
    rev = "d6e4d0b58deff9c20519060493e285c13a5f1887";
    hash = "sha256-wlL7KWkG2kuuGhZeoP36MpDGMJqYA8Z14ejzS0iOSCI=";
  };

  postPatch =
    (prevAttrs.postPatch or "")
    + ''
      # Store data under TwilitRealm/DusklightTPHD.
      substituteInPlace src/dusk/app_info.hpp \
        --replace-fail '.appName = "Dusklight"' '.appName = "DusklightTPHD"' \
        --replace-fail 'AppName = "Dusklight"' 'AppName = "DusklightTPHD"'
      substituteInPlace src/dusk/data.cpp \
        --replace-fail '.appName = "Dusk"}' '.appName = "DusklightTPHD"}'
      substituteInPlace CMakeLists.txt \
        --replace-fail 'set(DUSK_BUNDLE_NAME Dusklight)' 'set(DUSK_BUNDLE_NAME "Dusklight (TPHD)")' \
        --replace-fail 'set(DUSK_BUNDLE_IDENTIFIER dev.twilitrealm.dusk)' 'set(DUSK_BUNDLE_IDENTIFIER dev.twilitrealm.dusk-tphd)'
    '';

  postInstall =
    (prevAttrs.postInstall or "")
    + lib.optionalString stdenv.hostPlatform.isLinux ''
      mv $out/share/${finalAttrs.pname}/dusklight $out/share/${finalAttrs.pname}/dusklight-tphd
      rm $out/bin/dusklight
      ln -s $out/share/${finalAttrs.pname}/dusklight-tphd $out/bin/dusklight-tphd

      mv $out/share/applications/dev.twilitrealm.dusk.desktop \
       $out/share/applications/dev.twilitrealm.dusk-tphd.desktop

      for f in $out/share/icons/hicolor/*/apps/*dusk.png; do
        mv "$f" "''${f%dusk.png}dusk-tphd.png"
      done

      substituteInPlace $out/share/applications/dev.twilitrealm.dusk-tphd.desktop \
        --replace-fail "Exec=dusklight" "Exec=dusklight-tphd" \
        --replace-fail "''\nName=Dusklight''\n" "''\nName=Dusklight (TPHD)''\n" \
        --replace-fail "Icon=dev.twilitrealm.dusk" "Icon=dev.twilitrealm.dusk-tphd"
    ''
    + lib.optionalString stdenv.hostPlatform.isDarwin ''
      mv $out/Applications/Dusklight.app $out/Applications/DusklightTPHD.app
      rm $out/bin/dusklight
      ln -s $out/Applications/DusklightTPHD.app/Contents/MacOS/Dusklight $out/bin/dusklight-tphd
    '';

  passthru =
    (prevAttrs.passthru or {})
    // {
      updateScript = nix-update-script {
        extraArgs = [
          "--version=branch=tphd"
          "--version-regex=(0-unstable-.*)"
        ];
      };
    };

  meta =
    prevAttrs.meta
    // {mainProgram = "dusklight-tphd";}
    // lib.optionalAttrs stdenv.hostPlatform.isDarwin {
      mainDarwinApp = "DusklightTPHD.app";
    };
})
