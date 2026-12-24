"""Prints the names and licences of the crates that end up in the app, as JSON. `build-ios.sh` runs it.

    licences.py <cargo> <target> <licences of the toolchain>

What is not a crate, and UniFFI, whose crates come without a licence, is in `ios/licences.json`.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

APP = "tinkeeper-rules-apps"
# If there is a choice, one is enough. MIT is the shortest.
CHOICES = ("LICENSE-MIT*", "LICENSE.txt", "LICENSE.md", "LICENSE")

STD = """Copyright (c) The Rust Project Contributors

{mit}
It contains tables made from data of Unicode, under this licence:

{unicode}"""


def main(cargo: str, target: str, toolchain: Path) -> None:
    def ask(*arguments: str) -> str:
        return subprocess.run([cargo, *arguments, "--locked"], check=True, stdout=subprocess.PIPE, text=True).stdout

    metadata = json.loads(ask("metadata", "--format-version=1"))
    crates = {(crate["name"], crate["version"]): crate for crate in metadata["packages"]}
    # Macros only run while building, so nothing of them or of what they use is in the app.
    tree = ask("tree", f"--package={APP}", "--edges=normal,no-proc-macro", f"--target={target}", "--prefix=none")
    used = {(name, version[1:]) for name, version, *_ in map(str.split, tree.splitlines())}

    # The template has a line for the copyright, which is above it here.
    mit = re.sub(r"\A(MIT License\s+)?Copyright[^\n]*\n+", "", (toolchain / "MIT.txt").read_text())
    unicode = (toolchain / "Unicode-3.0.txt").read_text()
    found = [("Rust", STD.format(mit=mit, unicode=unicode).strip())]
    for name, version in sorted(used):
        crate = crates[name, version]
        # Our own have no source.
        if crate["source"] is None or name.startswith("uniffi"):
            continue
        folder = Path(crate["manifest_path"]).parent
        files = [file for choice in CHOICES for file in sorted(folder.glob(choice))][:1]
        if not files:
            sys.exit(f"{name} has no licence that rules/apps/licences.py finds")
        # The data has a licence of its own, whichever is chosen for the code.
        files += folder.glob("LICENSE-UNICODE")
        found.append((name, "\n\n".join(file.read_text().strip() for file in files)))
    json.dump([{"name": name, "text": text} for name, text in found], sys.stdout, ensure_ascii=False)


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], Path(sys.argv[3]))
