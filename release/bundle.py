"""Assemble an architecture-specific compute bundle from audited CI output."""
import argparse
import hashlib
import io
import json
import lzma
import platform
import re
import shutil
import struct
import subprocess
import tarfile
import tempfile
import urllib.request
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZIP_STORED, ZipFile, ZipInfo

ROOT = Path(__file__).resolve().parents[1]
MACHINES = {"x86_64": 62, "aarch64": 183}
MODULES_ARCHIVE = "prebuilt/modules.tar.xz"
XZ_MAGIC = b"\xfd7zXZ\x00"


def digest(data):
    return hashlib.sha256(data).hexdigest()


def check_elf(data, arch, types):
    if (data[:6] != b"\x7fELF\x02\x01" or len(data) < 64 or
            int.from_bytes(data[16:18], "little") not in types or
            int.from_bytes(data[18:20], "little") != MACHINES[arch]):
        raise ValueError("Unexpected ELF for " + arch)


def has_debug_sections(data):
    if len(data) < 64:
        return False
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)
    if e_shnum == 0 or e_shoff == 0 or e_shentsize < 64:
        return False
    if e_shoff + e_shentsize * e_shnum > len(data) or e_shstrndx >= e_shnum:
        raise ValueError("Corrupt ELF section table")
    str_hdr = struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + e_shstrndx * e_shentsize)
    str_off, str_sz = str_hdr[4], str_hdr[5]
    if str_off + str_sz > len(data):
        raise ValueError("Corrupt ELF section string table")
    strtab = data[str_off:str_off + str_sz]
    for idx in range(e_shnum):
        name_off = struct.unpack_from("<I", data, e_shoff + idx * e_shentsize)[0]
        end = strtab.find(b"\x00", name_off)
        if end > name_off:
            sec_name = strtab[name_off:end].decode("ascii", "ignore")
            if sec_name.startswith((".debug_", ".zdebug_")):
                return True
    return False


def strip_kernel_module(data, arch, expected_meta):
    e_shnum = struct.unpack_from("<H", data, 60)[0]
    if e_shnum == 0:
        # Synthetic header-only unit test fixture without section headers.
        return data
    strip_tool = shutil.which("llvm-strip")
    if not strip_tool and platform.machine() == arch:
        strip_tool = shutil.which("strip")
    if not strip_tool:
        raise RuntimeError(f"Missing strip / llvm-strip required to strip {arch} kernel modules")

    with tempfile.TemporaryDirectory() as tmp:
        ko_path = Path(tmp) / "dxgkrnl.ko"
        ko_path.write_bytes(data)
        subprocess.run([strip_tool, "--strip-debug", str(ko_path)], check=True)
        stripped = ko_path.read_bytes()
        check_elf(stripped, arch, (1,))
        if has_debug_sections(stripped):
            raise ValueError("DWARF debug sections remained after strip --strip-debug")
        modinfo_bin = shutil.which("modinfo")
        if modinfo_bin:
            for field in ("name", "vermagic", "srcversion"):
                actual = subprocess.check_output(
                    [modinfo_bin, "-F", field, str(ko_path)],
                    text=True,
                ).strip()
                if actual != expected_meta[field]:
                    raise ValueError(f"Stripped module metadata mismatch on {field}: {actual} != {expected_meta[field]}")
        return stripped


def pack_solid_modules_xz(arch, ordered_releases, stripped_blobs):
    tar_buf = io.BytesIO()
    with tarfile.open(fileobj=tar_buf, mode="w", format=tarfile.USTAR_FORMAT) as tf:
        for release in ordered_releases:
            payload = stripped_blobs[release]
            info = tarfile.TarInfo(name=f"{arch}/{release}/dxgkrnl.ko")
            info.size = len(payload)
            info.mode = 0o644
            info.uid = 0
            info.gid = 0
            info.uname = ""
            info.gname = ""
            info.mtime = 0
            tf.addfile(info, io.BytesIO(payload))
    xz_bytes = lzma.compress(
        tar_buf.getvalue(),
        format=lzma.FORMAT_XZ,
        check=lzma.CHECK_SHA256,
        filters=[{"id": lzma.FILTER_LZMA2, "preset": 9, "dict_size": 32 * 1024 * 1024}],
    )
    if not xz_bytes.startswith(XZ_MAGIC):
        raise ValueError("Invalid XZ stream header")
    return xz_bytes


def write_zip_member(archive, arcname, data, executable=False, stored=False):
    info = ZipInfo(arcname)
    info.create_system = 3
    info.external_attr = (0o100755 if executable else 0o100644) << 16
    if stored:
        archive.writestr(info, data, compress_type=ZIP_STORED)
    else:
        archive.writestr(info, data, compress_type=ZIP_DEFLATED, compresslevel=9)


def build(arch, version, pool, probe, output, cache=None):
    if not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", version):
        raise ValueError("Invalid version")
    inventory = json.loads((ROOT / "host/wsl-runtime.json").read_text())
    meta = {
        "schemaVersion": 2,
        "arch": arch,
        "version": version,
        "libraries": {},
        "probeSha256": "",
        "modulesArchive": MODULES_ARCHIVE,
        "modulesSha256": "",
        "kernels": [],
    }
    name = f"linuxpv-bundle-{arch}-{version}.zip"
    output.mkdir(exist_ok=True, parents=True)
    with tempfile.TemporaryDirectory(dir=output) as temp:
        stage = Path(temp) / name
        with ZipFile(stage, "w") as z:
            for folder in ("kernel", "guest"):
                for path in sorted((ROOT / folder).rglob("*")):
                    if path.is_file() and "__pycache__" not in path.parts:
                        raw = path.read_bytes()
                        if raw[:4].startswith((b"\x7fELF", b"MZ")) or path.name == "d3d12-compute":
                            raise ValueError("Unexpected binary in source tree: " + str(path))
                        rel = path.relative_to(ROOT).as_posix()
                        write_zip_member(z, rel, raw, executable=raw.startswith(b"#!"))
            write_zip_member(z, "LICENSE", (ROOT / "LICENSE").read_bytes())
            setup_bytes = (ROOT / "setup").read_bytes()
            write_zip_member(z, "setup", setup_bytes, executable=True)

            for row in inventory["files"]:
                if row["arch"] != arch:
                    continue
                if cache:
                    data = (cache / row["name"]).read_bytes()
                else:
                    url = "https://raw.githubusercontent.com/SherryPlatform/Microsoft.DirectX.Linux.Binaries/{}/{}".format(
                        inventory["commit"], row["path"]
                    )
                    with urllib.request.urlopen(url, timeout=120) as response:
                        data = response.read()
                check_elf(data, arch, (3,))
                if digest(data) != row["sha256"]:
                    raise ValueError("Runtime checksum mismatch: " + row["name"])
                write_zip_member(z, "lib/" + row["name"], data)
                meta["libraries"][row["name"]] = row["sha256"]
            if set(meta["libraries"]) != {"libdxcore.so", "libd3d12.so", "libd3d12core.so"}:
                raise ValueError("Incomplete runtime manifest")

            probe_data = probe.read_bytes()
            check_elf(probe_data, arch, (2, 3))
            write_zip_member(z, "guest/d3d12-compute", probe_data, executable=True)
            meta["probeSha256"] = digest(probe_data)

            modules = {}
            raw_hashes = {}
            stripped_blobs = {}
            for path in sorted(pool.rglob("module.json")):
                entry = json.loads(path.read_text())
                if entry["arch"] != arch:
                    raise ValueError("Mixed architecture pool")
                release = entry["release"]
                if (not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+-]*", release) or
                        entry["vermagic"].split()[0] != release or entry["name"] != "dxgkrnl"):
                    raise ValueError("Invalid module metadata")
                raw_ko = (path.parent / "dxgkrnl.ko").read_bytes()
                check_elf(raw_ko, arch, (1,))
                if digest(raw_ko) != entry["sha256"]:
                    raise ValueError("Module checksum mismatch")
                if release in modules:
                    prior = modules[release]
                    if (raw_hashes[release] != entry["sha256"] or
                            prior["srcversion"] != entry["srcversion"] or
                            prior["vermagic"] != entry["vermagic"]):
                        raise ValueError("Module collision for " + release)
                    prior["targets"].append(entry["target"])
                    continue
                stripped_ko = strip_kernel_module(raw_ko, arch, entry)
                raw_hashes[release] = entry["sha256"]
                entry["sha256"] = digest(stripped_ko)
                entry["targets"] = [entry.pop("target")]
                modules[release] = entry
                stripped_blobs[release] = stripped_ko

            if not modules:
                raise ValueError("Empty prebuilt pool")

            ordered_releases = sorted(modules)
            xz_pack = pack_solid_modules_xz(arch, ordered_releases, stripped_blobs)
            meta["modulesSha256"] = digest(xz_pack)
            meta["kernels"] = [modules[k] for k in ordered_releases]

            write_zip_member(z, MODULES_ARCHIVE, xz_pack, stored=True)
            write_zip_member(z, "prebuilt/index.json", (json.dumps(meta["kernels"], indent=2) + "\n").encode("utf-8"))
            write_zip_member(z, "manifest.json", (json.dumps(meta, indent=2) + "\n").encode("utf-8"))

        with ZipFile(stage) as archive:
            if archive.testzip():
                raise ValueError("Bundle CRC failure")
        stage.replace(output / name)
    return output / name


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--arch", required=True, choices=MACHINES)
    parser.add_argument("--version", required=True)
    parser.add_argument("--pool", type=Path, required=True)
    parser.add_argument("--probe", type=Path, required=True)
    parser.add_argument("--output-dir", type=Path, default=ROOT / "dist")
    parser.add_argument("--runtime-dir", type=Path)
    args = parser.parse_args()
    print(build(args.arch, args.version, args.pool, args.probe, args.output_dir, args.runtime_dir))


if __name__ == "__main__":
    main()
