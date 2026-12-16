"""Verify ARM64 native-hook thunks preserve X8 and D0-D7 before their first call.

Usage: python verify_native_thunks.py <libmodloader.so> <llvm-nm> <llvm-objdump>
The check uses the *linked binary*, because C++ source ordering does not
prevent a compiler from inserting a TLS resolver call ahead of inline asm.
"""

import re
import subprocess
import sys


def run(*args):
    return subprocess.check_output(args, text=True, errors="replace")


def main():
    if len(sys.argv) != 4:
        raise SystemExit(__doc__)
    library, nm, objdump = sys.argv[1:]
    symbols = run(nm, "-anC", library)
    addresses = {}
    for line in symbols.splitlines():
        match = re.match(r"^([0-9a-f]+)\s+\w\s+native_hooks::thunk_(\d+)\(", line)
        if match:
            addresses[int(match.group(2))] = int(match.group(1), 16)
    if set(addresses) != set(range(64)):
        raise SystemExit(f"Expected 64 thunks, found {len(addresses)}")

    for index, start in sorted(addresses.items()):
        body = run(objdump, "-d", f"--start-address={start}",
                   f"--stop-address={start + 256}", library)
        instructions = []
        for line in body.splitlines():
            match = re.match(r"^\s*[0-9a-f]+:\s+(?:[0-9a-f]{2}\s+){4}(.+)$", line)
            if match:
                instructions.append(match.group(1))
        first_call = next((i for i, ins in enumerate(instructions)
                           if re.search(r"\bbl(?:r)?\s", ins)), None)
        captures = [next((i for i, ins in enumerate(instructions)
                          if re.search(rf"\bstp\s+d{lo},\s*d{lo+1},", ins)), None)
                    for lo in (0, 2, 4, 6)]
        if first_call is None or any(i is None or i >= first_call for i in captures):
            raise SystemExit(f"thunk_{index}: D0-D7 capture is not before first call")
        x8_capture = next((i for i, ins in enumerate(instructions)
                           if re.search(r"\bstr\s+x8,\s*\[sp,\s*#96\]", ins)), None)
        x8_write = next((i for i, ins in enumerate(instructions)
                         if re.match(r"\s*(?:mov|ldr|ldp|add|sub|orr|and|eor|adr|adrp)\s+[wx]8\b", ins)), None)
        if x8_capture is None or x8_capture >= first_call or (
                x8_write is not None and x8_write < x8_capture):
            raise SystemExit(f"thunk_{index}: X8 was not captured before its first write/call")
    print("PASS: all 64 native thunks capture X8 and D0-D7 before any call")


if __name__ == "__main__":
    main()
