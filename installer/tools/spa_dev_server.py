#!/usr/bin/env python3
"""Local preview server for a single-page SELFSTEAL template.

Drop-in replacement for `python -m http.server [port] --bind ::` when
previewing a template (StoryWave and friends) that uses client-side
routing. Plain http.server has no SPA fallback: a direct hit or F5 on a
client-side route like /login 404s because no such file exists on disk.
This server mirrors the `try_files {path} /index.html` rule the real
Caddy/Nginx deployment already applies: any request that doesn't map to
an existing file falls back to index.html (served as itself, HTTP 200)
instead of a 404. Real files (assets/app.js, favicon.svg, ...) are still
served normally.

Usage (same CLI shape as `python -m http.server`):
    python spa_dev_server.py [port] [--bind ADDRESS] [--directory DIR]

Examples:
    cd installer/templates/templates/storywave
    python ../../../tools/spa_dev_server.py 8080 --bind ::
"""

import argparse
import contextlib
import http.server
import os
import socket
import sys


class SPARequestHandler(http.server.SimpleHTTPRequestHandler):
    def translate_path(self, path):
        requested = super().translate_path(path)
        if os.path.isfile(requested):
            return requested
        return os.path.join(self.directory, "index.html")


class DualStackServer(http.server.ThreadingHTTPServer):
    """Same dual-stack (IPv4+IPv6) binding behavior as `python -m http.server --bind ::`."""

    def server_bind(self):
        with contextlib.suppress(Exception):
            self.socket.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 0)
        return super().server_bind()

    def finish_request(self, request, client_address):
        self.RequestHandlerClass(request, client_address, self, directory=self.directory)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("port", default=8080, type=int, nargs="?")
    parser.add_argument("--bind", "-b", default="", metavar="ADDRESS",
                         help="bind address (default: all interfaces); use :: for dual-stack IPv6+IPv4")
    parser.add_argument("--directory", "-d", default=os.getcwd(),
                         help="directory to serve (default: current directory)")
    args = parser.parse_args()

    DualStackServer.address_family, address = (
        (socket.AF_INET6, (args.bind or "::", args.port))
        if socket.has_ipv6 and (args.bind == "::" or args.bind == "")
        else (socket.AF_INET, (args.bind, args.port))
    )

    DualStackServer.directory = args.directory
    with DualStackServer(address, SPARequestHandler) as httpd:
        host, port = httpd.socket.getsockname()[:2]
        url_host = f"[{host}]" if ":" in host else host
        print(f"Serving {args.directory!r} with SPA fallback on http://{url_host}:{port}/")
        print("Press Ctrl+C to stop.")
        try:
            httpd.serve_forever()
        except KeyboardInterrupt:
            sys.exit(0)


if __name__ == "__main__":
    main()
