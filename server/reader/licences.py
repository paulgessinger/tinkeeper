"""Prints the licences of the crates in the program for the browser. `build.sh` runs it.

licences.py <cargo> <target> <licences of the toolchain>

Like `rules/apps/licences.py`, but as text, and for crates that come without the file.
"""

import json
import re
import subprocess
import sys
from pathlib import Path

CHOICES = ("LICENSE-MIT*", "LICENSE.txt", "LICENSE")
"""If there is a choice, one is enough. MIT is the shortest."""


def main(cargo: str, target: str, toolchain: Path) -> None:
    def ask(*arguments: str) -> str:
        command = [cargo, *arguments, "--locked"]
        return subprocess.run(command, check=True, stdout=subprocess.PIPE, text=True).stdout

    metadata = json.loads(ask("metadata", "--format-version=1"))
    crates = {(crate["name"], crate["version"]): crate for crate in metadata["packages"]}
    # Macros only run while building, so nothing of them is in the program.
    edges = "--edges=normal,no-proc-macro"
    tree = ask("tree", edges, f"--target={target}", "--prefix=none")
    used = {(name, version[1:]) for name, version, *_ in map(str.split, tree.splitlines())}
    # The template has a line for the copyright, which is above it here.
    template = (toolchain / "MIT.txt").read_text()
    mit = re.sub(r"\A(MIT License\s+)?Copyright[^\n]*\n+", "", template)
    unicode = (toolchain / "Unicode-3.0.txt").read_text()

    texts = {"Rust": f"Copyright (c) The Rust Project Contributors\n\n{mit}\n{unicode}"}
    for name, version in sorted(used):
        crate = crates[name, version]
        if crate["source"] is None:  # This one
            continue
        folder = Path(crate["manifest_path"]).parent
        files = [file for choice in CHOICES for file in sorted(folder.glob(choice))][:1]
        if files:
            files += folder.glob("LICENSE-UNICODE")
            texts[name] = "\n\n".join(file.read_text() for file in files)
        elif "MIT" in crate["license"] and crate["authors"]:
            texts[name] = f"Copyright (c) {', '.join(crate['authors'])}\n\n{mit}"
        else:
            sys.exit(f"The licence of {name} was not found")
    for name, text in texts.items():
        print(f"\n{'-' * 80}\n\n{name}\n\n{text.strip()}")


if __name__ == "__main__":
    main(sys.argv[1], sys.argv[2], Path(sys.argv[3]))
