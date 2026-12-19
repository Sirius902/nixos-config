from __future__ import annotations

import argparse
import os
import signal
import socket
import sys
import threading
from datetime import UTC, datetime
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import FrameType
from urllib.parse import urlsplit

ALLOWED_FILES: dict[str, str] = {
    "/netboot.ipxe": "text/plain; charset=utf-8",
    "/bzImage": "application/octet-stream",
    "/initrd": "application/octet-stream",
}

CHUNK_SIZE = 256 * 1024
SOCKET_TIMEOUT = 30.0


def log(message: str) -> None:
    print(message, file=sys.stderr, flush=True)


def sd_notify(message: str) -> None:
    addr = os.environ.get("NOTIFY_SOCKET")
    if not addr:
        return
    sock_addr = "\0" + addr[1:] if addr.startswith("@") else addr
    with socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM) as sock:
        sock.sendto(message.encode("utf-8"), sock_addr)


def atomic_write_text(path: Path, content: str) -> None:
    tmp = path.parent / f".{path.name}.{os.getpid()}.{threading.get_ident()}.tmp"
    try:
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o644)
        with os.fdopen(fd, "w", encoding="utf-8") as fh:
            fh.write(content)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


def atomic_symlink(link_path: Path, target: Path) -> None:
    tmp = (
        link_path.parent
        / f".{link_path.name}.{os.getpid()}.{threading.get_ident()}.tmp"
    )
    try:
        tmp.unlink(missing_ok=True)
        tmp.symlink_to(target)
        os.replace(tmp, link_path)
    except BaseException:
        tmp.unlink(missing_ok=True)
        raise


class NetbootHTTPServer(ThreadingHTTPServer):
    allow_reuse_address = True
    daemon_threads = False
    block_on_close = True

    def __init__(
        self,
        server_address: tuple[str, int],
        *,
        image_dir: Path,
        run_dir: Path,
        local_script: Path,
    ) -> None:
        self.image_dir = image_dir
        self.run_dir = run_dir
        self.tftp_dir = run_dir / "tftp"
        self.local_script = local_script
        self._state_lock = threading.Lock()
        self._disarmed = False
        super().__init__(server_address, NetbootRequestHandler)

    def record_initrd_served(self, client_ip: str) -> bool:
        timestamp = datetime.now(UTC).strftime("%Y-%m-%dT%H:%M:%SZ")
        with self._state_lock:
            atomic_write_text(self.run_dir / "last-boot", f"{timestamp} {client_ip}\n")
            mode_file = self.run_dir / "mode"
            try:
                mode = mode_file.read_text(encoding="utf-8").strip()
            except OSError:
                mode = "off"
            if mode == "oneshot" and not self._disarmed:
                self._disarmed = True
                atomic_symlink(self.tftp_dir / "autoexec.ipxe", self.local_script)
                atomic_write_text(mode_file, "off\n")
                log(
                    f"oneshot: initrd served to {client_ip}; disarmed recovery mode and exiting"
                )
                return True
        return False


class NetbootRequestHandler(BaseHTTPRequestHandler):
    # HTTP/1.0 with Connection: close disables iPXE's HTTP/1.1 keep-alive so
    # oneshot shutdown drains cleanly without waiting for idle sockets.
    protocol_version = "HTTP/1.0"
    timeout = SOCKET_TIMEOUT

    @property
    def netboot_server(self) -> NetbootHTTPServer:
        assert isinstance(self.server, NetbootHTTPServer)
        return self.server

    def log_message(self, format: str, *args: object) -> None:
        log(f"{self.client_address[0]} - {format % args}")

    def do_HEAD(self) -> None:
        self._serve(send_body=False)

    def do_GET(self) -> None:
        self._serve(send_body=True)

    def _serve(self, *, send_body: bool) -> None:
        path = urlsplit(self.path).path
        content_type = ALLOWED_FILES.get(path)
        if content_type is None:
            self.send_response(404)
            self.send_header("Connection", "close")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        file_path = self.netboot_server.image_dir / path.lstrip("/")
        try:
            fh = file_path.open("rb")
        except OSError:
            self.send_response(404)
            self.send_header("Connection", "close")
            self.send_header("Content-Length", "0")
            self.end_headers()
            return

        should_shutdown = False
        try:
            with fh:
                file_size = os.fstat(fh.fileno()).st_size
                self.send_response(200)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(file_size))
                self.send_header("Connection", "close")
                self.end_headers()
                if not send_body:
                    return

                bytes_sent = 0
                while chunk := fh.read(CHUNK_SIZE):
                    self.wfile.write(chunk)
                    bytes_sent += len(chunk)
                self.wfile.flush()
        except (BrokenPipeError, ConnectionResetError, TimeoutError, OSError) as exc:
            log(f"{self.client_address[0]} - aborted {path}: {exc}")
            return

        if path == "/initrd" and bytes_sent == file_size:
            should_shutdown = self.netboot_server.record_initrd_served(
                self.client_address[0]
            )
        if should_shutdown:
            sd_notify("STOPPING=1")
            threading.Thread(target=self.netboot_server.shutdown, daemon=True).start()


def parse_args(argv: list[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Serve staged NixOS netboot recovery files over HTTP."
    )
    parser.add_argument("--bind", default="0.0.0.0")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--image-dir", type=Path, required=True)
    parser.add_argument("--run-dir", type=Path, required=True)
    parser.add_argument("--local-script", type=Path, required=True)
    return parser.parse_args(argv)


def main(argv: list[str] | None = None) -> int:
    args = parse_args(sys.argv[1:] if argv is None else argv)
    server = NetbootHTTPServer(
        (args.bind, args.port),
        image_dir=args.image_dir,
        run_dir=args.run_dir,
        local_script=args.local_script,
    )

    def handle_signal(signum: int, _frame: FrameType | None) -> None:
        log(f"received signal {signum}; shutting down")
        sd_notify("STOPPING=1")
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, handle_signal)
    signal.signal(signal.SIGINT, handle_signal)

    actual_port = server.server_address[1]
    log(f"serving {args.image_dir} on {args.bind}:{actual_port}")
    sd_notify("READY=1")
    try:
        server.serve_forever()
    finally:
        server.server_close()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
