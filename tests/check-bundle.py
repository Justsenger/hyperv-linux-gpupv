"""Check the complete Release archive before supplying it to a Hyper-V host."""
import argparse
import hashlib
import io
import json
import tarfile
from pathlib import Path, PurePosixPath
from zipfile import ZipFile
import sys

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from release.bundle import MODULES_ARCHIVE, XZ_MAGIC, check_elf, has_debug_sections


def verify(path, arch):
    with ZipFile(path) as z:
        if z.testzip() or len(set(z.namelist())) != len(z.infolist()):
            raise ValueError("Archive CRC error or duplicate path")
        for name in z.namelist():
            p = PurePosixPath(name)
            if p.is_absolute() or ".." in p.parts or "\\" in name or ":" in name or p.parts[0] in ("drivers", "device.json"):
                raise ValueError("Invalid bundle member: " + name)
        meta = json.loads(z.read("manifest.json"))
        schema = meta.get("schemaVersion")
        if schema not in (1, 2) or meta.get("arch") != arch:
            raise ValueError("Manifest architecture/schema mismatch")

        def check_member(name, sha, types):
            data = z.read(name)
            check_elf(data, arch, types)
            if hashlib.sha256(data).hexdigest() != sha:
                raise ValueError("Hash mismatch for " + name)

        names = {"libdxcore.so", "libd3d12.so", "libd3d12core.so"}
        pinned = json.loads((Path(__file__).resolve().parents[1] / "host/wsl-runtime.json").read_text())
        expected = {r["name"]: r["sha256"] for r in pinned["files"] if r["arch"] == arch}
        if set(meta["libraries"]) != names or meta["libraries"] != expected:
            raise ValueError("Unrecognized DirectX runtime")
        for name, sha in expected.items():
            check_member("lib/" + name, sha, (3,))
        check_member("guest/d3d12-compute", meta["probeSha256"], (2, 3))

        entries = json.loads(z.read("prebuilt/index.json"))
        if not entries or entries != meta["kernels"]:
            raise ValueError("Kernel index mismatch")

        modules = {}
        for e in entries:
            release = e["release"]
            if (release in modules or e["arch"] != arch or e["name"] != "dxgkrnl" or
                    e["vermagic"].split()[0] != release or len(e.get("sha256", "")) != 64):
                raise ValueError("Invalid module entry")
            modules[release] = e["sha256"]

        allowed_binaries = {"lib/" + name for name in expected} | {"guest/d3d12-compute"}
        if schema == 1:
            for release, sha in modules.items():
                member_name = f"prebuilt/{arch}/{release}/dxgkrnl.ko"
                check_member(member_name, sha, (1,))
                allowed_binaries.add(member_name)
        else:
            if meta.get("modulesArchive") != MODULES_ARCHIVE:
                raise ValueError("Unexpected modulesArchive path")
            xz_bytes = z.read(MODULES_ARCHIVE)
            if not xz_bytes.startswith(XZ_MAGIC):
                raise ValueError("Invalid XZ header on modules archive")
            if hashlib.sha256(xz_bytes).hexdigest() != meta.get("modulesSha256"):
                raise ValueError("Modules archive checksum mismatch")
            seen_tar = set()
            with tarfile.open(fileobj=io.BytesIO(xz_bytes), mode="r:xz") as tf:
                for ti in tf.getmembers():
                    tp = PurePosixPath(ti.name)
                    if (not ti.isfile() or ti.issym() or ti.islnk() or
                            tp.is_absolute() or ".." in tp.parts or "\\" in ti.name or ":" in ti.name):
                        raise ValueError("Unsafe tar entry in modules archive: " + ti.name)
                    if ti.name in seen_tar:
                        raise ValueError("Duplicate tar entry in modules archive: " + ti.name)
                    seen_tar.add(ti.name)
                    if len(tp.parts) != 3 or tp.parts[0] != arch or tp.parts[2] != "dxgkrnl.ko":
                        raise ValueError("Unexpected tar member layout: " + ti.name)
                    rel_ver = tp.parts[1]
                    if rel_ver not in modules:
                        raise ValueError("Unindexed kernel module in tar archive: " + rel_ver)
                    ko_bytes = tf.extractfile(ti).read()
                    check_elf(ko_bytes, arch, (1,))
                    if has_debug_sections(ko_bytes):
                        raise ValueError("Unstripped DWARF debug section in module: " + ti.name)
                    if hashlib.sha256(ko_bytes).hexdigest() != modules[rel_ver]:
                        raise ValueError("Tar module checksum mismatch: " + ti.name)
            expected_tar = {f"{arch}/{rel}/dxgkrnl.ko" for rel in modules}
            if seen_tar != expected_tar:
                raise ValueError("Tar module inventory differs from index.json")

        for name in z.namelist():
            if name not in allowed_binaries and name != MODULES_ARCHIVE:
                with z.open(name) as member:
                    if member.read(4).startswith((b"\x7fELF", b"MZ")):
                        raise ValueError("Unexpected executable: " + name)
        for n in ("setup", "guest/setup", "guest/gpupv-guest", "guest/sign-module.py", "kernel/build", "kernel/dkms.conf"):
            z.getinfo(n)
        return sorted(modules)


if __name__ == "__main__":
    p = argparse.ArgumentParser()
    p.add_argument("archive", type=Path)
    p.add_argument("arch", choices=("x86_64", "aarch64"))
    args = p.parse_args()
    print(args.arch, verify(args.archive, args.arch))
