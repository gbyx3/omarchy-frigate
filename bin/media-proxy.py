#!/usr/bin/env python3
"""Local RTSP/HTTP front for Frigate go2rtc, reached through SOCKS5.

Qt Multimedia will not speak SOCKS, and it will not be told to carry RTSP
over TCP. So this process:

1. Listens on 127.0.0.1 for RTSP and forwards each connection through a
   SOCKS5 CONNECT to Frigate's go2rtc port.
2. Listens on 127.0.0.1 for HTTP; GET /<camera> remuxes that RTSP stream
   to MPEG-TS on the response, which MediaPlayer can play without a proxy.

Prints one JSON line with the two listen addresses, then runs until killed.
"""

from __future__ import annotations

import argparse
import fcntl
import json
import os
import re
import signal
import socket
import struct
import subprocess
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

CAM_ID = re.compile(r"^[A-Za-z][A-Za-z0-9_-]{0,63}$")
KEEPALIVE_IDLE = 10
KEEPALIVE_INTVL = 3
KEEPALIVE_CNT = 3
STREAM_IDLE = 20.0
ffmpeg_procs: set[subprocess.Popen] = set()
ffmpeg_lock = threading.Lock()


def tune_socket(s: socket.socket) -> None:
    s.setsockopt(socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    try:
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, KEEPALIVE_IDLE)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, KEEPALIVE_INTVL)
        s.setsockopt(socket.IPPROTO_TCP, socket.TCP_KEEPCNT, KEEPALIVE_CNT)
    except OSError:
        pass
    if hasattr(socket, "TCP_USER_TIMEOUT"):
        try:
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_USER_TIMEOUT, 20000)
        except OSError:
            pass


def socks5_connect(proxy_host: str, proxy_port: int, dest_host: str, dest_port: int,
                    timeout: float = 15.0) -> socket.socket:
    s = socket.create_connection((proxy_host, proxy_port), timeout=timeout)
    tune_socket(s)
    s.sendall(b"\x05\x01\x00")
    hello = s.recv(2)
    if hello != b"\x05\x00":
        s.close()
        raise OSError(f"socks5 method rejected: {hello!r}")
    try:
        packed = socket.inet_aton(dest_host)
        req = b"\x05\x01\x00\x01" + packed + struct.pack("!H", dest_port)
    except OSError:
        hostb = dest_host.encode("idna")
        if len(hostb) > 255:
            s.close()
            raise OSError("destination hostname too long")
        req = b"\x05\x01\x00\x03" + bytes([len(hostb)]) + hostb + struct.pack("!H", dest_port)
    s.sendall(req)
    hdr = s.recv(4)
    if len(hdr) < 4 or hdr[0] != 5 or hdr[1] != 0:
        s.close()
        raise OSError(f"socks5 connect failed: {hdr!r}")
    atyp = hdr[3]
    if atyp == 1:
        s.recv(6)
    elif atyp == 3:
        n = s.recv(1)
        if not n:
            s.close()
            raise OSError("socks5 truncated address")
        s.recv(n[0] + 2)
    elif atyp == 4:
        s.recv(18)
    else:
        s.close()
        raise OSError(f"socks5 unknown atyp {atyp}")
    s.settimeout(None)
    return s


def pipe(src: socket.socket, dst: socket.socket, idle: float | None = None) -> None:
    if idle is not None:
        src.settimeout(idle)
    try:
        while True:
            try:
                data = src.recv(65536)
            except TimeoutError:
                break
            if not data:
                break
            dst.sendall(data)
    except OSError:
        pass
    finally:
        for sock, how in ((dst, socket.SHUT_WR), (src, socket.SHUT_RD)):
            try:
                sock.shutdown(how)
            except OSError:
                pass


def splice(a: socket.socket, b: socket.socket) -> None:
    t1 = threading.Thread(target=pipe, args=(a, b), daemon=True)
    t2 = threading.Thread(target=pipe, args=(b, a), kwargs={"idle": STREAM_IDLE}, daemon=True)
    t1.start()
    t2.start()
    t1.join()
    t2.join()
    for s in (a, b):
        try:
            s.close()
        except OSError:
            pass


def listen_loopback() -> socket.socket:
    s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(("127.0.0.1", 0))
    s.listen(128)
    return s


def parse_hostport(value: str) -> tuple[str, int]:
    value = value.strip()
    if value.startswith("[") and "]" in value:
        host, _, rest = value[1:].partition("]")
        if rest.startswith(":"):
            return host, int(rest[1:])
        raise ValueError(f"bad address {value}")
    host, sep, port = value.rpartition(":")
    if not sep:
        raise ValueError(f"missing port in {value}")
    return host, int(port)


class RtspForward(threading.Thread):
    def __init__(self, sock: socket.socket, proxy: tuple[str, int], dest: tuple[str, int]):
        super().__init__(daemon=True)
        self.sock = sock
        self.proxy = proxy
        self.dest = dest
        self.port = sock.getsockname()[1]

    def run(self) -> None:
        while True:
            client, _ = self.sock.accept()
            threading.Thread(target=self._one, args=(client,), daemon=True).start()

    def _one(self, client: socket.socket) -> None:
        remote = None
        try:
            tune_socket(client)
            remote = socks5_connect(self.proxy[0], self.proxy[1], self.dest[0], self.dest[1])
            splice(client, remote)
        except OSError:
            try:
                client.close()
            except OSError:
                pass
            if remote is not None:
                try:
                    remote.close()
                except OSError:
                    pass


def make_http_handler(rtsp_port: int):
    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, fmt: str, *args) -> None:
            return

        def do_GET(self) -> None:
            camera = self.path.split("?", 1)[0].strip("/")
            if not CAM_ID.match(camera):
                self.send_error(404, "not a camera")
                return
            ffmpeg = [
                "ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error",
                "-rtsp_transport", "tcp",
                "-i", f"rtsp://127.0.0.1:{rtsp_port}/{camera}",
                "-an", "-c", "copy", "-f", "mpegts",
                "-mpegts_flags", "+resend_headers",
                "pipe:1",
            ]
            try:
                proc = subprocess.Popen(
                    ffmpeg,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.DEVNULL,
                )
            except OSError:
                self.send_error(500, "ffmpeg missing")
                return
            with ffmpeg_lock:
                ffmpeg_procs.add(proc)
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.send_header("Cache-Control", "no-cache, no-store")
            self.send_header("Connection", "close")
            self.end_headers()
            try:
                assert proc.stdout is not None
                while True:
                    chunk = proc.stdout.read(65536)
                    if not chunk:
                        break
                    self.wfile.write(chunk)
                    self.wfile.flush()
            except OSError:
                pass
            finally:
                proc.kill()
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    proc.kill()
                with ffmpeg_lock:
                    ffmpeg_procs.discard(proc)

        def do_HEAD(self) -> None:
            camera = self.path.split("?", 1)[0].strip("/")
            if not CAM_ID.match(camera):
                self.send_error(404, "not a camera")
                return
            self.send_response(200)
            self.send_header("Content-Type", "video/mp2t")
            self.end_headers()

    return Handler


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--socks", required=True, help="SOCKS5 host:port")
    parser.add_argument("--dest", required=True, help="go2rtc RTSP host:port")
    parser.add_argument("--state", required=True, help="JSON state file to write")
    parser.add_argument("--lock", default="", help="lock file so only one proxy runs")
    args = parser.parse_args()

    lock_fh = None
    if args.lock:
        os.makedirs(os.path.dirname(args.lock) or ".", mode=0o700, exist_ok=True)
        lock_fh = open(args.lock, "a+b")
        try:
            fcntl.flock(lock_fh.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            if os.path.isfile(args.state):
                with open(args.state, encoding="utf-8") as fh:
                    sys.stdout.write(fh.read().strip() + "\n")
                    sys.stdout.flush()
            signal.pause()
            return 0

    proxy = parse_hostport(args.socks)
    dest = parse_hostport(args.dest)

    rtsp_sock = listen_loopback()
    rtsp = RtspForward(rtsp_sock, proxy, dest)
    rtsp.start()

    httpd = ThreadingHTTPServer(("127.0.0.1", 0), make_http_handler(rtsp.port))
    http_port = httpd.server_address[1]

    state = {
        "ok": True,
        "rtsp": f"127.0.0.1:{rtsp.port}",
        "http": f"127.0.0.1:{http_port}",
        "dest": f"{dest[0]}:{dest[1]}",
        "socks": f"{proxy[0]}:{proxy[1]}",
    }
    os.makedirs(os.path.dirname(args.state) or ".", mode=0o700, exist_ok=True)
    tmp = args.state + ".tmp"
    with open(tmp, "w", encoding="utf-8") as fh:
        json.dump(state, fh)
    os.replace(tmp, args.state)
    print(json.dumps(state), flush=True)

    def _stop(*_args) -> None:
        with ffmpeg_lock:
            kids = list(ffmpeg_procs)
            ffmpeg_procs.clear()
        for proc in kids:
            try:
                proc.kill()
            except OSError:
                pass
        try:
            os.unlink(args.state)
        except OSError:
            pass
        os._exit(0)

    signal.signal(signal.SIGTERM, _stop)
    signal.signal(signal.SIGINT, _stop)

    httpd.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
