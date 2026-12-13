#!/usr/bin/env python3
"""Minimal Source RCON client for the ValheimRcon BepInEx plugin (stdlib only).

Runs ON the game host (playbook 40 ships it there via the script module): the plugin
whitelists 127.0.0.1 only, so the port is useless from anywhere else.

    RCON_PASSWORD=... valheim-rcon.py [--host 127.0.0.1] [--port 2458] -- COMMAND [ARG...]
    e.g. valheim-rcon.py showMessage "Server restarts in 5 minutes"

Exit 0 + the plugin's reply on stdout; exit 1 on auth failure / connection error.
"""
import argparse
import os
import socket
import struct
import sys

AUTH, EXEC, AUTH_RESPONSE = 3, 2, 2


def packet(req_id: int, ptype: int, body: str) -> bytes:
    payload = struct.pack("<ii", req_id, ptype) + body.encode("utf-8") + b"\x00\x00"
    return struct.pack("<i", len(payload)) + payload


def recv_exact(sock: socket.socket, n: int) -> bytes:
    buf = b""
    while len(buf) < n:
        chunk = sock.recv(n - len(buf))
        if not chunk:
            raise ConnectionError("connection closed by server")
        buf += chunk
    return buf


def read_packet(sock: socket.socket):
    (size,) = struct.unpack("<i", recv_exact(sock, 4))
    data = recv_exact(sock, size)
    req_id, ptype = struct.unpack("<ii", data[:8])
    return req_id, ptype, data[8:].rstrip(b"\x00").decode("utf-8", "replace")


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="127.0.0.1")
    ap.add_argument("--port", type=int, default=2458)
    ap.add_argument("--timeout", type=float, default=10)
    ap.add_argument("command", nargs=argparse.REMAINDER)  # after `--`: dash-args (-detailed) pass through
    a = ap.parse_args()
    a.command = [c for c in a.command if c != "--"]
    if not a.command:
        ap.error("COMMAND required")
    password = os.environ.get("RCON_PASSWORD", "")
    if not password:
        print("RCON_PASSWORD not set", file=sys.stderr)
        return 1
    try:
        with socket.create_connection((a.host, a.port), timeout=a.timeout) as s:
            s.sendall(packet(1, AUTH, password))
            # Some servers send an empty RESPONSE_VALUE before the AUTH_RESPONSE.
            while True:
                req_id, ptype, _ = read_packet(s)
                if ptype == AUTH_RESPONSE:
                    break
            if req_id == -1:
                print("RCON auth failed", file=sys.stderr)
                return 1
            s.sendall(packet(2, EXEC, " ".join(a.command)))
            _, _, body = read_packet(s)
            print(body)
    except (OSError, ConnectionError) as e:
        print(f"RCON error: {e}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
