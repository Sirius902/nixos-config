{
  # NOTE(Sirius902) Audio over the AMD GPU HDA controller crackles at zero ALSA
  # headroom.
  services.pipewire.wireplumber.extraConfig."92-gpu-audio-headroom" = {
    "monitor.alsa.rules" = [
      {
        matches = [
          {"node.name" = "~alsa_output\\.pci-0000_03_00\\.1\\..*";}
        ];
        actions.update-props = {
          "api.alsa.headroom" = 512;
        };
      }
    ];
  };
}
