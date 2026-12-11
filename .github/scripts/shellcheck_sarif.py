#!/usr/bin/env python3
"""shellcheck_sarif.py OUT FILE...: run ShellCheck on FILE... and write its findings to OUT as SARIF 2.1.0, for GitHub
code scanning. Exits 0 whatever ShellCheck finds (the alerts are the result); non-zero only if ShellCheck fails to run."""
import json
import subprocess
import sys

LEVELS = {"error": "error", "warning": "warning", "info": "note", "style": "note"}

out, files = sys.argv[1], sys.argv[2:]
p = subprocess.run(["shellcheck", "--format=json1", "--external-sources", *files], capture_output=True, text=True)
if p.returncode not in (0, 1):                  # 0: clean, 1: findings; anything else is ShellCheck failing
    sys.exit(f"shellcheck failed ({p.returncode}): {p.stderr.strip()}")
comments = json.loads(p.stdout or '{"comments": []}')["comments"]
version = subprocess.run(["shellcheck", "--version"], capture_output=True, text=True).stdout.split("version:")[-1].split()[0]

rules, results = {}, []
for c in comments:
    rid = f"SC{c['code']}"
    rules.setdefault(rid, {"id": rid, "name": rid, "shortDescription": {"text": rid},
                           "helpUri": f"https://www.shellcheck.net/wiki/{rid}"})
    results.append({
        "ruleId": rid,
        "level": LEVELS.get(c["level"], "warning"),
        "message": {"text": c["message"]},
        "locations": [{"physicalLocation": {
            "artifactLocation": {"uri": c["file"]},
            "region": {"startLine": c["line"], "startColumn": c["column"],
                       "endLine": c["endLine"], "endColumn": c["endColumn"]}}}],
    })

sarif = {"version": "2.1.0", "$schema": "https://json.schemastore.org/sarif-2.1.0.json",
         "runs": [{"tool": {"driver": {"name": "ShellCheck", "version": version,
                                       "informationUri": "https://www.shellcheck.net", "rules": list(rules.values())}},
                   "results": results}]}
with open(out, "w", encoding="utf-8") as f:
    json.dump(sarif, f, indent=1)
print(f"shellcheck: {len(results)} finding(s) in {len(files)} file(s) -> {out}")
