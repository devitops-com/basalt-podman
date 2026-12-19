"""image-check.py: run at the end of the image build, inside the distroless runtime (no shell there, no ldd). Fails the
build unless every library each executable links resolves (the dynamic loader's --list, which is what ldd runs), cuBLAS
loads by name (Basalt 0.8.0 and later links none of it and loads it on first use), the engine starts, the venv imports
every package Basalt lists and, where Basalt pins them in uv.lock (0.8.0 and later), holds exactly those versions (the
check `basalt serve` makes before it starts, with Basalt's own code) and pyproject.toml pins the same. Removes itself."""
import ctypes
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

# By name, as the engine asks the loader for them: no path, so this also checks that the loader finds them.
for library in ("libcublasLt.so.13", "libcublas.so.13"):
    try:
        ctypes.CDLL(library)
    except OSError as e:
        sys.exit(f"{library} does not load: {e}")

version = subprocess.run(["/opt/basalt/bin/basalt", "--version"], check=True, capture_output=True, text=True)
print("basalt", version.stdout.strip())

import jinja2, markupsafe, numpy, PIL, psutil, pypdf, regex, tqdm, yaml  # noqa: E401,F401,E402  (Basalt's packages)

pinned = os.path.exists("/opt/basalt/uv.lock")
if pinned:
    sys.path.insert(0, "/opt/basalt")
    from serve.doctor import environment_problems  # noqa: E402  (Basalt's own check of the venv against uv.lock)
    problems = environment_problems()
    if problems:
        sys.exit("the venv is not the one uv.lock pins:\n" + "\n".join(problems))

    # pyproject.toml pins each of the project's packages at the version uv.lock has, as Basalt keeps the two (its
    # tests compare them): a lock resolved again here (the newest packages) must leave them that way.
    import re  # noqa: E402
    import tomllib  # noqa: E402
    with open("/opt/basalt/uv.lock", "rb") as f:
        locked = {p["name"]: p.get("version") for p in tomllib.load(f)["package"]}
    with open("/opt/basalt/pyproject.toml", "rb") as f:
        dependencies = tomllib.load(f)["project"]["dependencies"]
    loose = []
    for dependency in dependencies:
        name, _, version = dependency.split(";")[0].strip().partition("==")
        name = re.sub(r"[-_.]+", "-", name.split("[")[0].strip()).lower()
        if not version or locked.get(name) != version.strip():
            loose.append(f"{dependency!r} (uv.lock: {locked.get(name)})")
    if loose:
        sys.exit("pyproject.toml does not pin these at the versions uv.lock has:\n" + "\n".join(loose))

print("libraries resolve; cuBLAS loads; the engine starts; the venv imports Basalt's packages"
      + (" at the versions uv.lock pins" if pinned else ""))
os.remove(__file__)
