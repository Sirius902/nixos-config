{
  # NOTE(Sirius902) Audio to the monitor goes out over the GPU's DisplayPort,
  # which crackles at smaller quanta than these.
  services.pipewire.extraConfig.pipewire."92-hdmi-buffer" = {
    "context.properties" = {
      "default.clock.quantum" = 2048;
      "default.clock.min-quantum" = 1024;
      "default.clock.max-quantum" = 4096;
    };
  };
}
