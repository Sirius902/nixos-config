{
  lib,
  pkgs,
}: {
  mkConsoleSocket = {
    unit,
    fifo,
    user,
    group ? user,
  }: {
    bindsTo = ["${unit}.service"];
    socketConfig = {
      ListenFIFO = fifo;
      SocketMode = "0660";
      SocketUser = user;
      SocketGroup = group;
      RemoveOnStop = true;
      FlushPending = true;
    };
  };

  mkFifoStop = {
    name,
    fifo,
    command,
  }:
    pkgs.writeShellScript "${name}-stop" ''
      [ -n "''${MAINPID:-}" ] && kill -0 "$MAINPID" 2>/dev/null || exit 0
      printf '%s\n' ${lib.escapeShellArg command} > ${lib.escapeShellArg fifo}

      # Wait for the server PID to disappear before returning, so systemd
      # doesn't attempt to SIGKILL it mid-save.
      while kill -0 "$MAINPID" 2>/dev/null; do
        sleep 1s
      done
    '';
}
