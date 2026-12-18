"""The stand-in for Basalt in test/run.sh: the image's entry point in a guest that has no GPU.

It takes the command lines the installers and the unit give the real `basalt` (serve, doctor, config check), needs no
GPU and no model, and reports through /health what it found of the things the unit promises the server: the user it
runs as, the mounts, the device podman hands it, the network. test/run.sh reads that report and judges it.

  serve --config FILE --host ADDR --port N --totals-file FILE [--allowed-host NAME]... [--api-key-file FILE]
      /health answers {"loaded": false} for the first LOAD_SECONDS, as a server loading its model does, then
      {"loaded": true, "standin": {...}}. /v1/models wants the API key when there is one. After a request for
      /standin/hang, /health answers no more: a server that hangs. On SIGTERM it takes STOP_SECONDS to stop, as the
      real server does while it writes its conversation cache, and leaves a mark in the cache folder when it got to
      the end of that.
  doctor [--config FILE]      fails without the device, or when FILE is not readable
  config check FILE           fails when FILE is not readable
"""
import argparse
import errno
import http.server
import json
import os
import signal
import socket
import sys
import threading
import time

LOAD_SECONDS = 10           # several startup health checks (2 s apart): the unit's start has to wait for them
STOP_SECONDS = 15           # longer than podman's default stop timeout (10 s): the unit's StopTimeout has to hold
CACHE = "/home/basalt/.cache/basalt"
# What the stand-in CDI specification in the guest hands the container: a variable, and the node the NVIDIA driver
# has under this name, made by hand in the guest. No driver is behind it, so opening it fails; how it fails is the
# point: "no such device" comes from the kernel after every permission has let the container through, "permission
# denied" from a host that keeps containers away from device nodes (SELinux), as it would from the real card.
DEVICE = "/dev/nvidiactl"
DEVICE_MARK = "BASALT_STANDIN_GPU"
REFUSED = ("EACCES", "EPERM")


def device_report() -> dict:
    try:
        os.close(os.open(DEVICE, os.O_RDWR))
        opened = "opened"
    except OSError as error:
        opened = errno.errorcode.get(error.errno, str(error.errno))
    return {"env": os.environ.get(DEVICE_MARK), "node": os.path.exists(DEVICE), "open": opened}


def have_device() -> bool:
    report = device_report()
    return bool(report["env"]) and report["node"] and report["open"] not in REFUSED


def reaches(host: str, port: int) -> bool:
    """Whether a TCP connection out of the container gets anywhere: an answer, or a refusal from the other end."""
    try:
        socket.create_connection((host, port), timeout=3).close()
        return True
    except ConnectionRefusedError:
        return True
    except OSError:
        return False


def writable(folder: str) -> bool:
    path = os.path.join(folder, f".standin-write-{os.getpid()}")
    try:
        with open(path, "w", encoding="utf-8") as f:
            f.write("x")
        os.unlink(path)
        return True
    except OSError:
        return False


def serve(args: argparse.Namespace) -> int:
    with open(args.config, encoding="utf-8") as f:          # the config has to be there and readable, as for Basalt
        config_bytes = len(f.read())
    key = None
    if args.api_key_file:
        with open(args.api_key_file, encoding="utf-8") as f:
            key = f.readline().strip()
    with open(os.path.join(CACHE, "standin-started"), "w", encoding="utf-8") as f:
        f.write(f"{os.getuid()}:{os.getgid()}\n")
    try:
        os.unlink(os.path.join(CACHE, "standin-stopped"))
    except FileNotFoundError:
        pass
    report = {
        "uid": os.getuid(), "gid": os.getgid(),
        "config_bytes": config_bytes,
        "models_writable": writable(os.path.dirname(args.config)),
        "cache_writable": writable(CACHE),
        "totals_file": args.totals_file,
        "api_key": bool(key),
        "allowed_hosts": args.allowed_host,
        "device": device_report(),
        # Out of the container: the guest's own gateway (libvirt's, which answers on 53) and the internet.
        "reaches": {"gateway": reaches("192.168.122.1", 53), "internet": reaches("1.1.1.1", 443)},
        "root_writable": writable("/"),
        "tz": time.strftime("%Z"),
    }
    started = time.monotonic()
    hung = threading.Event()

    class Handler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def answer(self, status, body):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):                                   # noqa: N802 (the base class names it)
            if self.path == "/standin/hang":
                hung.set()
                self.answer(200, {"hung": True})
            elif self.path == "/health":
                if hung.is_set():
                    time.sleep(3600)
                    return
                loaded = time.monotonic() - started >= LOAD_SECONDS
                self.answer(200, {"loaded": loaded, "standin": report, "peer": self.client_address[0]})
            elif self.path == "/v1/models":
                if key and self.headers.get("Authorization") != f"Bearer {key}":
                    self.answer(401, {"error": "the API key"})
                else:
                    self.answer(200, {"data": [{"id": "standin"}]})
            else:
                self.answer(404, {"error": "not here"})

    server = http.server.ThreadingHTTPServer((args.host, args.port), Handler)

    def stop(*_):
        def slowly():
            time.sleep(STOP_SECONDS)
            with open(os.path.join(CACHE, "standin-stopped"), "w", encoding="utf-8") as f:
                f.write("stopped in order\n")
            server.shutdown()
        threading.Thread(target=slowly, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    print(f"stand-in: serving on {args.host}:{args.port}", flush=True)
    server.serve_forever()
    return 0


def doctor(args: argparse.Namespace) -> int:
    if args.config:
        with open(args.config, encoding="utf-8") as f:
            f.read()
    if not have_device():
        print(f"stand-in doctor: no usable device in this container: {json.dumps(device_report())}")
        return 1
    print(f"stand-in doctor: the device is here, uid {os.getuid()}")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(prog="basalt (stand-in)")
    commands = parser.add_subparsers(dest="command", required=True)
    s = commands.add_parser("serve")
    s.add_argument("--config", required=True)
    s.add_argument("--host", default="0.0.0.0")
    s.add_argument("--port", type=int, default=8080)
    s.add_argument("--totals-file")
    s.add_argument("--allowed-host", action="append", default=[])
    s.add_argument("--api-key-file")
    d = commands.add_parser("doctor")
    d.add_argument("--config")
    c = commands.add_parser("config")
    c.add_argument("action", choices=["check"])
    c.add_argument("file")
    args = parser.parse_args()
    if args.command == "serve":
        return serve(args)
    if args.command == "doctor":
        return doctor(args)
    with open(args.file, encoding="utf-8") as f:
        f.read()
    return 0


if __name__ == "__main__":
    sys.exit(main())
