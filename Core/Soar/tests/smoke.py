#!/usr/bin/env python3
"""Exercise the actual CLI and upstream Soar server using only local sockets."""

import contextlib
import http.server
import pathlib
import select
import socket
import subprocess
import sys
import tempfile
import threading
import time

BODY = b'{"hoster":"Soar smoke","traffic":"1GB"}'


class Subscription(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        if self.path != "/subscription":
            self.send_error(404)
            return
        self.send_response(200)
        self.send_header("Content-Length", str(len(BODY)))
        self.end_headers()
        self.wfile.write(BODY)

    def log_message(self, *_):
        pass


@contextlib.contextmanager
def process(args, **opts):
    proc = subprocess.Popen(args, **opts)
    try:
        yield proc
    finally:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait()


def main(client, server):
    with tempfile.TemporaryDirectory() as temp, http.server.HTTPServer(
        ("127.0.0.1", 0), Subscription
    ) as origin, contextlib.ExitStack() as stack:
        thread = threading.Thread(target=origin.serve_forever, daemon=True)
        thread.start()
        stack.callback(origin.shutdown)
        keys = dict(
            line.split(maxsplit=1)
            for line in subprocess.check_output([server, "keygen"], text=True).splitlines()
        )
        key = pathlib.Path(temp) / "key"
        key.touch(mode=0o600)
        key.write_text(keys["private"])
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as probe:
            probe.bind(("127.0.0.1", 0))
            dns_port = probe.getsockname()[1]
        zone = "smoke.invalid"
        upstream = stack.enter_context(process(
            [server, "-zone", zone, "-key-file", str(key),
             "-listen", f"127.0.0.1:{dns_port}", "-allow-private",
             "-allow-ports", str(origin.server_port)],
            stderr=subprocess.PIPE,
            text=True,
        ))
        deadline = time.monotonic() + 5
        while upstream.poll() is None and time.monotonic() < deadline:
            if select.select([upstream.stderr], [], [], 0.1)[0]:
                line = upstream.stderr.readline()
                if "listen" in line:
                    break
        if upstream.poll() is not None:
            raise RuntimeError("local Soar server did not start")

        proxy = stack.enter_context(process(
            [client, "--zone", zone, "--pubkey", keys["public"],
             "--resolver", f"127.0.0.1:{dns_port}", "--listen", "127.0.0.1:0"],
            stdout=subprocess.PIPE,
            text=True,
        ))
        if not select.select([proxy.stdout], [], [], 5)[0]:
            raise RuntimeError("local SOCKS5 listener did not start")
        ready = proxy.stdout.readline().strip()
        assert ready.startswith("SOAR_READY 127.0.0.1:"), ready
        actual = subprocess.check_output(
            ["curl", "--max-time", "25", "--fail", "--silent", "--show-error",
             "--noproxy", "", "--socks5-hostname", ready.split()[1],
             f"http://127.0.0.1:{origin.server_port}/subscription"]
        )
        assert actual == BODY, actual


if __name__ == "__main__":
    main(*sys.argv[1:])
