"""Bundle the license texts from the resolved Cargo graph."""
from collections import defaultdict
import json
from pathlib import Path
import platform
import subprocess
import sys

target = {"arm64": "aarch64", "x86_64": "x86_64"}[platform.machine()] + "-apple-darwin"
metadata = json.loads(subprocess.check_output([
    "cargo", "metadata", "--offline", "--locked", "--format-version", "1",
    "--filter-platform", target,
]))
project = Path(__file__).resolve().parent.parent
mit = (project / "LICENSE").read_text().split("\n\n", 2)[2]
licenses = defaultdict(list)
packages = sorted(metadata["packages"], key=lambda p: p["name"])
apache = next(Path(p["manifest_path"]).parent / "LICENSE-APACHE"
              for p in packages if (Path(p["manifest_path"]).parent / "LICENSE-APACHE").exists())

for p in packages:
    if p["name"] == "agent-listen":
        continue
    root = Path(p["manifest_path"]).parent
    label = f"{p['name']} {p['version']}  ({p['license']})"
    files = {f.name.lower(): f for f in root.iterdir() if f.is_file()}
    chosen = next((files[n] for n in ("license-mit", "license-mit.md", "license", "license.txt", "license-apache")
                   if n in files), None)
    if chosen:
        licenses[chosen.read_text().strip()].append(label)
    elif p["name"].startswith("objc2") or p["name"] == "dispatch2":
        # The published crates refer to the shared workspace MIT grant.
        licenses["Copyright (c) The objc2 contributors\nhttps://github.com/madsmtm/objc2/blob/main/LICENSE.md\n\n" + mit].append(label)
    elif p["name"] == "dasp_sample":
        licenses[apache.read_text().strip()].append(label)
    else:
        raise SystemExit("Missing license text for " + label)
    for n in ("license-unicode", "notice", "notice.txt"):
        if n in files:
            licenses[files[n].read_text().strip()].append(label)
    if p["name"] == "opusic-sys":
        licenses[(root / "opus" / "COPYING").read_text().strip()].append("Bundled libopus")

Path(sys.argv[1]).write_text("Third-party notices for Agent Listen\n\n" + "\n\n".join(
    "\n".join(names) + "\n\n" + body for body, names in licenses.items()
) + "\n")
