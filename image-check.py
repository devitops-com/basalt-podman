"""image-check.py: run at the end of the image build, inside the distroless runtime (no shell there, no ldd). Fails the
build unless every library each executable links resolves (the dynamic loader's --list, which is what ldd runs), the
engine starts, and the venv imports every package Basalt's requirements.txt lists. Removes itself."""
import glob
import os
import subprocess
import sys

loader = glob.glob("/usr/lib/*-linux-gnu/ld-linux-*.so.*")[0]
unresolved = []
for exe in sorted(glob.glob("/opt/basalt/bin/*")):
    listed = subprocess.run([loader, "--list", exe], capture_output=True, text=True).stdout
    unresolved += [f"{exe}: {line.strip()}" for line in listed.splitlines() if "not found" in line]
if unresolved:
    sys.exit("unresolved libraries:\n" + "\n".join(unresolved))

version = subprocess.run(["/opt/basalt/bin/basalt", "--version"], check=True, capture_output=True, text=True)
print("basalt", version.stdout.strip())

import jinja2, markupsafe, numpy, PIL, psutil, pypdf, regex, tqdm, yaml  # noqa: E401,F401,E402  (Basalt's packages)

print("libraries resolve; the engine starts; the venv imports Basalt's packages")
os.remove(__file__)
