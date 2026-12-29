#!/usr/bin/env python3
import re
import sys
from collections import defaultdict
from pathlib import Path

STRUCT = re.compile(r"^struct (ty\w+) \{\n(.*?)^\};", re.S | re.M)
POINTER = re.compile(r"\b\w+\s*\*")


def main(nimcache: str) -> int:
    bodies = defaultdict(lambda: defaultdict(list))
    for path in sorted(Path(nimcache).glob("*.c")):
        for name, body in STRUCT.findall(path.read_text(errors="replace")):
            bodies[name][POINTER.sub("void*", body.strip())].append(path.name)

    conflicts = {name: variants for name, variants in bodies.items() if len(variants) > 1}
    for name, variants in sorted(conflicts.items()):
        print(f"{name} has {len(variants)} different layouts:")
        for body, files in variants.items():
            print(f"  in {', '.join(files[:4])}{' ...' if len(files) > 4 else ''}:")
            for line in body.splitlines():
                print(f"    {line.strip()}")
    if conflicts:
        print(f"{len(conflicts)} types are laid out differently across C files")
        return 1
    print(f"OK: {len(bodies)} struct types are laid out the same in every C file")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1]))
