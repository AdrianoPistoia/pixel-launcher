#!/usr/bin/env python3
"""Cliente del server S6 (uid 2000) para correr los tests sin tocar la app.
Uso: s6.py [--port N] [--token T] [--timeout S] <comando shell...>
Token y puerto: --token/--port, o env S6_TOKEN/S6_PORT, o /tmp/s6.cfg ("puerto token").
Imprime out por stdout, err por stderr y sale con el code del comando (255 si no hay server)."""
import os, socket, sys, argparse

def cfg():
    port, tok = os.environ.get("S6_PORT"), os.environ.get("S6_TOKEN")
    try:
        p, t = open("/tmp/s6.cfg").read().split()
        port, tok = port or p, tok or t
    except Exception:
        pass
    return port, tok

def call(cmd, port, token, timeout=30):
    s = socket.create_connection(("127.0.0.1", int(port)), timeout=3)
    s.settimeout(timeout)
    s.sendall((token + "\n" + cmd + "\n").encode())
    buf = b""
    while True:
        d = s.recv(65536)
        if not d: break
        buf += d
    nl = buf.index(b"\n")
    h = dict(x.split("=") for x in buf[:nl].decode().split())
    lo, le = int(h["out"]), int(h["err"])
    body = buf[nl + 1:]
    return int(h["code"]), body[:lo].decode(errors="replace"), body[lo:lo + le].decode(errors="replace")

if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    ap.add_argument("--port"); ap.add_argument("--token"); ap.add_argument("--timeout", type=int, default=30)
    ap.add_argument("--time", action="store_true", help="imprime los ms por stderr")
    ap.add_argument("cmd", nargs=argparse.REMAINDER)
    a = ap.parse_args()
    cp, ct = cfg()
    port, token = a.port or cp, a.token or ct
    if not port or not token:
        sys.exit("falta puerto/token (ver encabezado)")
    import time
    t0 = time.time()
    try:
        code, out, err = call(" ".join(a.cmd), port, token, a.timeout)
    except OSError as e:
        sys.stderr.write(f"SIN SERVER: {e}\n"); sys.exit(255)
    sys.stdout.write(out); sys.stderr.write(err)
    if a.time: sys.stderr.write(f"[{int((time.time()-t0)*1000)} ms code={code}]\n")
    sys.exit(code)
