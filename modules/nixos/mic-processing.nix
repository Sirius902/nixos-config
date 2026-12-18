{
  config,
  lib,
  pkgs,
  ...
}: let
  cfg = config.my.micProcessing;
in {
  options.my.micProcessing.enable = lib.mkEnableOption "PipeWire echo cancellation and DeepFilterNet noise suppression";

  config = lib.mkIf cfg.enable {
    services.pipewire.extraLadspaPackages = [pkgs.deepfilternet];

    services.pipewire.extraConfig.pipewire = {
      "98-echo-cancel" = {
        "context.modules" = [
          {
            name = "libpipewire-module-echo-cancel";
            args = {
              "library.name" = "aec/libspa-aec-webrtc";
              "monitor.mode" = true;
              "audio.rate" = 48000;
              "aec.args" = {
                "webrtc.high_pass_filter" = true;
                "webrtc.noise_suppression" = false;
                "webrtc.gain_control" = false;
              };
              "capture.props" = {
                "node.name" = "capture.echo_cancel_source";
                "node.passive" = true;
              };
              "sink.props" = {
                "node.name" = "monitor.echo_cancel_source";
                "node.passive" = true;
              };
              "source.props" = {
                "node.name" = "echo_cancel_source";
                "node.description" = "Echo-Canceled Microphone";
                "media.class" = "Audio/Source/Internal";
                "audio.channels" = 1;
                "audio.position" = ["MONO"];
                "filter.smart" = true;
                "filter.smart.name" = "echo-cancel";
                # Source smart filters walk app -> hardware, so placing echo-cancel
                # after deepfilter runs AEC on the raw mic before neural denoising;
                # WirePlumber 0.5.21's filter-utils.lua mishandles filter.smart.before.
                "filter.smart.after" = ["deepfilter"];
              };
            };
          }
        ];
      };

      "99-deepfilternet" = {
        "context.modules" = [
          {
            name = "libpipewire-module-filter-chain";
            args = {
              "node.description" = "Noise Canceling Microphone";
              "media.name" = "Noise Canceling Microphone";
              "filter.graph" = {
                nodes = [
                  {
                    type = "ladspa";
                    name = "deepfilter";
                    plugin = "libdeep_filter_ladspa";
                    label = "deep_filter_mono";
                    control = {
                      "Attenuation Limit (dB)" = 80.0;
                    };
                  }
                ];
              };
              "audio.rate" = 48000;
              "audio.position" = ["MONO"];
              "capture.props" = {
                "node.name" = "capture.deepfilter_source";
                "node.passive" = true;
              };
              "playback.props" = {
                "node.name" = "deepfilter_source";
                # Tail of the chain must stay Audio/Source: pipewire-pulse rejects
                # Audio/Source/Internal peers, stalling PulseAudio clients until timeout.
                "media.class" = "Audio/Source";
                "filter.smart" = true;
                "filter.smart.name" = "deepfilter";
              };
            };
          }
        ];
      };
    };
  };
}
