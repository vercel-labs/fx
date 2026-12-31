"""Unit and workflow tests for scripts/release_guard.py."""

from __future__ import annotations

import ast
import contextlib
import hashlib
import io
import json
import pathlib
import struct
import sys
import tarfile
import tempfile
import unittest
from unittest import mock

from scripts import release_guard as rg
from scripts.tests.workflow_text import WORKFLOWS, read_workflow, workflow_job

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
RELEASE_PATH = WORKFLOWS / "release.yml"
RELEASE_BUILD_PATH = WORKFLOWS / "_release-build.yml"
DRY_RUN_PATH = WORKFLOWS / "release-dry-run.yml"
SIGN_FROM_RUN_PATH = WORKFLOWS / "sign-macos-arm64-from-run.yml"

COMMIT = "a" * 40
VERSION = "0.0.22"


def make_elf64(machine: int, size: int = 1024, *, sections: tuple[str, ...] = (), strip_sections: bool = False) -> bytes:
    buf = bytearray(max(size, 256))
    buf[0:4] = b"\x7fELF"
    buf[4] = 2  # ELFCLASS64
    buf[5] = 1  # ELFDATA2LSB
    buf[6] = 1  # EV_CURRENT
    struct.pack_into("<HH", buf, 16, 2, machine)  # ET_EXEC, e_machine
    if strip_sections or not sections:
        struct.pack_into("<Q", buf, 40, 0)
        struct.pack_into("<HHH", buf, 58, 64, 0, 0)
        return bytes(buf)

    strtab = bytearray(b"\x00")
    offsets: list[int] = [0]
    for name in (*sections, ".shstrtab"):
        offsets.append(len(strtab))
        strtab.extend(name.encode("ascii") + b"\x00")
    strtab_off = len(buf)
    buf.extend(strtab)
    while len(buf) % 8:
        buf.append(0)
    shoff = len(buf)
    shnum = len(offsets)
    shstrndx = shnum - 1
    for idx, name_off in enumerate(offsets):
        hdr = bytearray(64)
        struct.pack_into("<I", hdr, 0, name_off)
        if idx == shstrndx:
            struct.pack_into("<QQ", hdr, 24, strtab_off, len(strtab))
        buf.extend(hdr)
    struct.pack_into("<Q", buf, 40, shoff)
    struct.pack_into("<HHH", buf, 58, 64, shnum, shstrndx)
    return bytes(buf)


def build_code_signature_superblob(
    *,
    superblob_magic: int = 0xFADE0CC0,
    cd_magic: int = 0xFADE0C02,
    cd_flags: int = 0x00010000,
    include_cd: bool = True,
    cms_magic: int = 0xFADE0B01,
    cms_len: int = 64,
    include_cms: bool = True,
) -> bytes:
    slots: list[tuple[int, bytes]] = []
    if include_cd:
        cd = bytearray(44)
        struct.pack_into(">IIII", cd, 0, cd_magic, len(cd), 0x20500, cd_flags)
        slots.append((0x00000000, bytes(cd)))
    if include_cms:
        if cms_len < 8:
            raise ValueError("cms_len must be >= 8")
        cms = bytearray(cms_len)
        struct.pack_into(">II", cms, 0, cms_magic, cms_len)
        if cms_len > 8:
            cms[8:] = b"\x30" * (cms_len - 8)
        slots.append((0x00010000, bytes(cms)))

    header_len = 12 + len(slots) * 8
    total_len = header_len + sum(len(blob) for _, blob in slots)
    out = bytearray(struct.pack(">III", superblob_magic, total_len, len(slots)))
    cur = header_len
    for slot_type, blob in slots:
        out.extend(struct.pack(">II", slot_type, cur))
        cur += len(blob)
    for _, blob in slots:
        out.extend(blob)
    return bytes(out)


def make_macho64(
    cputype: int,
    size: int = 1024,
    *,
    sections: tuple[str, ...] = (),
    signature: str = "none",
    code_sig: bytes | None = None,
    code_sig_dataoff: int | None = None,
    code_sig_datasize: int | None = None,
) -> bytes:
    if code_sig is None:
        if signature == "developer_id":
            code_sig = build_code_signature_superblob(cd_flags=0x00010000, cms_len=64)
        elif signature == "adhoc":
            code_sig = build_code_signature_superblob(cd_flags=0x00020002, cms_len=8)
        elif signature != "none":
            raise ValueError(f"unknown signature mode: {signature}")

    cmd = bytearray()
    ncmds = 0
    if sections:
        ncmds += 1
        cmdsize = 72 + 80 * len(sections)
        cmd.extend(struct.pack("<II", 0x19, cmdsize))  # LC_SEGMENT_64
        cmd.extend(b"__DATA".ljust(16, b"\x00"))
        cmd.extend(b"\x00" * 40)
        cmd.extend(struct.pack("<II", len(sections), 0))
        for sect in sections:
            cmd.extend(sect.encode("ascii").ljust(16, b"\x00"))
            cmd.extend(b"__DATA".ljust(16, b"\x00"))
            cmd.extend(b"\x00" * 48)

    sig_len = len(code_sig) if code_sig is not None else 0
    has_sig_cmd = code_sig is not None or code_sig_dataoff is not None or code_sig_datasize is not None
    min_cmds_size = len(cmd) + (16 if has_sig_cmd else 0)
    total = max(size, 32 + min_cmds_size + sig_len)
    if has_sig_cmd:
        ncmds += 1
        dataoff = (total - sig_len) if code_sig_dataoff is None else code_sig_dataoff
        datasize = sig_len if code_sig_datasize is None else code_sig_datasize
        cmd.extend(struct.pack("<IIII", 0x1D, 16, dataoff, datasize))  # LC_CODE_SIGNATURE

    buf = bytearray(total)
    struct.pack_into("<IIIIIIII", buf, 0, 0xFEEDFACF, cputype, 0, 2, ncmds, len(cmd), 0, 0)
    buf[32 : 32 + len(cmd)] = cmd
    if code_sig is not None:
        buf[total - sig_len : total] = code_sig
    return bytes(buf)


def make_binary(
    target: str,
    size: int = 4096,
    *,
    extra: bytes = b"",
    sections: tuple[str, ...] = (),
    strip_sections: bool = False,
    signature: str = "none",
) -> bytes:
    if target == "aarch64-linux":
        raw = bytearray(make_elf64(183, size, sections=sections, strip_sections=strip_sections))
    elif target == "x86_64-linux":
        raw = bytearray(make_elf64(62, size, sections=sections, strip_sections=strip_sections))
    elif target == "aarch64-macos":
        raw = bytearray(make_macho64(0x0100000C, size, sections=sections, signature=signature))
    elif target == "x86_64-macos":
        raw = bytearray(make_macho64(0x01000007, size, sections=sections, signature=signature))
    else:
        raise ValueError(target)
    if extra:
        if target in ("aarch64-macos", "x86_64-macos") and signature != "none":
            insert_at = 256
            raw[insert_at : insert_at + len(extra)] = extra
        else:
            raw[-len(extra) :] = extra
    return bytes(raw)


def write_tarball(
    path: pathlib.Path,
    fx_bytes: bytes,
    *,
    prefix: str = "",
    fx_mode: int = 0o755,
    extra_members: tuple[tuple[str, bytes], ...] = (),
    include_license: bool = True,
    sha_sep: str = "  ",
    upper_sha: bool = False,
) -> str:
    with tarfile.open(path, "w:gz") as tf:
        members: list[tuple[str, bytes, int]] = [(f"{prefix}fx", fx_bytes, fx_mode)]
        if include_license:
            members.append((f"{prefix}LICENSE", b"MIT\n", 0o644))
        members.append((f"{prefix}THIRD_PARTY_NOTICES.md", b"Notices\n", 0o644))
        for name, data in extra_members:
            members.append((name, data, 0o644))
        for name, data, mode in members:
            info = tarfile.TarInfo(name=name)
            info.size = len(data)
            info.mode = mode
            tf.addfile(info, io.BytesIO(data))
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    shown = digest.upper() if upper_sha else digest
    path.with_name(path.name + ".sha256").write_text(f"{shown}{sha_sep}{path.name}\n", encoding="utf-8")
    return digest


def stage_split_opt_release(
    root: pathlib.Path,
    *,
    summary_layout: str = "nested",
    linux_size: int = 4096,
    arm64_pre_size: int = 4096,
    arm64_sign_delta: int = 144,
    tar_prefix: str = "",
    sha_sep: str = "  ",
    upper_sha: bool = False,
) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path, str]:
    archives = root / "archives"
    manifests = root / "manifests"
    proofs = root / "proofs"
    archives.mkdir(parents=True, exist_ok=True)
    manifests.mkdir(parents=True, exist_ok=True)
    proofs.mkdir(parents=True, exist_ok=True)

    def summary_path_for(target: str) -> pathlib.Path:
        if summary_layout == "nested":
            path = manifests / target / "summary.json"
            path.parent.mkdir(parents=True, exist_ok=True)
            return path
        if summary_layout == "flat":
            return manifests / f"{target}.summary.json"
        if summary_layout == "prefixed":
            return manifests / f"fx-{target}.summary.json"
        raise ValueError(summary_layout)

    for target in ("aarch64-linux", "x86_64-linux"):
        fx = make_binary(target, linux_size, strip_sections=(target == "aarch64-linux"))
        summary_path_for(target).write_text(
            json.dumps(make_split_opt_summary(target=target, binary=fx)),
            encoding="utf-8",
        )
        write_tarball(
            archives / rg.TARGET_TO_ARCHIVE[target],
            fx,
            prefix=tar_prefix,
            sha_sep=sha_sep,
            upper_sha=upper_sha,
        )

    mac_pre = make_binary("aarch64-macos", arm64_pre_size, signature="adhoc")
    summary_path_for("aarch64-macos").write_text(
        json.dumps(make_split_opt_summary(target="aarch64-macos", binary=mac_pre)),
        encoding="utf-8",
    )
    mac_signed = make_binary("aarch64-macos", arm64_pre_size + arm64_sign_delta, signature="developer_id")
    mac_signed_path = root / "signed-arm64"
    mac_signed_path.write_bytes(mac_signed)
    mac_archive = archives / rg.TARGET_TO_ARCHIVE["aarch64-macos"]
    write_tarball(mac_archive, mac_signed, prefix=tar_prefix, sha_sep=sha_sep, upper_sha=upper_sha)
    rg.write_signing_proof(
        target="aarch64-macos",
        pre_sign_sha256=hashlib.sha256(mac_pre).hexdigest(),
        pre_sign_size=len(mac_pre),
        binary_path=mac_signed_path,
        archive_path=mac_archive,
        output_path=proofs / rg.TARGET_TO_PROOF["aarch64-macos"],
    )

    intel_pre = make_binary("x86_64-macos", 8192, signature="adhoc")
    intel_pre_sha = hashlib.sha256(intel_pre).hexdigest()
    intel_signed = make_binary("x86_64-macos", 8192 + 256, signature="developer_id")
    intel_signed_path = root / "signed-intel"
    intel_signed_path.write_bytes(intel_signed)
    intel_archive = archives / rg.TARGET_TO_ARCHIVE["x86_64-macos"]
    write_tarball(intel_archive, intel_signed, prefix=tar_prefix, sha_sep=sha_sep, upper_sha=upper_sha)
    rg.write_signing_proof(
        target="x86_64-macos",
        pre_sign_sha256=intel_pre_sha,
        pre_sign_size=len(intel_pre),
        binary_path=intel_signed_path,
        archive_path=intel_archive,
        output_path=proofs / rg.TARGET_TO_PROOF["x86_64-macos"],
    )
    return archives, manifests, proofs, intel_pre_sha


class ReleaseGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-release-guard-")
        self.root = pathlib.Path(self.tmp.name)

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_normalize_version_and_read_version_file(self) -> None:
        self.assertEqual(rg.normalize_version(f"v{VERSION}"), VERSION)
        self.assertEqual(rg.normalize_version(f"  {VERSION}\n"), VERSION)
        for bad in ("", "01.0.0", "1.2", "1.2.3-rc.1", "1.2.3+build", "v1.2.3.4"):
            with self.subTest(bad=bad):
                with self.assertRaisesRegex(rg.ReleaseGuardError, "strict SemVer"):
                    rg.normalize_version(bad)

        vfile = self.root / "version.zig"
        vfile.write_text(f'pub const version = "{VERSION}";\n', encoding="utf-8")
        self.assertEqual(rg.read_version_file(vfile), VERSION)

        vfile.write_text('pub const other = "1.0.0";\n', encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "strict SemVer"):
            rg.read_version_file(vfile)

        with self.assertRaisesRegex(rg.ReleaseGuardError, "could not read version file"):
            rg.read_version_file(self.root / "missing.zig")

    def test_good_release_passes_with_v_prefix_or_bare_semver(self) -> None:
        archives, manifests, proofs, intel_sha = stage_split_opt_release(self.root)
        for ver in (f"v{VERSION}", VERSION):
            with self.subTest(version=ver):
                res = rg.check_release(
                    archives_dir=archives,
                    manifests_dir=manifests,
                    proofs_dir=proofs,
                    intel_sha256=intel_sha,
                    commit_sha=COMMIT,
                    version=ver,
                )
                self.assertEqual(res["status"], "passed")
                self.assertEqual(res["mode"], "split-opt")
                self.assertEqual(res["version"], VERSION)

    def test_good_release_tolerates_signing_delta_at_baseline_boundary_and_small_shrink(self) -> None:
        exact_boundary = 32 * 1024
        baseline = self.root / "boundary-baseline.json"
        baseline.write_text(
            json.dumps(
                {
                    "aarch64-linux": {"max_binary_bytes": 64 * 1024},
                    "x86_64-linux": {"max_binary_bytes": 64 * 1024},
                    "aarch64-macos": {"max_binary_bytes": exact_boundary},
                }
            ),
            encoding="utf-8",
        )
        for label, delta in (
            ("measured +144B", 144),
            ("growth at boundary +200KiB", 200 * 1024),
            ("page-size shrink -16KiB", -16 * 1024),
        ):
            with self.subTest(label=label):
                case_root = self.root / label.replace(" ", "_")
                case_root.mkdir()
                archives, manifests, proofs, intel_sha = stage_split_opt_release(
                    case_root,
                    arm64_pre_size=exact_boundary,
                    arm64_sign_delta=delta,
                )
                res = rg.check_release(
                    archives_dir=archives,
                    manifests_dir=manifests,
                    proofs_dir=proofs,
                    intel_sha256=intel_sha,
                    commit_sha=COMMIT,
                    version=f"v{VERSION}",
                    baseline_path=baseline,
                )
                self.assertEqual(res["status"], "passed")

    def test_good_release_tolerates_dot_slash_tar_prefix_and_sha_formats(self) -> None:
        archives, manifests, proofs, intel_sha = stage_split_opt_release(
            self.root,
            tar_prefix="./",
            sha_sep=" *",
            upper_sha=True,
        )
        res = rg.check_release(
            archives_dir=archives,
            manifests_dir=manifests,
            proofs_dir=proofs,
            intel_sha256=intel_sha,
            commit_sha=COMMIT,
            version=f"v{VERSION}",
        )
        self.assertEqual(res["status"], "passed")

    def test_rejects_profile_sections_wrong_arch_and_experimental_markers(self) -> None:
        self.assertTrue(rg.check_binary_format(make_binary("aarch64-linux", sections=("__llvm_prf_cnts",)), "aarch64-linux", "elf"))
        self.assertTrue(rg.check_binary_format(make_binary("aarch64-macos", sections=("__llvm_prf_data",)), "aarch64-macos", "macho"))
        self.assertTrue(rg.check_binary_format(make_binary("x86_64-linux"), "aarch64-linux", "wrong-elf-arch"))
        self.assertTrue(rg.check_binary_format(make_binary("x86_64-macos"), "aarch64-macos", "wrong-macho-arch"))
        self.assertTrue(rg.check_binary_format(make_binary("aarch64-linux", extra=b"experimental."), "aarch64-linux", "marker"))

    def test_rejects_tampered_sha_missing_archive_and_truncated_tarball(self) -> None:
        archives, manifests, proofs, intel_sha = stage_split_opt_release(self.root)
        with self.assertRaises(rg.ReleaseGuardError):
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256="0" * 64,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
            )

        # Truncated .tar.gz must fail cleanly via ReleaseGuardError (no uncaught EOFError/zlib.error).
        trunc_root = self.root / "rel-truncated"
        archives_t, manifests_t, proofs_t, intel_sha_t = stage_split_opt_release(trunc_root)
        mac_tar = archives_t / "fx-macos-aarch64.tar.gz"
        raw_tar = mac_tar.read_bytes()
        truncated = raw_tar[: max(24, len(raw_tar) // 2)]
        mac_tar.write_bytes(truncated)
        digest = hashlib.sha256(truncated).hexdigest()
        (archives_t / "fx-macos-aarch64.tar.gz.sha256").write_text(f"{digest}  fx-macos-aarch64.tar.gz\n", encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, r"fx-macos-aarch64\.tar\.gz: could not read archive"):
            rg.check_release(
                archives_dir=archives_t,
                manifests_dir=manifests_t,
                proofs_dir=proofs_t,
                intel_sha256=intel_sha_t,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
            )

        # Remove one archive.
        (archives / "fx-linux-x86_64.tar.gz").unlink()
        with self.assertRaisesRegex(rg.ReleaseGuardError, "missing release archives"):
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256=intel_sha,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
            )

    def test_check_binary_only_enforces_baseline_ceiling_and_sha(self) -> None:
        good = make_binary("aarch64-macos", 4096)
        bpath = self.root / "mac-arm64"
        bpath.write_bytes(good)
        sha = hashlib.sha256(good).hexdigest()
        self.assertEqual(
            rg.check_binary_only(binary_path=bpath, target="aarch64-macos", expected_sha256=sha)["status"],
            "passed",
        )
        with self.assertRaisesRegex(rg.ReleaseGuardError, "!= expected"):
            rg.check_binary_only(binary_path=bpath, target="aarch64-macos", expected_sha256="0" * 64)

        # Tight split-opt baseline enforces exact <= max_binary_bytes and supports check_baseline=False.
        tight_baseline = self.root / "tight-baseline.json"
        tight_baseline.write_text(json.dumps({"aarch64-macos": {"max_binary_bytes": 4096}}), encoding="utf-8")
        self.assertEqual(
            rg.check_binary_only(binary_path=bpath, target="aarch64-macos", baseline_path=tight_baseline)["status"],
            "passed",
        )
        bpath.write_bytes(make_binary("aarch64-macos", 4097))
        with self.assertRaisesRegex(rg.ReleaseGuardError, r"4097 B exceeds split-opt baseline max_binary_bytes 4096 B"):
            rg.check_binary_only(binary_path=bpath, target="aarch64-macos", baseline_path=tight_baseline)
        self.assertEqual(
            rg.check_binary_only(
                binary_path=bpath,
                target="aarch64-macos",
                baseline_path=tight_baseline,
                check_baseline=False,
            )["status"],
            "passed",
        )

        # Default split_opt_artifact_baseline.json rejects oversized aarch64-macos binary.
        baseline_doc = json.loads(rg.DEFAULT_SPLIT_OPT_BASELINE.read_text(encoding="utf-8"))
        default_limit = baseline_doc["aarch64-macos"]["max_binary_bytes"]
        bpath.write_bytes(make_binary("aarch64-macos", default_limit + 1))
        with self.assertRaisesRegex(rg.ReleaseGuardError, rf"exceeds split-opt baseline max_binary_bytes {default_limit} B"):
            rg.check_binary_only(binary_path=bpath, target="aarch64-macos")

        # x86_64-macos uses binary-size-ceilings.json.
        intel_path = self.root / "mac-x64"
        intel_path.write_bytes(make_binary("x86_64-macos", 4096))
        tight_ceilings = self.root / "tight-ceilings.json"
        tight_ceilings.write_text(json.dumps({"x86_64-macos": {"bytes": 4096}}), encoding="utf-8")
        self.assertEqual(
            rg.check_binary_only(binary_path=intel_path, target="x86_64-macos", ceilings_path=tight_ceilings)["status"],
            "passed",
        )
        intel_path.write_bytes(make_binary("x86_64-macos", 4097))
        with self.assertRaisesRegex(rg.ReleaseGuardError, r"4097 B exceeds ceiling 4096 B"):
            rg.check_binary_only(binary_path=intel_path, target="x86_64-macos", ceilings_path=tight_ceilings)
        self.assertEqual(
            rg.check_binary_only(
                binary_path=intel_path,
                target="x86_64-macos",
                ceilings_path=tight_ceilings,
                check_baseline=False,
            )["status"],
            "passed",
        )

        # CLI flags --baseline, --ceilings, and --no-check-baseline.
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = rg.main(
                [
                    "check-binary",
                    "--binary",
                    str(bpath),
                    "--target",
                    "aarch64-macos",
                    "--baseline",
                    str(tight_baseline),
                    "--no-check-baseline",
                    "--json",
                ]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(buf.getvalue())["status"], "passed")

        buf_intel = io.StringIO()
        with contextlib.redirect_stdout(buf_intel):
            rc_intel = rg.main(
                [
                    "check-binary",
                    "--binary",
                    str(intel_path),
                    "--target",
                    "x86_64-macos",
                    "--ceilings",
                    str(self.root / "missing-ceilings.json"),
                ]
            )
        self.assertEqual(rc_intel, 0)
        self.assertIn("x86_64-macos binary verified", buf_intel.getvalue())

    def test_check_candidate_and_check_binary_only_accept_adhoc_macos_candidates(self) -> None:
        adhoc_arm64 = make_binary("aarch64-macos", 4096, signature="adhoc")
        bpath = self.root / "fx-arm64-adhoc"
        bpath.write_bytes(adhoc_arm64)
        spath = self.root / "summary.json"
        spath.write_text(json.dumps(make_split_opt_summary(target="aarch64-macos", binary=adhoc_arm64)), encoding="utf-8")

        cand_res = rg.check_candidate(
            manifest_path=spath,
            binary_path=bpath,
            target="aarch64-macos",
            commit_sha=COMMIT,
            version=VERSION,
        )
        self.assertEqual(cand_res["status"], "passed")
        bin_res = rg.check_binary_only(
            binary_path=bpath,
            target="aarch64-macos",
            expected_sha256=hashlib.sha256(adhoc_arm64).hexdigest(),
        )
        self.assertEqual(bin_res["status"], "passed")

        adhoc_intel = make_binary("x86_64-macos", 4096, signature="adhoc")
        intel_path = self.root / "fx-intel-adhoc"
        intel_path.write_bytes(adhoc_intel)
        self.assertEqual(rg.check_binary_only(binary_path=intel_path, target="x86_64-macos")["status"], "passed")

    def test_write_signing_proof_writes_atomically_and_rejects_bad_macos_binaries(self) -> None:
        for target, cputype in (("aarch64-macos", 0x0100000C), ("x86_64-macos", 0x01000007)):
            pre_bytes = make_binary(target, 4096, signature="adhoc")
            pre_sha = hashlib.sha256(pre_bytes).hexdigest()
            bad_cases: list[tuple[str, bytes, str]] = [
                ("unsigned", make_macho64(cputype, 4096, signature="none"), "LC_CODE_SIGNATURE"),
                ("adhoc", make_macho64(cputype, 4096, signature="adhoc"), "CS_ADHOC"),
                (
                    "adhoc with runtime set",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(cd_flags=0x00010002, cms_len=64),
                    ),
                    "CS_ADHOC",
                ),
                (
                    "missing hardened runtime",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(cd_flags=0x00000000, cms_len=64),
                    ),
                    "CS_RUNTIME",
                ),
                (
                    "empty cms slot",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(cd_flags=0x00010000, cms_len=8),
                    ),
                    "CMS",
                ),
                (
                    "missing cms slot",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(cd_flags=0x00010000, include_cms=False),
                    ),
                    "CMS",
                ),
                (
                    "bad cms magic",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(cd_flags=0x00010000, cms_magic=0xDEADBEEF, cms_len=64),
                    ),
                    "CMS",
                ),
                (
                    "bad superblob magic",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(superblob_magic=0xDEADBEEF),
                    ),
                    "SuperBlob",
                ),
                (
                    "bad codedirectory magic",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(cd_magic=0xDEADBEEF),
                    ),
                    "CodeDirectory",
                ),
                (
                    "out of bounds lc_code_signature",
                    make_macho64(
                        cputype,
                        4096,
                        code_sig=build_code_signature_superblob(),
                        code_sig_dataoff=4000,
                        code_sig_datasize=512,
                    ),
                    "out of bounds",
                ),
            ]
            for name, bad_bin, pattern in bad_cases:
                with self.subTest(target=target, case=name):
                    bpath = self.root / f"{target}-{name.replace(' ', '_')}"
                    bpath.write_bytes(bad_bin)
                    apath = self.root / f"{target}-{name.replace(' ', '_')}.tar.gz"
                    write_tarball(apath, bad_bin)
                    with self.assertRaisesRegex(rg.ReleaseGuardError, pattern):
                        rg.write_signing_proof(
                            target=target,
                            pre_sign_sha256=pre_sha,
                            pre_sign_size=len(pre_bytes),
                            binary_path=bpath,
                            archive_path=apath,
                            output_path=self.root / f"{target}-proof.json",
                        )

            # Valid Developer ID signed binary creates parent directories and leaves no temp files.
            dev_signed = make_binary(target, 4240, signature="developer_id")
            dev_sha = hashlib.sha256(dev_signed).hexdigest()
            bpath = self.root / f"{target}-signed"
            bpath.write_bytes(dev_signed)
            apath = self.root / f"{target}-signed.tar.gz"
            arc_sha = write_tarball(apath, dev_signed)
            out_path = self.root / "nested-proofs" / target / "proof.json"
            proof = rg.write_signing_proof(
                target=target,
                pre_sign_sha256=pre_sha,
                pre_sign_size=len(pre_bytes),
                binary_path=bpath,
                archive_path=apath,
                output_path=out_path,
            )
            self.assertEqual(json.loads(out_path.read_text(encoding="utf-8")), proof)
            self.assertEqual(proof["archive_sha256"], arc_sha)
            self.assertEqual([item.name for item in out_path.parent.iterdir()], ["proof.json"])

            # Even a Developer ID signed binary must differ from pre_sign_sha256.
            with self.subTest(target=target, case="unchanged_sha"):
                with self.assertRaisesRegex(rg.ReleaseGuardError, "post_sign_sha256"):
                    rg.write_signing_proof(
                        target=target,
                        pre_sign_sha256=dev_sha,
                        pre_sign_size=len(dev_signed),
                        binary_path=bpath,
                        archive_path=apath,
                        output_path=self.root / f"{target}-unchanged-proof.json",
                    )

    def test_check_release_rejects_unsigned_adhoc_and_unchanged_macos_binaries(self) -> None:
        for target in ("aarch64-macos", "x86_64-macos"):
            for sig_mode, pattern in (("none", "LC_CODE_SIGNATURE"), ("adhoc", "CS_ADHOC")):
                for with_proofs in (False, True):
                    with self.subTest(target=target, sig_mode=sig_mode, with_proofs=with_proofs):
                        case_root = self.root / f"sig-{target}-{sig_mode}-{with_proofs}"
                        archives, manifests, proofs, intel_sha = stage_split_opt_release(case_root)
                        bad_size = 4096 + 144 if target == "aarch64-macos" else 8192 + 256
                        bad_bin = make_binary(target, bad_size, signature=sig_mode)
                        archive_path = archives / rg.TARGET_TO_ARCHIVE[target]
                        archive_sha = write_tarball(archive_path, bad_bin)
                        if with_proofs:
                            proof_path = proofs / rg.TARGET_TO_PROOF[target]
                            proof = json.loads(proof_path.read_text(encoding="utf-8"))
                            proof["post_sign_sha256"] = hashlib.sha256(bad_bin).hexdigest()
                            proof["post_sign_size_bytes"] = len(bad_bin)
                            proof["archive_sha256"] = archive_sha
                            proof_path.write_text(json.dumps(proof), encoding="utf-8")
                        with self.assertRaisesRegex(rg.ReleaseGuardError, pattern):
                            rg.check_release(
                                archives_dir=archives,
                                manifests_dir=manifests,
                                proofs_dir=proofs if with_proofs else None,
                                intel_sha256=intel_sha if with_proofs else None,
                                commit_sha=COMMIT,
                                version=f"v{VERSION}",
                            )

            # Reject a forged proof where pre_sign_sha256 == post_sign_sha256.
            with self.subTest(target=target, case="proof_pre_equals_post"):
                case_root = self.root / f"same-sha-{target}"
                archives, manifests, proofs, intel_sha = stage_split_opt_release(case_root)
                proof_path = proofs / rg.TARGET_TO_PROOF[target]
                proof = json.loads(proof_path.read_text(encoding="utf-8"))
                proof["pre_sign_sha256"] = proof["post_sign_sha256"]
                proof_path.write_text(json.dumps(proof), encoding="utf-8")
                if target == "aarch64-macos":
                    spath = manifests / "aarch64-macos" / "summary.json"
                    summary = json.loads(spath.read_text(encoding="utf-8"))
                    summary["output_sha256"] = proof["post_sign_sha256"]
                    spath.write_text(json.dumps(summary), encoding="utf-8")
                effective_intel_sha = proof["post_sign_sha256"] if target == "x86_64-macos" else intel_sha
                with self.assertRaisesRegex(rg.ReleaseGuardError, "pre_sign_sha256|pre-sign"):
                    rg.check_release(
                        archives_dir=archives,
                        manifests_dir=manifests,
                        proofs_dir=proofs,
                        intel_sha256=effective_intel_sha,
                        commit_sha=COMMIT,
                        version=f"v{VERSION}",
                    )

    def test_rejects_sectionless_elf_containing_llvm_profile_markers(self) -> None:
        clean_stripped = make_binary("aarch64-linux", 4096, strip_sections=True)
        self.assertEqual(rg.check_binary_format(clean_stripped, "aarch64-linux", "clean-stripped"), [])

        for marker in (b"__llvm_prf_cnts\x00", b".llvm_prf_data\x00"):
            with self.subTest(marker=marker):
                tainted = make_binary("aarch64-linux", 4096, extra=marker, strip_sections=True)
                errs = rg.check_binary_format(tainted, "aarch64-linux", "sectionless-elf")
                self.assertTrue(errs, f"expected sectionless ELF with {marker!r} to be rejected")

    def test_rejects_bools_where_integers_are_required(self) -> None:
        for field in ("schema_version", "pre_sign_size_bytes", "post_sign_size_bytes"):
            with self.subTest(proof_field=field):
                case_root = self.root / f"proof-bool-{field}"
                archives, manifests, proofs, intel_sha = stage_split_opt_release(case_root)
                proof_path = proofs / rg.TARGET_TO_PROOF["x86_64-macos"]
                proof = json.loads(proof_path.read_text(encoding="utf-8"))
                proof[field] = True
                proof_path.write_text(json.dumps(proof), encoding="utf-8")
                with self.assertRaises(rg.ReleaseGuardError):
                    rg.check_release(
                        archives_dir=archives,
                        manifests_dir=manifests,
                        proofs_dir=proofs,
                        intel_sha256=intel_sha,
                        commit_sha=COMMIT,
                        version=f"v{VERSION}",
                    )

        dev_signed = make_binary("aarch64-macos", 4240, signature="developer_id")
        dev_path = self.root / "dev-bool-size"
        dev_path.write_bytes(dev_signed)
        arc_path = self.root / "dev-bool-size.tar.gz"
        write_tarball(arc_path, dev_signed)
        with self.assertRaises(rg.ReleaseGuardError):
            rg.write_signing_proof(
                target="aarch64-macos",
                pre_sign_sha256="1" * 64,
                pre_sign_size=True,  # type: ignore[arg-type]
                binary_path=dev_path,
                archive_path=arc_path,
                output_path=self.root / "bool-size-proof.json",
            )

    def test_rejects_orphaned_sha256_checksum_files(self) -> None:
        archives, manifests, proofs, intel_sha = stage_split_opt_release(self.root)
        (archives / "fx-windows-x86_64.tar.gz.sha256").write_text(f"{'0' * 64}  fx-windows-x86_64.tar.gz\n", encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "unexpected release checksum files"):
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256=intel_sha,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
            )

    def test_check_candidate_and_check_release_reject_removed_and_unknown_modes(self) -> None:
        dummy_bin = self.root / "fx"
        dummy_bin.write_bytes(make_binary("aarch64-linux", 4096))
        dummy_sum = self.root / "summary.json"
        dummy_sum.write_text("{}", encoding="utf-8")
        for bad_mode in ("full", "fast", "unknown"):
            with self.subTest(api="check_candidate", mode=bad_mode):
                with self.assertRaisesRegex(rg.ReleaseGuardError, "unsupported release mode"):
                    rg.check_candidate(
                        manifest_path=dummy_sum,
                        binary_path=dummy_bin,
                        target="aarch64-linux",
                        commit_sha=COMMIT,
                        version=VERSION,
                        mode=bad_mode,
                    )
            with self.subTest(api="check_release", mode=bad_mode):
                with self.assertRaisesRegex(rg.ReleaseGuardError, "unsupported release mode"):
                    rg.check_release(
                        archives_dir=self.root,
                        manifests_dir=self.root,
                        commit_sha=COMMIT,
                        version=VERSION,
                        mode=bad_mode,
                    )
            for argv in (
                ["check-candidate", "--manifest", str(dummy_sum), "--binary", str(dummy_bin), "--target", "aarch64-linux", "--commit", COMMIT, "--mode", bad_mode],
                ["check-release", "--archives-dir", str(self.root), "--manifests-dir", str(self.root), "--commit", COMMIT, "--mode", bad_mode],
            ):
                with self.subTest(cli=argv[0], mode=bad_mode):
                    with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
                        rg.main(argv)
                    self.assertEqual(ctx.exception.code, 2)

        for removed_argv in (
            ["fast-verify"],
            ["check-binary-ratchet"],
            ["check-candidate", "--manifest", str(dummy_sum), "--binary", str(dummy_bin), "--target", "aarch64-linux", "--commit", COMMIT, "--corpus", "x.json"],
            ["check-release", "--archives-dir", str(self.root), "--manifests-dir", str(self.root), "--commit", COMMIT, "--corpus", "x.json"],
        ):
            with self.subTest(removed=removed_argv[:2]):
                with contextlib.redirect_stderr(io.StringIO()), self.assertRaises(SystemExit) as ctx:
                    rg.main(removed_argv)
                self.assertEqual(ctx.exception.code, 2)

    def test_main_escapes_stderr_errors_and_json_output_markers(self) -> None:
        escaped = rg.entry_text("line1\n::error::inject\n##[add-mask]secret\x1b[31m")
        self.assertNotIn("##[", escaped)
        self.assertNotIn("\x1b", escaped)
        self.assertIn("\n     | ::error::inject", escaped)
        self.assertIn("##\\x5badd-mask]secret", escaped)

        rendered = rg._json_result({"msg": "##[error]boom"})
        self.assertNotIn("##[", rendered)
        self.assertEqual(json.loads(rendered), {"msg": "##[error]boom"})

        stderr_buf = io.StringIO()
        with contextlib.redirect_stderr(stderr_buf):
            rc = rg.main(
                [
                    "check-binary",
                    "--binary",
                    str(self.root / "missing-##[error]"),
                    "--target",
                    "aarch64-linux",
                ]
            )
        self.assertEqual(rc, 1)
        self.assertIn("release_guard failed:", stderr_buf.getvalue())
        self.assertNotIn("##[", stderr_buf.getvalue())


class ReleaseGuardWorkflowWiringTests(unittest.TestCase):
    def test_release_yml_is_guarded(self) -> None:
        text = RELEASE_PATH.read_text(encoding="utf-8")

        build = workflow_job(text, "build")
        self.assertIn("uses: ./.github/workflows/_release-build.yml", build)
        self.assertIn("require_oauth_secret: true", build)
        self.assertIn("enforce_artifact: true", build)

        pkg = workflow_job(text, "package-linux")
        self.assertIn("python3 -m scripts.release_guard check-candidate", pkg)
        self.assertIn("--mode split-opt", pkg)
        self.assertLess(pkg.index("scripts.release_guard check-candidate"), pkg.index("tar -czf"))

        sign_arm64 = workflow_job(text, "sign-macos-arm64")
        sign_x64 = workflow_job(text, "sign-macos-x86_64")
        self.assertIn("python3 -m scripts.release_guard check-candidate", sign_arm64)
        self.assertIn("--mode split-opt", sign_arm64)
        self.assertLess(
            sign_arm64.index("scripts.release_guard check-candidate"),
            sign_arm64.index('scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/fx-split-opt/fx"'),
        )
        self.assertIn("python3 -m scripts.check_stable --run", sign_arm64)
        self.assertIn("release-proof-macos-x86_64", sign_x64)
        self.assertIn("release-proof-macos-aarch64", sign_arm64)

        verify_intel = workflow_job(text, "verify-macos-x86_64")
        self.assertIn("python3 -m scripts.check_stable --run", verify_intel)

        verify_text = workflow_job(text, "verify-release")
        self.assertIn("needs.check-version.outputs.needed == 'true'", verify_text)
        self.assertIn("actions: read", verify_text)
        self.assertIn("contents: read", verify_text)
        self.assertNotIn("contents: write", verify_text)
        for artifact in ("split-opt-aarch64-linux", "split-opt-x86_64-linux", "split-opt-aarch64-macos"):
            self.assertIn(f"name: {artifact}", verify_text)
        self.assertIn("python3 -m scripts.release_guard check-release", verify_text)
        self.assertIn("--proofs-dir", verify_text)
        self.assertIn("--intel-sha256", verify_text)
        self.assertIn("--mode split-opt", verify_text)

        rel_text = workflow_job(text, "release")
        self.assertIn("verify-release", rel_text.splitlines()[0])
        self.assertIn("sign-release", rel_text.splitlines()[0])
        self.assertIn("actions: read", rel_text)
        guard_pos = rel_text.index("python3 -m scripts.release_guard check-release")
        self.assertIn("--mode split-opt", rel_text)
        self.assertLess(guard_pos, rel_text.index("Create git tag"))
        self.assertLess(guard_pos, rel_text.index("Create GitHub Release"))
        self.assertLess(guard_pos, rel_text.index("Publish to CDN"))

    def test_release_yml_latest_txt_upload_checks_http_code(self) -> None:
        rel_text = workflow_job(RELEASE_PATH.read_text(encoding="utf-8"), "release")
        publish = read_workflow(RELEASE_PATH.read_text(encoding="utf-8"))["jobs"]["release"]["steps"]
        cdn_step = next(step for step in publish if step.get("name") == "Publish to CDN")
        script = cdn_step["run"]
        latest_idx = script.index("latest.txt")
        tail = script[latest_idx:]
        self.assertRegex(tail, r"HTTP_CODE=\$\(curl\b[\s\S]*?/latest\.txt")
        self.assertRegex(tail, r'if\s+\[\s*"\$HTTP_CODE"\s+-lt\s+200\s*\]\s*\|\|\s*\[\s*"\$HTTP_CODE"\s+-ge\s+300\s*\]')
        self.assertIn("exit 1", tail)
        self.assertIn("latest.txt", rel_text)

    def test_sign_from_run_workflows_guard_arm64_binary_before_signing(self) -> None:
        for path, job_name in (
            (SIGN_FROM_RUN_PATH, "sign-macos-arm64"),
        ):
            with self.subTest(path=path.name):
                job = workflow_job(path.read_text(encoding="utf-8"), job_name)
                self.assertIn("python3 -m scripts.release_guard check-binary", job)
                self.assertLess(
                    job.index("scripts.release_guard check-binary"),
                    job.index("scripts/sign-and-notarize-macos.sh"),
                )

    def test_dry_run_checks_candidates(self) -> None:
        dry_run_text = DRY_RUN_PATH.read_text(encoding="utf-8")
        self.assertIn("uses: ./.github/workflows/_release-build.yml", workflow_job(dry_run_text, "build"))

        build_workflow = RELEASE_BUILD_PATH.read_text(encoding="utf-8")
        split_opt_job = workflow_job(build_workflow, "build-split-opt")
        self.assertIn('python3 -B -m scripts.release_guard "${guard_args[@]}"', split_opt_job)
        self.assertIn("check-candidate", split_opt_job)
        self.assertIn("--mode split-opt", split_opt_job)
        self.assertLess(split_opt_job.index("check-candidate"), split_opt_job.index("scripts.release_guard"))
        self.assertLess(split_opt_job.index("scripts.release_guard"), split_opt_job.index("Upload release artifact"))

        guard_job = workflow_job(build_workflow, "release-guard")
        self.assertIn('python3 -B -m scripts.release_guard "${args[@]}"', guard_job)
        self.assertIn("check-split-opt-release", guard_job)
        self.assertLess(guard_job.index("check-split-opt-release"), guard_job.index("scripts.release_guard"))

    def test_no_upgrade_test_pubkey_in_release_workflows(self) -> None:
        names = (
            "release.yml", "dev.yml", "release-dry-run.yml", "publish-libfx.yml",
            "maintenance.yml", "cdn-backfill.yml", "sign-macos-arm64-from-run.yml",
        )
        for path in (*(WORKFLOWS / n for n in names), RELEASE_BUILD_PATH):
            self.assertNotIn("upgrade-test-pubkey", path.read_text(encoding="utf-8"), str(path))
        pr_text = (WORKFLOWS / "pr.yml").read_text(encoding="utf-8")
        for job in ("stable", "binary-size"):
            self.assertNotIn("upgrade-test-pubkey", workflow_job(pr_text, job), f"pr.yml:{job}")


def make_split_opt_summary(
    *,
    target: str,
    binary: bytes,
    commit: str = COMMIT,
    version: str = VERSION,
    git_commit: object = COMMIT,
    include_git_commit: bool = True,
    artifact: str = "fx",
    optimize: str = "ReleaseSafe",
    skip_link: object = False,
    zig_version: object = "0.17.1",
    llvm_version: object = "22.1.8",
) -> dict[str, object]:
    summary: dict[str, object] = {
        "artifact": artifact,
        "target": target,
        "optimize": optimize,
        "skip_link": skip_link,
        "source_sha": commit,
        "app_version": version,
        "build_number": 123,
        "zig_version": zig_version,
        "llvm_version": llvm_version,
        "host_arch": "arm64" if target.startswith("aarch64-") else "x86_64",
        "output_sha256": hashlib.sha256(binary).hexdigest(),
        "sizes_bytes": {
            "output_binary": len(binary),
        },
    }
    if include_git_commit:
        summary["git_commit"] = git_commit
    return summary


def write_fx_sidecar(
    binary_path: pathlib.Path,
    *,
    digest: str | None = None,
    name: str | None = None,
    sep: str = "  ",
    upper: bool = False,
) -> pathlib.Path:
    actual = hashlib.sha256(binary_path.read_bytes()).hexdigest() if digest is None else digest
    shown = actual.upper() if upper else actual
    label = binary_path.name if name is None else name
    sha_path = binary_path.with_name(binary_path.name + ".sha256")
    sha_path.write_text(f"{shown}{sep}{label}\n", encoding="utf-8")
    return sha_path


class _ForbiddenPgsoFinder:
    def find_spec(self, fullname: str, _path: object, _target: object = None) -> object:
        if fullname == "scripts.pgso" or fullname.startswith("scripts.pgso."):
            raise AssertionError(f"split-opt unexpectedly imported {fullname}")
        return None


class _ForbiddenPgsoModule:
    def __init__(self, name: str) -> None:
        self._name = name

    def __getattr__(self, attr: str) -> object:
        raise RuntimeError(f"split-opt unexpectedly accessed scripts.pgso.{self._name}.{attr}")


class SplitOptReleaseGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory(prefix="fx-split-opt-guard-")
        self.root = pathlib.Path(self.tmp.name)
        self.version_file = self.root / "version.zig"
        self.version_file.write_text(f'pub const version = "{VERSION}";\n', encoding="utf-8")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def _write_candidate(
        self,
        folder: pathlib.Path,
        target: str,
        *,
        size: int = 4096,
        binary: bytes | None = None,
        signature: str = "none",
        extra: bytes = b"",
        sections: tuple[str, ...] = (),
        summary_overrides: dict[str, object] | None = None,
        **summary_kwargs: object,
    ) -> tuple[pathlib.Path, pathlib.Path, bytes]:
        folder.mkdir(parents=True, exist_ok=True)
        data = make_binary(target, size, extra=extra, sections=sections, signature=signature) if binary is None else binary
        bpath = folder / "fx"
        bpath.write_bytes(data)
        summary = make_split_opt_summary(target=target, binary=data, **summary_kwargs)  # type: ignore[arg-type]
        if summary_overrides:
            summary.update(summary_overrides)
        spath = folder / "summary.json"
        spath.write_text(json.dumps(summary), encoding="utf-8")
        return spath, bpath, data

    def _stage_raw_release(
        self,
        root: pathlib.Path,
        *,
        signed_macos: bool = False,
        arm64_pre_size: int = 4096,
        arm64_sign_delta: int = 144,
        intel_size: int = 8192,
    ) -> tuple[pathlib.Path, pathlib.Path]:
        artifacts = root / "artifacts"
        proofs = root / "proofs"
        artifacts.mkdir(parents=True, exist_ok=True)
        proofs.mkdir(parents=True, exist_ok=True)

        for target in ("aarch64-linux", "x86_64-linux"):
            _spath, bpath, _data = self._write_candidate(artifacts / target, target)
            write_fx_sidecar(bpath)

        mac_pre = make_binary("aarch64-macos", arm64_pre_size, signature="adhoc")
        mac_dir = artifacts / "aarch64-macos"
        mac_dir.mkdir(parents=True, exist_ok=True)
        (mac_dir / "summary.json").write_text(
            json.dumps(make_split_opt_summary(target="aarch64-macos", binary=mac_pre)),
            encoding="utf-8",
        )
        mac_bin = mac_dir / "fx"
        if signed_macos:
            mac_signed = make_binary("aarch64-macos", arm64_pre_size + arm64_sign_delta, signature="developer_id")
            mac_bin.write_bytes(mac_signed)
            dummy_archive = root / "mac-arm64.tar.gz"
            dummy_archive.write_bytes(b"placeholder-archive")
            rg.write_signing_proof(
                target="aarch64-macos",
                pre_sign_sha256=hashlib.sha256(mac_pre).hexdigest(),
                pre_sign_size=len(mac_pre),
                binary_path=mac_bin,
                archive_path=dummy_archive,
                output_path=proofs / rg.TARGET_TO_PROOF["aarch64-macos"],
            )
        else:
            mac_bin.write_bytes(mac_pre)
        write_fx_sidecar(mac_bin)

        intel_dir = artifacts / "x86_64-macos"
        intel_dir.mkdir(parents=True, exist_ok=True)
        intel_pre = make_binary("x86_64-macos", intel_size, signature="adhoc")
        intel_bin = intel_dir / "fx"
        if signed_macos:
            intel_signed = make_binary("x86_64-macos", intel_size + 256, signature="developer_id")
            intel_bin.write_bytes(intel_signed)
            dummy_intel = root / "mac-x64.tar.gz"
            dummy_intel.write_bytes(b"placeholder-intel-archive")
            rg.write_signing_proof(
                target="x86_64-macos",
                pre_sign_sha256=hashlib.sha256(intel_pre).hexdigest(),
                pre_sign_size=len(intel_pre),
                binary_path=intel_bin,
                archive_path=dummy_intel,
                output_path=proofs / rg.TARGET_TO_PROOF["x86_64-macos"],
            )
        else:
            intel_bin.write_bytes(intel_pre)
        write_fx_sidecar(intel_bin)
        return artifacts, proofs

    def _stage_packaged_release(
        self,
        root: pathlib.Path,
        *,
        summary_layout: str = "nested",
        linux_size: int = 4096,
        arm64_pre_size: int = 4096,
        arm64_sign_delta: int = 144,
    ) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path, str]:
        return stage_split_opt_release(
            root,
            summary_layout=summary_layout,
            linux_size=linux_size,
            arm64_pre_size=arm64_pre_size,
            arm64_sign_delta=arm64_sign_delta,
        )

    def _forbidden_pgso_patches(self) -> contextlib.ExitStack:
        stack = contextlib.ExitStack()
        for name in (
            "pgso_corpus",
            "pgso_differential",
            "distributed",
            "model",
            "platforms",
            "qualify",
            "toolchain",
        ):
            self.assertFalse(hasattr(rg, name), f"release_guard unexpectedly exposes {name}")
        blocked = {
            f"scripts.pgso.{name}": _ForbiddenPgsoModule(name)
            for name in ("corpus", "differential", "distributed", "model", "platforms", "qualify", "runner", "toolchain")
        }
        blocked["scripts.pgso"] = _ForbiddenPgsoModule("pgso")
        stack.enter_context(mock.patch.dict(sys.modules, blocked))  # type: ignore[arg-type]
        stack.enter_context(mock.patch.object(sys, "meta_path", [_ForbiddenPgsoFinder(), *sys.meta_path]))
        return stack

    def test_release_guard_has_no_pgso_imports(self) -> None:
        for rel_path in ("scripts/release_guard.py", "scripts/tests/test_release_guard.py"):
            source = (REPO_ROOT / rel_path).read_text(encoding="utf-8")
            tree = ast.parse(source, filename=rel_path)
            pgso_imports: list[str] = []
            for node in ast.walk(tree):
                if isinstance(node, ast.Import):
                    for alias in node.names:
                        if alias.name == "scripts.pgso" or alias.name.startswith("scripts.pgso."):
                            pgso_imports.append(alias.name)
                elif isinstance(node, ast.ImportFrom):
                    mod = node.module or ""
                    if mod == "scripts.pgso" or mod.startswith("scripts.pgso."):
                        pgso_imports.append(f"from {mod}")
                    elif node.level > 0 and (mod == "pgso" or mod.startswith("pgso.")):
                        pgso_imports.append(f"from {'.' * node.level}{mod}")
                    elif mod == "scripts" or (node.level > 0 and mod == ""):
                        for alias in node.names:
                            if alias.name == "pgso":
                                pgso_imports.append(f"from {'.' * node.level}{mod} import pgso")
            self.assertEqual([], pgso_imports, f"{rel_path} still imports scripts.pgso: {pgso_imports}")

    def test_valid_split_opt_candidate_and_cli_without_pgo_fields(self) -> None:
        baseline_doc = json.loads(rg.DEFAULT_SPLIT_OPT_BASELINE.read_text(encoding="utf-8"))
        for target in rg.SPLIT_OPT_TARGETS:
            with self.subTest(target=target):
                spath, bpath, data = self._write_candidate(
                    self.root / target,
                    target,
                    include_git_commit=False,
                )
                # Confirm no PGO-only fields are present.
                summary_text = spath.read_text(encoding="utf-8")
                self.assertNotIn("merged.profdata", summary_text)
                self.assertNotIn("corpus", summary_text)

                res = rg.check_split_opt_candidate(spath, bpath, target, COMMIT, f"v{VERSION}")
                expected_max = baseline_doc[target]["max_binary_bytes"]
                self.assertEqual(res["status"], "passed")
                self.assertEqual(res["mode"], "split-opt")
                self.assertEqual(res["target"], target)
                self.assertEqual(res["commit_sha"], COMMIT)
                self.assertEqual(res["version"], VERSION)
                self.assertEqual(res["size_bytes"], len(data))
                self.assertEqual(res["sha256"], hashlib.sha256(data).hexdigest())
                self.assertEqual(res["zig_version"], "0.17.1")
                self.assertEqual(res["llvm_version"], "22.1.8")
                self.assertEqual(res["max_binary_bytes"], expected_max)
                self.assertEqual(res["headroom_bytes"], expected_max - len(data))

        # Verify git_commit null and valid 7-char prefix are accepted.
        for label, git_val in (("none", None), ("prefix7", COMMIT[:7]), ("prefix12", COMMIT[:12])):
            with self.subTest(git_commit=label):
                spath, bpath, _data = self._write_candidate(
                    self.root / f"gc-{label}",
                    "aarch64-linux",
                    git_commit=git_val,
                )
                res = rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", f"  {COMMIT}\n", VERSION)
                self.assertEqual(res["status"], "passed")

        # CLI check-candidate --mode split-opt --json with --version-file.
        spath, bpath, data = self._write_candidate(self.root / "cli-cand", "aarch64-macos")
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = rg.main(
                [
                    "check-candidate",
                    "--mode",
                    "split-opt",
                    "--manifest",
                    str(spath),
                    "--binary",
                    str(bpath),
                    "--target",
                    "aarch64-macos",
                    "--commit",
                    COMMIT,
                    "--version-file",
                    str(self.version_file),
                    "--json",
                ]
            )
        self.assertEqual(rc, 0)
        parsed = json.loads(buf.getvalue())
        self.assertEqual(parsed["status"], "passed")
        self.assertEqual(parsed["mode"], "split-opt")
        self.assertEqual(parsed["sha256"], hashlib.sha256(data).hexdigest())
        self.assertIn("max_binary_bytes", parsed)
        self.assertIn("headroom_bytes", parsed)

        # CLI check-candidate defaults --mode to split-opt when omitted.
        buf_default = io.StringIO()
        with contextlib.redirect_stdout(buf_default):
            rc_default = rg.main(
                [
                    "check-candidate",
                    "--manifest",
                    str(spath),
                    "--binary",
                    str(bpath),
                    "--target",
                    "aarch64-macos",
                    "--commit",
                    COMMIT,
                    "--version-file",
                    str(self.version_file),
                    "--json",
                ]
            )
        self.assertEqual(rc_default, 0)
        self.assertEqual(json.loads(buf_default.getvalue())["mode"], "split-opt")

    def test_split_opt_candidate_rejects_invalid_fields_and_headers(self) -> None:
        cases: list[tuple[str, str, dict[str, object], str]] = [
            ("wrong output_sha256", "aarch64-linux", {"output_sha256": "0" * 64}, "binary SHA-256"),
            ("bad output_sha256 format", "aarch64-linux", {"output_sha256": "XYZ"}, "output_sha256 must be 64"),
            ("wrong source_sha", "aarch64-linux", {"source_sha": "f" * 40}, "source_sha"),
            ("short source_sha", "aarch64-linux", {"source_sha": "abcd"}, "source_sha must be 40"),
            ("wrong app_version", "aarch64-linux", {"app_version": "0.0.99"}, "app_version"),
            ("v-prefixed app_version", "aarch64-linux", {"app_version": f"v{VERSION}"}, "app_version"),
            ("wrong target", "aarch64-linux", {"target": "x86_64-linux"}, "summary target"),
            ("wrong artifact", "aarch64-linux", {"artifact": "libfx"}, "summary artifact"),
            ("wrong optimize", "aarch64-linux", {"optimize": "Debug"}, "summary optimize"),
            ("skip_link true", "aarch64-linux", {"skip_link": True}, "summary skip_link"),
            ("skip_link int zero", "aarch64-linux", {"skip_link": 0}, "summary skip_link"),
            ("size mismatch", "aarch64-linux", {"sizes_bytes": {"output_binary": 9999}}, "sizes_bytes.output_binary"),
            ("size bool", "aarch64-linux", {"sizes_bytes": {"output_binary": True}}, "positive integer"),
            ("size zero", "aarch64-linux", {"sizes_bytes": {"output_binary": 0}}, "positive integer"),
            ("sizes_bytes not dict", "aarch64-linux", {"sizes_bytes": [4096]}, "sizes_bytes must be a JSON object"),
            ("missing zig_version", "aarch64-linux", {"zig_version": ""}, "zig_version"),
            ("whitespace zig_version", "aarch64-linux", {"zig_version": "   "}, "zig_version"),
            ("missing llvm_version", "aarch64-linux", {"llvm_version": None}, "llvm_version"),
            ("short git_commit", "aarch64-linux", {"git_commit": COMMIT[:6]}, "git_commit"),
            ("wrong git_commit", "aarch64-linux", {"git_commit": "b" * 7}, "git_commit"),
            ("uppercase git_commit", "aarch64-linux", {"git_commit": COMMIT.upper()}, "git_commit"),
        ]
        for label, target, overrides, pattern in cases:
            with self.subTest(case=label):
                spath, bpath, _data = self._write_candidate(
                    self.root / f"bad-{label.replace(' ', '_')}",
                    target,
                    summary_overrides=overrides,
                )
                with self.assertRaisesRegex(rg.ReleaseGuardError, pattern):
                    rg.check_split_opt_candidate(spath, bpath, target, COMMIT, VERSION)

        # Unsupported target.
        spath, bpath, _data = self._write_candidate(self.root / "bad-target-intel", "x86_64-macos")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "unsupported split-opt target"):
            rg.check_split_opt_candidate(spath, bpath, "x86_64-macos", COMMIT, VERSION)

        # Wrong binary header (x86_64 ELF passed as aarch64-linux).
        wrong_elf = make_binary("x86_64-linux", 4096)
        spath, bpath, _data = self._write_candidate(
            self.root / "bad-header-elf",
            "aarch64-linux",
            binary=wrong_elf,
        )
        with self.assertRaisesRegex(rg.ReleaseGuardError, "ELF machine 62 does not match aarch64-linux"):
            rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION)

        # Empty binary.
        spath, bpath, _data = self._write_candidate(self.root / "empty-bin", "aarch64-linux", binary=b"")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "binary is empty"):
            rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION)

        # expected_sha256 mismatch.
        spath, bpath, _data = self._write_candidate(self.root / "exp-sha", "aarch64-linux")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "!= expected"):
            rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION, expected_sha256="1" * 64)

        # Experimental markers checked by default and skipped when check_markers=False.
        spath, bpath, _data = self._write_candidate(
            self.root / "markers",
            "aarch64-linux",
            extra=b"experimental.",
        )
        with self.assertRaisesRegex(rg.ReleaseGuardError, "experimental markers"):
            rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION)
        ok_unmarked = rg.check_split_opt_candidate(
            spath, bpath, "aarch64-linux", COMMIT, VERSION, check_markers=False
        )
        self.assertEqual(ok_unmarked["status"], "passed")

        # LLVM profile sections still rejected even when check_markers=False.
        spath, bpath, _data = self._write_candidate(
            self.root / "prof-sect",
            "aarch64-linux",
            sections=("__llvm_prf_cnts",),
        )
        with self.assertRaisesRegex(rg.ReleaseGuardError, "LLVM profile sections"):
            rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION, check_markers=False)

        # Error accumulation: invalid summary field + missing binary reported together.
        spath, bpath, _data = self._write_candidate(
            self.root / "accum",
            "aarch64-linux",
            summary_overrides={"artifact": "wrong", "skip_link": True},
        )
        bpath.unlink()
        with self.assertRaises(rg.ReleaseGuardError) as ctx:
            rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION)
        msg = str(ctx.exception)
        self.assertIn("summary artifact", msg)
        self.assertIn("summary skip_link", msg)
        self.assertIn("binary does not exist", msg)

    def test_split_opt_candidate_baseline_and_no_check_baseline(self) -> None:
        spath, bpath, _data = self._write_candidate(self.root / "bl-cand", "aarch64-linux", size=4096)
        tight = self.root / "tight-baseline.json"
        tight.write_text(json.dumps({"aarch64-linux": {"max_binary_bytes": 4000}}), encoding="utf-8")

        with self.assertRaisesRegex(rg.ReleaseGuardError, "4096 B exceeds split-opt baseline max_binary_bytes 4000 B"):
            rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION, baseline_path=tight)

        res = rg.check_split_opt_candidate(
            spath, bpath, "aarch64-linux", COMMIT, VERSION, baseline_path=tight, check_baseline=False
        )
        self.assertEqual(res["status"], "passed")
        self.assertNotIn("max_binary_bytes", res)
        self.assertNotIn("headroom_bytes", res)

        # CLI --no-check-baseline succeeds even with tight baseline.
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = rg.main(
                [
                    "check-candidate",
                    "--mode",
                    "split-opt",
                    "--manifest",
                    str(spath),
                    "--binary",
                    str(bpath),
                    "--target",
                    "aarch64-linux",
                    "--commit",
                    COMMIT,
                    "--version-file",
                    str(self.version_file),
                    "--baseline",
                    str(tight),
                    "--no-check-baseline",
                    "--json",
                ]
            )
        self.assertEqual(rc, 0)
        parsed = json.loads(buf.getvalue())
        self.assertNotIn("max_binary_bytes", parsed)

    def test_check_split_opt_release_unsigned_and_failures(self) -> None:
        artifacts, _proofs = self._stage_raw_release(self.root / "good-raw", signed_macos=False)
        # Exercise uppercase binary-mode sidecar line.
        write_fx_sidecar(artifacts / "x86_64-linux" / "fx", sep=" *", upper=True)

        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = rg.main(
                [
                    "check-split-opt-release",
                    "--artifacts-dir",
                    str(artifacts),
                    "--commit",
                    COMMIT,
                    "--version-file",
                    str(self.version_file),
                    "--unsigned-macos",
                    "--json",
                ]
            )
        self.assertEqual(rc, 0)
        res = json.loads(buf.getvalue())
        self.assertEqual(res["status"], "passed")
        self.assertEqual(res["mode"], "split-opt")
        self.assertEqual(res["commit_sha"], COMMIT)
        self.assertEqual(res["version"], VERSION)
        self.assertEqual(set(res["targets"].keys()), set(rg.ALL_RELEASE_TARGETS))
        self.assertIn("ceiling_bytes", res["targets"]["x86_64-macos"])

        # Fails when any 1 of the 4 binaries is missing.
        for target in rg.ALL_RELEASE_TARGETS:
            with self.subTest(missing=target):
                art, _p = self._stage_raw_release(self.root / f"miss-{target}", signed_macos=False)
                (art / target / "fx").unlink()
                with self.assertRaisesRegex(rg.ReleaseGuardError, target):
                    rg.check_split_opt_release(art, COMMIT, VERSION, unsigned_macos=True)

        # Fails when any 1 of the 4 binaries is tampered.
        for target in rg.ALL_RELEASE_TARGETS:
            with self.subTest(tampered=target):
                art, _p = self._stage_raw_release(self.root / f"tamp-{target}", signed_macos=False)
                fx_path = art / target / "fx"
                fx_path.write_bytes(make_binary(target, 4096, extra=b"tampered"))
                with self.assertRaisesRegex(rg.ReleaseGuardError, "SHA-256"):
                    rg.check_split_opt_release(art, COMMIT, VERSION, unsigned_macos=True)

        # Fails when sidecar is missing, mismatched, malformed, or names the wrong file.
        for label, sidecar_content in (
            ("missing", None),
            ("mismatched", f"{'0' * 64}  fx\n"),
            ("malformed", "not-a-valid-sha-line\n"),
            ("wrong_name", f"{hashlib.sha256((artifacts / 'aarch64-linux' / 'fx').read_bytes()).hexdigest()}  other\n"),
        ):
            with self.subTest(sidecar=label):
                art, _p = self._stage_raw_release(self.root / f"sidecar-{label}", signed_macos=False)
                sha_file = art / "aarch64-linux" / "fx.sha256"
                if sidecar_content is None:
                    sha_file.unlink()
                else:
                    sha_file.write_text(sidecar_content, encoding="utf-8")
                with self.assertRaises(rg.ReleaseGuardError):
                    rg.check_split_opt_release(art, COMMIT, VERSION, unsigned_macos=True)

        # Intel ceiling enforcement and optional missing ceiling file.
        tight_ceil = self.root / "tight-ceilings.json"
        tight_ceil.write_text(json.dumps({"x86_64-macos": {"bytes": 4096}}), encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "x86_64-macos: binary size 8192 B exceeds ceiling 4096 B"):
            rg.check_split_opt_release(
                artifacts, COMMIT, VERSION, unsigned_macos=True, ceilings_path=tight_ceil
            )
        no_ceil = self.root / "missing-ceilings.json"
        ok_no_ceil = rg.check_split_opt_release(
            artifacts, COMMIT, VERSION, unsigned_macos=True, ceilings_path=no_ceil
        )
        self.assertEqual(ok_no_ceil["status"], "passed")
        self.assertNotIn("ceiling_bytes", ok_no_ceil["targets"]["x86_64-macos"])

    def test_check_split_opt_release_signed_macos_and_proofs(self) -> None:
        # Unsigned macOS must be rejected when unsigned_macos=False.
        unsigned_art, _ = self._stage_raw_release(self.root / "raw-unsigned-fail", signed_macos=False)
        with self.assertRaises(rg.ReleaseGuardError) as ctx:
            rg.check_split_opt_release(unsigned_art, COMMIT, VERSION, unsigned_macos=False)
        self.assertIn("ad-hoc signed", str(ctx.exception))

        # Signed macOS with valid signing proofs passes.
        signed_art, proofs = self._stage_raw_release(self.root / "raw-signed-ok", signed_macos=True)
        res = rg.check_split_opt_release(
            signed_art, COMMIT, VERSION, unsigned_macos=False, proofs_dir=proofs
        )
        self.assertEqual(res["status"], "passed")
        self.assertIn("pre_sign_sha256", res["targets"]["aarch64-macos"])

        # Tampered signing proof fails.
        proof_path = proofs / rg.TARGET_TO_PROOF["aarch64-macos"]
        proof_doc = json.loads(proof_path.read_text(encoding="utf-8"))
        proof_doc["pre_sign_sha256"] = "0" * 64
        proof_path.write_text(json.dumps(proof_doc), encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "pre_sign_sha256"):
            rg.check_split_opt_release(
                signed_art, COMMIT, VERSION, unsigned_macos=False, proofs_dir=proofs
            )

    def test_check_release_split_opt_mode_and_layouts(self) -> None:
        for layout in ("nested", "flat", "prefixed"):
            with self.subTest(layout=layout):
                archives, manifests, proofs, intel_sha = self._stage_packaged_release(
                    self.root / f"pkg-{layout}",
                    summary_layout=layout,
                )
                res = rg.check_release(
                    archives_dir=archives,
                    manifests_dir=manifests,
                    proofs_dir=proofs,
                    intel_sha256=intel_sha,
                    commit_sha=COMMIT,
                    version=f"v{VERSION}",
                    mode="split-opt",
                )
                self.assertEqual(res["status"], "passed")
                self.assertEqual(res["mode"], "split-opt")
                self.assertEqual(set(res["targets"].keys()), set(rg.ALL_RELEASE_TARGETS))  # type: ignore[union-attr]

        # Ambiguous summary paths fail closed.
        archives, manifests, proofs, intel_sha = self._stage_packaged_release(
            self.root / "pkg-ambig",
            summary_layout="nested",
        )
        (manifests / "aarch64-linux.summary.json").write_text(
            (manifests / "aarch64-linux" / "summary.json").read_text(encoding="utf-8"),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(rg.ReleaseGuardError, "ambiguous split-opt summary"):
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256=intel_sha,
                commit_sha=COMMIT,
                version=VERSION,
                mode="split-opt",
            )

        # CLI check-release --mode split-opt --baseline / --no-check-baseline.
        archives_b, manifests_b, proofs_b, intel_sha_b = self._stage_packaged_release(
            self.root / "pkg-bl",
            linux_size=8192,
        )
        tight = self.root / "pkg-tight.json"
        tight.write_text(
            json.dumps(
                {
                    "aarch64-linux": {"max_binary_bytes": 4096},
                    "x86_64-linux": {"max_binary_bytes": 16384},
                    "aarch64-macos": {"max_binary_bytes": 16384},
                }
            ),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(rg.ReleaseGuardError, "aarch64-linux: packaged fx size 8192 B exceeds"):
            rg.check_release(
                archives_dir=archives_b,
                manifests_dir=manifests_b,
                proofs_dir=proofs_b,
                intel_sha256=intel_sha_b,
                commit_sha=COMMIT,
                version=VERSION,
                mode="split-opt",
                baseline_path=tight,
            )
        buf = io.StringIO()
        with contextlib.redirect_stdout(buf):
            rc = rg.main(
                [
                    "check-release",
                    "--mode",
                    "split-opt",
                    "--archives-dir",
                    str(archives_b),
                    "--manifests-dir",
                    str(manifests_b),
                    "--proofs-dir",
                    str(proofs_b),
                    "--intel-sha256",
                    intel_sha_b,
                    "--commit",
                    COMMIT,
                    "--version-file",
                    str(self.version_file),
                    "--baseline",
                    str(tight),
                    "--no-check-baseline",
                    "--json",
                ]
            )
        self.assertEqual(rc, 0)
        self.assertEqual(json.loads(buf.getvalue())["status"], "passed")

    def test_split_opt_paths_never_call_pgso_modules_or_need_corpus(self) -> None:
        spath, bpath, _data = self._write_candidate(self.root / "nopgso-cand", "aarch64-linux")
        unsigned_art, _ = self._stage_raw_release(self.root / "nopgso-unsigned", signed_macos=False)
        signed_art, signed_proofs = self._stage_raw_release(self.root / "nopgso-signed", signed_macos=True)
        archives, manifests, proofs, intel_sha = self._stage_packaged_release(self.root / "nopgso-pkg")
        mac_signed = make_binary("aarch64-macos", 4240, signature="developer_id")
        mac_signed_path = self.root / "nopgso-mac-signed"
        mac_signed_path.write_bytes(mac_signed)
        mac_arc_path = self.root / "nopgso-mac.tar.gz"
        write_tarball(mac_arc_path, mac_signed)

        with self._forbidden_pgso_patches():
            c_res = rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION)
            self.assertEqual(c_res["status"], "passed")

            cc_res = rg.check_candidate(
                manifest_path=spath,
                binary_path=bpath,
                target="aarch64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                mode="split-opt",
            )
            self.assertEqual(cc_res["status"], "passed")

            cb_res = rg.check_binary_only(binary_path=bpath, target="aarch64-linux")
            self.assertEqual(cb_res["status"], "passed")

            wp_res = rg.write_signing_proof(
                target="aarch64-macos",
                pre_sign_sha256="1" * 64,
                pre_sign_size=4096,
                binary_path=mac_signed_path,
                archive_path=mac_arc_path,
                output_path=self.root / "nopgso-proof" / "proof.json",
            )
            self.assertEqual(wp_res["target"], "aarch64-macos")

            ru_res = rg.check_split_opt_release(unsigned_art, COMMIT, VERSION, unsigned_macos=True)
            self.assertEqual(ru_res["status"], "passed")

            rs_res = rg.check_split_opt_release(
                signed_art, COMMIT, VERSION, unsigned_macos=False, proofs_dir=signed_proofs
            )
            self.assertEqual(rs_res["status"], "passed")

            cr_res = rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256=intel_sha,
                commit_sha=COMMIT,
                version=VERSION,
                mode="split-opt",
            )
            self.assertEqual(cr_res["status"], "passed")


if __name__ == "__main__":
    unittest.main()
