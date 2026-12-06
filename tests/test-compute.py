"""Local release-contract, ELF dynamic/ABI inspection, and detached Linux module signature tests."""
import json
import os
from pathlib import Path
import runpy
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))
from release.bundle import build as build_bundle, check_elf

GUEST_MOD = runpy.run_path(str(ROOT / "guest/gpupv-guest"))


def fixture(kind, machine):
    return b"\x7fELF\x02\x01" + bytes(10) + struct.pack("<HH", kind, machine) + bytes(60)


def build_dynamic_elf(
    kind=3,
    machine=62,
    soname=None,
    needed=(),
    verneeds=None,
    verdefs=(),
    with_interp=False,
    tag_byte=1,
):
    verneeds = verneeds or {}
    strtab = bytearray(b"\x00")

    def add_str(s):
        idx = len(strtab)
        strtab.extend(s.encode("utf-8") + b"\x00")
        return idx

    soname_idx = add_str(soname) if soname else None
    needed_idxs = [add_str(n) for n in needed]

    vn_blob = bytearray()
    if verneeds:
        items = list(verneeds.items())
        for i, (lib_name, vers) in enumerate(items):
            vers = list(vers)
            lib_idx = add_str(lib_name)
            aux_bytes = bytearray()
            for j, vname in enumerate(vers):
                v_idx = add_str(vname)
                next_aux = 16 if j + 1 < len(vers) else 0
                aux_bytes.extend(struct.pack("<IHHII", 0, 0, 2, v_idx, next_aux))
            next_vn = (16 + len(aux_bytes)) if i + 1 < len(items) else 0
            vn_blob.extend(struct.pack("<HHIII", 1, len(vers), lib_idx, 16, next_vn))
            vn_blob.extend(aux_bytes)

    vd_blob = bytearray()
    if verdefs:
        all_defs = [(True, "BASE")] + [(False, v) for v in verdefs]
        for i, (is_base, vname) in enumerate(all_defs):
            v_idx = add_str(vname)
            flags = 1 if is_base else 0
            next_vd = 28 if i + 1 < len(all_defs) else 0
            vd_blob.extend(struct.pack("<HHHHIII", 1, flags, i + 1, 1, 0, 20, next_vd))
            vd_blob.extend(struct.pack("<II", v_idx, 0))

    base_vaddr = 0x1000
    str_off = 512
    vn_off = str_off + len(strtab)
    vd_off = vn_off + len(vn_blob)
    dyn_off = vd_off + len(vd_blob)

    dyn = bytearray()
    if soname_idx is not None:
        dyn.extend(struct.pack("<qQ", 14, soname_idx))
    for n_idx in needed_idxs:
        dyn.extend(struct.pack("<qQ", 1, n_idx))
    dyn.extend(struct.pack("<qQ", 5, base_vaddr + str_off))
    dyn.extend(struct.pack("<qQ", 10, len(strtab)))
    if vn_blob:
        dyn.extend(struct.pack("<qQ", 0x6FFFFFFE, base_vaddr + vn_off))
        dyn.extend(struct.pack("<qQ", 0x6FFFFFFF, len(verneeds)))
    if vd_blob:
        dyn.extend(struct.pack("<qQ", 0x6FFFFFFC, base_vaddr + vd_off))
        dyn.extend(struct.pack("<qQ", 0x6FFFFFFD, len(verdefs) + 1))
    dyn.extend(struct.pack("<qQ", 0, 0))

    total_len = dyn_off + len(dyn) + 16
    buf = bytearray(total_len)
    buf[-1] = tag_byte
    buf[0:8] = b"\x7fELF\x02\x01\x01\x00"
    struct.pack_into("<HHI", buf, 16, kind, machine, 1)
    struct.pack_into("<Q", buf, 32, 64)
    ph_count = 3 if with_interp else 2
    struct.pack_into("<HHH", buf, 52, 64, 56, ph_count)

    def put_phdr(idx, p_type, p_off, p_sz):
        vaddr = base_vaddr + p_off
        struct.pack_into(
            "<IIQQQQQQ", buf, 64 + idx * 56,
            p_type, 5, p_off, vaddr, vaddr, p_sz, p_sz, 0x1000
        )

    put_phdr(0, 1, 0, total_len)
    put_phdr(1, 2, dyn_off, len(dyn))
    if with_interp:
        interp = b"/lib64/ld-linux-x86-64.so.2\x00"
        buf[400:400 + len(interp)] = interp
        put_phdr(2, 3, 400, len(interp))

    buf[str_off:str_off + len(strtab)] = strtab
    buf[vn_off:vn_off + len(vn_blob)] = vn_blob
    buf[vd_off:vd_off + len(vd_blob)] = vd_blob
    buf[dyn_off:dyn_off + len(dyn)] = dyn
    return bytes(buf)


def can_symlink(tmp_dir):
    probe_target = Path(tmp_dir) / "sym_target"
    probe_link = Path(tmp_dir) / "sym_link"
    probe_target.write_bytes(b"1")
    try:
        probe_link.symlink_to("sym_target")
        probe_link.unlink()
        return True
    except OSError:
        return False
    finally:
        probe_target.unlink(missing_ok=True)


class Contract(unittest.TestCase):
    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux guest CLI")
    def test_prebuilt_symbol_versions(self):
        check = GUEST_MOD["prebuilt_abi_mismatch"]
        with tempfile.TemporaryDirectory() as tmp:
            stock = Path(tmp) / "pci-hyperv.ko"
            stock.touch()

            def command(args, **kwargs):
                if args[0] == "modinfo":
                    return subprocess.CompletedProcess(args, 0, str(stock))
                crc = "0x28615977" if args[-1] == str(stock) else "0xa0f12abe"
                return subprocess.CompletedProcess(args, 0, crc + "\tmodule_layout\n")

            with patch("shutil.which", return_value="/sbin/modprobe"), patch("subprocess.run", side_effect=command):
                self.assertIsNone(check(stock))
                self.assertIn("module_layout", check(Path(tmp) / "same-release.ko"))

    def test_adapter_identity(self):
        verify = GUEST_MOD["verify_adapter_ids"]
        adreno = {"device": r"ACPI\VEN_QCOM&DEV_0636&SUBSYS_MSWW8280&REV_1823\0"}
        intel = {"device": r"PCI\VEN_8086&DEV_9A49&SUBSYS_12345678\0"}
        arm = "Adapter 4d4f4351:36333630 hardware=1\n"
        pci = "Adapter 8086:9a49 hardware=1\n"
        verify([adreno, intel], pci + arm + "Adapter 1414:008c hardware=0\n")
        verify([adreno, adreno], arm + arm)
        for cards, output in (([adreno], pci), ([adreno], arm + pci),
                              ([adreno, adreno], arm), ([{"device": "unknown"}], arm)):
            with self.assertRaises(RuntimeError):
                verify(cards, output)

    def test_elf_dynamic_and_verneed(self):
        inspect_elf = GUEST_MOD["inspect_elf"]
        synth = GUEST_MOD["synthesize_driver_links"]
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            igc = d / "libigc.so"
            igc.write_bytes(build_dynamic_elf(
                kind=3, machine=62, soname="libigc.so",
                needed=["libm.so.6", "libstdc++.so.6"],
                verneeds={"libm.so.6": ["GLIBC_2.29"], "libstdc++.so.6": ["GLIBCXX_3.4.26"]},
            ))
            meta = inspect_elf(igc)
            self.assertTrue(meta["supported"])
            self.assertFalse(meta["is_executable"])
            self.assertEqual(meta["soname"], "libigc.so")
            self.assertEqual(meta["verneeds"]["libm.so.6"], {"GLIBC_2.29"})
            self.assertEqual(meta["verneeds"]["libstdc++.so.6"], {"GLIBCXX_3.4.26"})

            smi = d / "nvidia-smi"
            smi.write_bytes(build_dynamic_elf(kind=2, machine=62, needed=["libc.so.6"], with_interp=True))
            self.assertTrue(inspect_elf(smi)["is_executable"])

            drivers = d / "drivers"
            qpkg = drivers / "qcdx8380.inf_arm64_abc"
            qpkg.mkdir(parents=True)
            (qpkg / "qcgpuarm64compilercore.so").write_bytes(
                build_dynamic_elf(kind=3, machine=183, soname="liba4xcompiler.so", needed=["libc.so.6"])
            )
            (qpkg / "libQnnHtpV81Skel.so").write_bytes(fixture(3, 164))
            links, _ = synth(drivers, "aarch64")
            self.assertEqual(links["liba4xcompiler.so"], "../drivers/qcdx8380.inf_arm64_abc/qcgpuarm64compilercore.so")
            self.assertNotIn("libQnnHtpV81Skel.so", links)

    def test_audit_elf_abi_and_links(self):
        audit_elf_abi = GUEST_MOD["audit_elf_abi"]
        materialize = GUEST_MOD["materialize_driver_links"]
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            lib_dir = root / "lib"
            drv_dir = root / "drivers/iigd_dch.inf_amd64_test"
            lib_dir.mkdir(parents=True)
            drv_dir.mkdir(parents=True)

            for core_name in ("libdxcore.so", "libd3d12.so", "libd3d12core.so"):
                (lib_dir / core_name).write_bytes(
                    build_dynamic_elf(kind=3, machine=62, soname=core_name, needed=["libc.so.6"],
                                      verneeds={"libc.so.6": ["GLIBC_2.28"]})
                )
            (drv_dir / "libigc.so").write_bytes(
                build_dynamic_elf(kind=3, machine=62, soname="libigc.so",
                                  needed=["libm.so.6"], verneeds={"libm.so.6": ["GLIBC_2.29"]})
            )
            mock_libc = root / "mock_libc.so.6"
            mock_libm = root / "mock_libm.so.6"
            mock_libc.write_bytes(build_dynamic_elf(kind=3, machine=62, soname="libc.so.6", verdefs=["GLIBC_2.28"]))
            mock_libm.write_bytes(build_dynamic_elf(kind=3, machine=62, soname="libm.so.6", verdefs=["GLIBC_2.28"]))

            device = {
                "schemaVersion": 1,
                "arch": "x86_64",
                "adapters": [{"name": "Iris Xe", "device": r"PCI\VEN_8086&DEV_9A49\0", "package": "iigd_dch.inf_amd64_test"}],
                "links": {"libigc.so": "../drivers/iigd_dch.inf_amd64_test/libigc.so"},
            }
            with patch.dict(audit_elf_abi.__globals__, {"discover_guest_system_libs": lambda _a: {"libc.so.6": mock_libc, "libm.so.6": mock_libm}}):
                errors, notices = audit_elf_abi(root, device, "x86_64")
                self.assertEqual(errors, [])
                self.assertEqual(len(notices), 1)
                self.assertIn("GLIBC_2.29", notices[0])

            # Missing vendor-to-vendor DT_NEEDED must produce a hard error
            (drv_dir / "libigd12umd64.so").write_bytes(
                build_dynamic_elf(kind=3, machine=62, soname="libigd12umd64.so", needed=["libmissing_vendor.so.1"])
            )
            with patch.dict(audit_elf_abi.__globals__, {"discover_guest_system_libs": lambda _a: {"libc.so.6": mock_libc, "libm.so.6": mock_libm}}):
                errors2, _ = audit_elf_abi(root, device, "x86_64")
                self.assertTrue(any("libmissing_vendor.so.1" in e for e in errors2))
            (drv_dir / "libigd12umd64.so").unlink()

            # Path traversal in device.json links must always be rejected
            bad_device = dict(device, links={"evil.so": "../../etc/passwd"})
            with self.assertRaises(RuntimeError):
                GUEST_MOD["validate_and_resolve_link"](root, "evil.so", bad_device["links"]["evil.so"], "x86_64")

            if can_symlink(root):
                materialize(root, device, "x86_64")
                self.assertTrue((lib_dir / "libigc.so").is_symlink())
                self.assertEqual(os.readlink(lib_dir / "libigc.so"), "../drivers/iigd_dch.inf_amd64_test/libigc.so")

    def test_schema_v2_solid_bundle_and_guest_unpack(self):
        verify_bundle = runpy.run_path(str(ROOT / "tests/check-bundle.py"))["verify"]
        extract_ko = GUEST_MOD["extract_prebuilt_module"]
        pinned = json.loads((ROOT / "host/wsl-runtime.json").read_text())

        with tempfile.TemporaryDirectory() as td:
            d = Path(td)
            pool = d / "pool"
            rt_cache = d / "rt"
            out_dir = d / "out"
            rt_cache.mkdir()
            fake_libs = {}
            for name in ("libdxcore.so", "libd3d12.so", "libd3d12core.so"):
                blob = build_dynamic_elf(kind=3, machine=62, soname=name, needed=["libc.so.6"])
                (rt_cache / name).write_bytes(blob)
                fake_libs[name] = __import__("hashlib").sha256(blob).hexdigest()

            probe_path = d / "probe"
            probe_path.write_bytes(build_dynamic_elf(kind=2, machine=62, needed=["libc.so.6"], with_interp=True))

            ko_rel = "6.8.0-45-generic"
            ko_dir = pool / ko_rel
            ko_dir.mkdir(parents=True)
            ko_bytes = fixture(1, 62) + b"ko-payload-bytes" * 64
            (ko_dir / "dxgkrnl.ko").write_bytes(ko_bytes)
            ko_sha = __import__("hashlib").sha256(ko_bytes).hexdigest()
            (ko_dir / "module.json").write_text(json.dumps({
                "arch": "x86_64",
                "target": "ubuntu-24.04",
                "release": ko_rel,
                "name": "dxgkrnl",
                "vermagic": f"{ko_rel} SMP preempt mod_unload ",
                "srcversion": "DEAD1234",
                "sha256": ko_sha,
            }))

            fake_inventory = json.dumps({
                "commit": pinned["commit"],
                "files": [
                    {"arch": "x86_64", "name": k, "path": k, "sha256": v}
                    for k, v in fake_libs.items()
                ],
            })
            orig_read_text = Path.read_text

            def patched_read_text(self_path, *a, **kw):
                if self_path.name == "wsl-runtime.json":
                    return fake_inventory
                return orig_read_text(self_path, *a, **kw)

            with patch.object(Path, "read_text", patched_read_text):
                bundle_zip = build_bundle("x86_64", "v0.3.0-test", pool, probe_path, out_dir, cache=rt_cache)
                verified_releases = verify_bundle(bundle_zip, "x86_64")
                self.assertEqual(verified_releases, [ko_rel])
                with self.assertRaises(ValueError):
                    verify_bundle(bundle_zip, "aarch64")

            unpacked = d / "iso_root"
            with __import__("zipfile").ZipFile(bundle_zip) as zf:
                zf.extractall(unpacked)
            meta = json.loads((unpacked / "manifest.json").read_text())
            self.assertEqual(meta["schemaVersion"], 2)
            self.assertEqual(meta["modulesArchive"], "prebuilt/modules.tar.xz")
            self.assertTrue((unpacked / "prebuilt/modules.tar.xz").is_file())
            self.assertFalse((unpacked / f"prebuilt/x86_64/{ko_rel}/dxgkrnl.ko").exists())

            extracted_path = extract_ko(unpacked, meta, ko_rel)
            self.assertEqual(extracted_path.read_bytes(), ko_bytes)

            # Corrupting modules.tar.xz must fail verification immediately
            bad_meta = dict(meta, modulesSha256="0" * 64)
            with self.assertRaises(RuntimeError):
                extract_ko(unpacked, bad_meta, ko_rel)

            # Source archive must omit historical artifacts/reports bloat
            src_out = d / "src_out"
            subprocess.run([sys.executable, str(ROOT / "build.py"), "--output-dir", str(src_out)], check=True)
            src_zip = src_out / "hyperv-linux-gpupv-source.zip"
            with __import__("zipfile").ZipFile(src_zip) as sz:
                self.assertFalse(any(n.startswith("artifacts/reports/") for n in sz.namelist()))
            self.assertLess(src_zip.stat().st_size, 2 * 1024 * 1024)

    def test_native_matrix(self):
        plan = json.loads(subprocess.check_output([sys.executable, str(ROOT / "tests/container-matrix.py"), "--plan"]))
        for row in plan["include"]:
            self.assertEqual(row["runner"], {"x86_64": "ubuntu-24.04", "aarch64": "ubuntu-24.04-arm"}[row["arch"]])
        self.assertEqual([r for r in plan["include"] if row_target(r) == "archlinuxarm"], [])

    def test_architectures(self):
        for arch, machine in (("x86_64", 62), ("aarch64", 183)):
            for kind in (1, 2, 3):
                check_elf(fixture(kind, machine), arch, (kind,))
                with self.assertRaises(ValueError):
                    check_elf(fixture(kind, 245 - machine), arch, (kind,))

    @unittest.skipUnless(sys.platform.startswith("linux") or shutil.which("openssl"), "openssl CLI unavailable")
    def test_signed_module(self):
        with tempfile.TemporaryDirectory() as td:
            d = Path(td)

            def run(*args):
                return subprocess.run(list(map(str, args)), cwd=d, check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)

            run("openssl", "req", "-new", "-newkey", "rsa:2048", "-x509", "-nodes", "-subj", "/CN=fixture", "-keyout", "key", "-out", "cert.pem")
            run("openssl", "x509", "-in", "cert.pem", "-outform", "DER", "-out", "cert.der")
            original = b"test module bytes" * 50

            def verify(path):
                data = path.read_bytes()
                marker = b"~Module signature appended~\n"
                self.assertTrue(data.endswith(marker))
                trailer = data[-len(marker) - 12:-len(marker)]
                kind, alg, idtype, sl, kl, length = struct.unpack(">BBBBB3xI", trailer)
                self.assertEqual((kind, alg, idtype, sl, kl), (0, 0, 2, 0, 0))
                self.assertEqual(data[:-(len(marker) + 12 + length)], original)
                (d / "sig").write_bytes(data[len(original):len(original) + length])
                (d / "content").write_bytes(original)
                run("openssl", "cms", "-verify", "-binary", "-inform", "DER", "-in", "sig", "-content", "content", "-certfile", "cert.pem", "-noverify")

            (d / "module").write_bytes(original)
            run(sys.executable, ROOT / "guest/sign-module.py", "key", "cert.der", "module")
            verify(d / "module")
            signfile = next(iter(sorted(Path("/usr/src").glob("linux-*/scripts/sign-file"))), None)
            if signfile:
                (d / "reference").write_bytes(original)
                run(signfile, "sha256", "key", "cert.der", "reference")
                verify(d / "reference")


def row_target(row):
    return row["target"]


if __name__ == "__main__":
    unittest.main(verbosity=2)
