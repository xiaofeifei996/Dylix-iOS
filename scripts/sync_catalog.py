#!/usr/bin/env python3
"""Sync AOJITSettingsView.swift catalog with a freshly recorded rootfs.

For each catalog entry, read the module file in the rootfs (following
soname symlinks), extract its ELF NT_GNU_BUILD_ID, look up the installed
apk package version in <rootfs>/lib/apk/db/installed, and rewrite the
entry's buildId / package / apkSpec in the Swift source.

Usage:
    python3 sync_catalog.py <rootfs> <AOJITSettingsView.swift> [--dry-run]

Exit code 0 even if some modules are missing (they are reported and left
unchanged); non-zero only on unreadable inputs.
"""
import re
import struct
import sys
from pathlib import Path

# Catalog entries whose apkSpec was nil only because the recorded build had
# left the Alpine repo. After a re-record the recorded build IS in the repo,
# so the install button becomes meaningful again.
ENABLE_APK_SPEC = {"Python", "Node.js"}


def elf_build_id(data: bytes):
    """NT_GNU_BUILD_ID from PT_NOTE segments of a 64-bit LE ELF, or None."""
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2:
        return None
    phoff = struct.unpack_from("<Q", data, 0x20)[0]
    phentsize = struct.unpack_from("<H", data, 0x36)[0]
    phnum = struct.unpack_from("<H", data, 0x38)[0]
    for i in range(phnum):
        ph = phoff + i * phentsize
        if ph + 56 > len(data):
            break
        if struct.unpack_from("<I", data, ph)[0] != 4:  # PT_NOTE
            continue
        off = struct.unpack_from("<Q", data, ph + 8)[0]
        end = off + struct.unpack_from("<Q", data, ph + 32)[0]
        while off + 12 <= min(end, len(data)):
            namesz, descsz, typ = struct.unpack_from("<III", data, off)
            desc = off + 12 + ((namesz + 3) & ~3)
            if (typ == 3 and namesz == 4 and desc + descsz <= len(data)
                    and data[off + 12:off + 15] == b"GNU"):
                return data[desc:desc + descsz].hex()
            off = desc + ((descsz + 3) & ~3)
    return None


def module_build_id(rootfs: Path, module: str):
    """Build-id of a guest module path inside rootfs, following symlinks."""
    path = rootfs / module.lstrip("/")
    for _ in range(8):
        if path.is_symlink():
            target = Path(path.readlink())
            path = target if target.is_absolute() else path.parent / target
            # Absolute guest paths must stay inside the rootfs.
            if str(path).startswith("/") and rootfs not in path.parents and path != rootfs:
                path = rootfs / str(path).lstrip("/")
            continue
        break
    if not path.is_file():
        return None
    with path.open("rb") as f:
        return elf_build_id(f.read(256 * 1024))


def installed_versions(rootfs: Path):
    """{package: version} from lib/apk/db/installed."""
    db = rootfs / "lib/apk/db/installed"
    versions = {}
    if not db.is_file():
        return versions
    name = None
    for line in db.read_text(errors="replace").splitlines():
        if line.startswith("P:"):
            name = line[2:]
        elif line.startswith("V:") and name:
            versions[name] = line[2:]
            name = None
    return versions


ENTRY_RE = re.compile(
    r'(?P<head>AOJITImage\(\s*\n\s*name: "(?P<name>[^"]+)",\s*\n'
    r'\s*module: "(?P<module>[^"]+)",.*?'
    r'build: AOJITBuild\(file: "(?P<file>[^"]+)", buildId: ")'
    r'(?P<build_id>[0-9a-f]+)'
    r'(?P<mid>", package: ")'
    r'(?P<package>[^"]+)'
    r'(?P<tail>".*?apkSpec: )'
    r'(?P<spec>nil|"(?:[^"]+)")',
    re.S,
)


def sync(rootfs: Path, swift_path: Path, dry_run=False):
    text = swift_path.read_text()
    versions = installed_versions(rootfs)
    report = []

    def repl(m):
        name, module = m.group("name"), m.group("module")
        pkg_name = m.group("package").rsplit(" ", 1)[0]
        build_id = module_build_id(rootfs, module)
        version = versions.get(pkg_name)
        if not build_id or not version:
            report.append(f"SKIP {name}: build_id={build_id} pkg {pkg_name}={version}")
            return m.group(0)
        spec = m.group("spec")
        if spec != "nil" or name in ENABLE_APK_SPEC:
            spec = f'"{pkg_name}={version}"'
        report.append(f"OK   {name}: {pkg_name} {version} buildId {build_id[:12]}…")
        return (m.group("head") + build_id + m.group("mid")
                + f"{pkg_name} {version}" + m.group("tail") + spec)

    new_text = ENTRY_RE.sub(repl, text)
    if not dry_run and new_text != text:
        swift_path.write_text(new_text)
    return report


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if a != "--dry-run"]
    if len(args) != 2:
        sys.exit(__doc__)
    for line in sync(Path(args[0]), Path(args[1]), "--dry-run" in sys.argv):
        print(line)
