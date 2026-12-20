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
        # Both WebRTC AEC3 and DeepFilterNet3 run on 480-sample (10 ms) frames;
        # power-of-two rounding drops 480 to 256, causing DeepFilterNet RTF underruns.
        "context.properties" = {
          "clock.power-of-two-quantum" = false;
        };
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
                "audio.channels" = 1;
                "audio.position" = ["MONO"];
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
                # WirePlumber's filter-utils.lua mishandles filter.smart.before.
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
                # The app-facing filter must stay Audio/Source: pipewire-pulse rejects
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
