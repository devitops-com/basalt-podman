#!/opt/basalt/.venv/bin/python
"""basalt-health [--live]: the container health check against the server on :8080.

Without an argument (the startup check, which also tells systemd the service is ready through Notify=healthy):
exit 0 once /health reports the model loaded. With --live (the regular check): exit 0 while /health answers at all,
loaded or not, so a model unloaded on purpose (POST /unload, or an engine the server is restarting) is not a
failure, but a server that stops answering is, and HealthOnFailure=kill hands it to systemd's restart."""
import json
import sys
import urllib.request

live = sys.argv[1:] == ["--live"]
try:
    with urllib.request.urlopen("http://127.0.0.1:8080/health", timeout=5) as r:
        state = json.load(r)
except Exception:
    sys.exit(1)
sys.exit(0 if live or state.get("loaded") else 1)
