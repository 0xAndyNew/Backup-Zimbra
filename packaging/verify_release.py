#!/usr/bin/env python3
"""Verify locally built Backup-Zimbra packages without installing/extracting them.

This is a release consistency check, not a signature or native installer check.
"""

import argparse
import gzip
import hashlib
import io
from pathlib import Path
import re
import struct
import sys
import tarfile


ROOT = Path(__file__).resolve().parents[1]
SCRIPTS = {"preinst": "preinstall.sh", "prerm": "preremove.sh", "postrm": "postremove.sh"}


def require(condition, message):
    if not condition:
        raise ValueError(message)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def expected_release(root):
    files = {"/usr/bin/zimbra-backup": ("bin/zimbra-backup", 0o755),
             "/etc/logrotate.d/zimbra-backup": ("packaging/zimbra-backup.logrotate", 0o644)}
    files.update({"/usr/libexec/zimbra-backup/" + p.name: ("lib/" + p.name, 0o644)
                  for p in sorted((root / "lib").glob("*.sh"))})

    def read_source(name):
        data = (root / name).read_bytes()
        require(all(b in (9, 10) or 32 <= b <= 126 for b in data), "Source is not ASCII/LF: " + name)
        return data

    payload = {name: (0o100000 | mode, "root", "root", read_source(src))
               for name, (src, mode) in files.items()}
    payload["/usr/libexec/zimbra-backup"] = (0o40755, "root", "root", b"")
    for suffix in ("", "/jobs", "/logs", "/run"):
        payload["/var/lib/zimbra-backup" + suffix] = (0o40700, "zimbra", "zimbra", b"")
    scripts = {name: read_source("packaging/" + src) for name, src in SCRIPTS.items()}
    common = read_source("lib/common.sh").decode("ascii")
    version = re.search(r'^ZB_VERSION="([^"]+)"$', common, re.M)
    release = re.search(r'^ZB_PKG_RELEASE="([^"]+)"$', common, re.M)
    require(version is not None and release is not None, "Missing source version/release")
    return version.group(1), release.group(1), payload, scripts


def read_ar(data):
    require(data.startswith(b"!<arch>\n"), "Invalid DEB ar magic")
    pos, members = 8, {}
    while pos < len(data):
        header = data[pos:pos + 60]
        require(len(header) == 60 and header[-2:] == b"`\n", "Invalid ar header")
        name = header[:16].decode("ascii").strip().rstrip("/")
        size = int(header[48:58])
        pos += 60
        require(size >= 0 and pos + size + size % 2 <= len(data), "Truncated ar member")
        require(name not in members, "Duplicate ar member: " + name)
        members[name] = data[pos:pos + size]
        pos += size + size % 2
    return members


def tar_members(blob):
    members = {}
    with tarfile.open(fileobj=io.BytesIO(blob), mode="r:gz") as archive:
        for item in archive:
            name = item.name[2:] if item.name.startswith("./") else item.name
            name = "/" + name
            require(name not in members, "Duplicate tar member: " + name)
            require(item.isfile() or item.isdir(), "Unexpected tar member type: " + name)
            mode = (0o40000 if item.isdir() else 0o100000) | item.mode
            content = b"" if item.isdir() else archive.extractfile(item).read()
            members[name] = (mode, item.uname, item.gname, content)
    return members


def compare_members(actual, expected, label):
    require(set(actual) == set(expected), label + " file list differs from source")
    for name, value in expected.items():
        require(actual[name] == value, label + " content/metadata mismatch: " + name)


def verify_deb(data, version, release, payload, scripts):
    members = read_ar(data)
    require(set(members) == {"debian-binary", "control.tar.gz", "data.tar.gz"}, "Unexpected DEB members")
    require(members["debian-binary"] == b"2.0\n", "Invalid debian-binary version")
    expected = dict(payload)
    for name in ("/usr", "/usr/bin", "/usr/libexec", "/etc", "/etc/logrotate.d", "/var", "/var/lib"):
        expected[name] = (0o40755, "root", "root", b"")
    compare_members(tar_members(members["data.tar.gz"]), expected, "DEB payload")
    control = tar_members(members["control.tar.gz"])
    require(set(control) == {"/control", "/conffiles"} | {"/" + name for name in scripts}, "Unexpected DEB control members")
    fields = control["/control"][3].decode("utf-8").splitlines()
    for field in ("Package: zimbra-backup", "Version: " + version + "-" + release, "Architecture: all"):
        require(field in fields, "DEB missing metadata: " + field)
    require(control["/conffiles"] == (0o100644, "root", "root", b"/etc/logrotate.d/zimbra-backup\n"), "DEB conffiles mismatch")
    for name, content in scripts.items():
        require(control["/" + name] == (0o100755, "root", "root", content), "DEB maintainer script mismatch: " + name)


def rpm_header(data, pos):
    require(data[pos:pos + 8] == b"\x8e\xad\xe8\x01\x00\x00\x00\x00", "Invalid RPM header")
    count, size = struct.unpack_from(">II", data, pos + 8)
    pos += 16
    start, end = pos + count * 16, pos + count * 16 + size
    require(end <= len(data), "Truncated RPM header")
    tags = {}
    for item in range(pos, start, 16):
        tag, kind, offset, total = struct.unpack_from(">IIII", data, item)
        require(tag not in tags and offset < size, "Invalid RPM tag index")
        value = data[start + offset:end]
        if kind in (6, 8, 9):
            parts = value.split(b"\0", total)
            require(len(parts) == total + 1, "Truncated RPM string tag")
            tags[tag] = parts[:total]
        elif kind in (3, 4):
            fmt = ">" + str(total) + ("H" if kind == 3 else "I")
            tags[tag] = list(struct.unpack_from(fmt, value))
        elif kind == 7:
            require(total <= len(value), "Truncated RPM binary tag")
            tags[tag] = value[:total]
        else:
            raise ValueError("Unsupported RPM tag type: " + str(kind))
    return end, tags


def read_cpio(data):
    pos, members = 0, {}
    while True:
        require(len(data) - pos >= 110 and data[pos:pos + 6] == b"070701", "Invalid CPIO header")
        vals = [int(data[pos + 6 + 8 * i:pos + 14 + 8 * i], 16) for i in range(13)]
        mode, uid, gid, size, namesize = vals[1], vals[2], vals[3], vals[6], vals[11]
        pos += 110
        require(namesize > 1 and pos + namesize <= len(data) and data[pos + namesize - 1] == 0, "Invalid CPIO name")
        name = data[pos:pos + namesize - 1].decode("utf-8")
        pos = (pos + namesize + 3) & ~3
        require(pos + size <= len(data), "Truncated CPIO payload")
        content = data[pos:pos + size]
        pos = (pos + size + 3) & ~3
        if name == "TRAILER!!!":
            require(size == 0 and not any(data[pos:]), "Unexpected bytes after CPIO trailer")
            return members
        require(name.startswith("./") and "\0" not in name, "Invalid CPIO path")
        name = name[1:]
        require(name not in members, "Duplicate CPIO member: " + name)
        require(mode & 0o170000 in (0o100000, 0o40000), "Unexpected CPIO member type: " + name)
        owners = {0: "root", 1000: "zimbra"}
        require(uid in owners and gid in owners, "Unexpected CPIO owner: " + name)
        members[name] = (mode, owners[uid], owners[gid], content)


def verify_rpm(data, version, release, payload, scripts):
    require(data.startswith(b"\xed\xab\xee\xdb"), "Invalid RPM lead")
    sig_end, sig = rpm_header(data, 96)
    main_start = (sig_end + 7) & ~7
    main_end, tags = rpm_header(data, main_start)
    compressed = data[main_end:]
    require(sig.get(273) == [sha256(data[main_start:main_end]).encode("ascii")], "RPM header SHA-256 mismatch")
    require(tags.get(5092) == [sha256(compressed).encode("ascii")], "RPM payload SHA-256 mismatch")
    for tag, value in ((1000, "zimbra-backup"), (1001, version), (1002, release), (1022, "noarch")):
        require(tags.get(tag) == [value.encode("ascii")], "RPM package metadata mismatch: " + str(tag))
    for tag, name in ((1023, "preinst"), (1025, "prerm"), (1026, "postrm")):
        require(tags.get(tag) == [scripts[name]], "RPM script mismatch: " + name)
    compare_members(read_cpio(gzip.decompress(compressed)), payload, "RPM payload")
    paths = [(tags[1118][i] + base).decode("utf-8") for i, base in zip(tags[1116], tags[1117])]
    require(len(paths) == len(payload) and set(paths) == set(payload), "RPM header file list mismatch")
    for tag in (1116, 1117, 1030, 1035, 1037, 1039, 1040):
        require(len(tags[tag]) == len(paths), "RPM header file array mismatch: " + str(tag))
    for i, path in enumerate(paths):
        mode, user, group, content = payload[path]
        digest = b"" if mode & 0o170000 == 0o40000 else sha256(content).encode("ascii")
        require((tags[1030][i], tags[1039][i], tags[1040][i], tags[1035][i]) ==
                (mode, user.encode("ascii"), group.encode("ascii"), digest), "RPM header file metadata mismatch: " + path)
        require(tags[1037][i] == (17 if path == "/etc/logrotate.d/zimbra-backup" else 0), "RPM config flags mismatch: " + path)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--deb", type=Path, required=True)
    parser.add_argument("--rpm", type=Path, required=True)
    args = parser.parse_args()
    try:
        expected = expected_release(ROOT)
        for path, verify in ((args.deb, verify_deb), (args.rpm, verify_rpm)):
            data = path.read_bytes()
            verify(data, *expected)
            print("[PASS] {}  {}".format(sha256(data), path.name))
    except (ValueError, OSError, EOFError, KeyError, IndexError, struct.error, tarfile.TarError) as exc:
        print("[FAIL] {}".format(exc), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
