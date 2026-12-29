"""Unit and workflow tests for scripts/release_guard.py."""

from __future__ import annotations

import contextlib
import copy
import dataclasses
import hashlib
import io
import json
import pathlib
import struct
import tarfile
import tempfile
import unittest
from collections.abc import Sequence
from unittest import mock

from scripts import release_guard as rg
from scripts.pgso import model, platforms, qualify, toolchain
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


_REAL_CORPUS = rg.pgso_corpus.load_corpus(rg.DEFAULT_CORPUS, repo_root=REPO_ROOT)
_REAL_TRAINING_SCENARIOS = tuple(s.name for s in _REAL_CORPUS.scenarios)
_REAL_CANDIDATE_SCENARIOS = tuple(s.name for s in _REAL_CORPUS.candidate_scenarios)


def make_measurement_dict(name: str, *, phase: str, passed: bool = True) -> dict[str, object]:
    min_samples, max_reg = rg._workload_limits(phase, name)
    ctrl = [0.01] * min_samples
    cand = [0.01 if passed else 0.02] * min_samples
    comp = qualify.compare_samples(ctrl, cand, minimum_samples=min_samples, maximum_regression=max_reg)
    return dataclasses.asdict(
        qualify.MeasurementResult(
            name=name,
            argv=(),
            requested_samples=min_samples,
            control_samples=tuple(ctrl),
            candidate_samples=tuple(cand),
            control_failures=0,
            candidate_failures=0,
            errors=(),
            comparison=comp,
            passed=comp.passed,
        )
    )


def make_manifest(
    *,
    target: str,
    binary: bytes,
    corpus_sha: str,
    commit: str = COMMIT,
    version: str = VERSION,
    eligible: bool = True,
    channel: str = "stable",
    warnings: int = 0,
    extra_evidence: dict[str, object] | None = None,
) -> dict[str, object]:
    ceiling = platforms.for_target(target).SIZE_CEILING_MIB
    size_ev = dataclasses.asdict(model.size_gate(len(binary), ceiling))
    startup = [make_measurement_dict(f"startup-{name}", phase="startup") for name, _ in qualify.STARTUP_COMMANDS]
    heavy = [make_measurement_dict(w.name, phase="heavy_workloads") for plan in qualify.BENCHMARK_PLANS for w in plan.workloads]
    interactive = [
        make_measurement_dict(name, phase="interactive_workloads")
        for name in rg.FAST_INTERACTIVE_WORKLOADS
    ]
    interactive_aa = {
        name: {
            "samples": rg.FAST_FIRST_FRAME_RUNS if name in ("ff-bare", "ff-pop") else rg.FAST_ASK_ROUNDS,
            "p50_change": 0.0,
            "p95_change": 0.0,
        }
        for name in rg.FAST_INTERACTIVE_WORKLOADS
    }
    training_results = [{"name": s, "status": "passed"} for s in _REAL_TRAINING_SCENARIOS]
    candidate_results = [{"name": s, "status": "passed"} for s in _REAL_CANDIDATE_SCENARIOS]
    evidence: dict[str, object] = {
        "identity": {
            "source_sha": commit,
            "target": target,
            "host_arch": platforms.for_target(target).HOST_ARCH,
            "zig_version": toolchain.REQUIRED_ZIG_VERSION,
            "llvm_version": toolchain.REQUIRED_LLVM_VERSION,
            "bitcode_sha256": "b" * 64,
            "corpus_sha256": corpus_sha,
            "update_channel": channel,
            "generation_flags": [],
        },
        "runtime": {},
        "artifacts": {
            "warnings": warnings,
            "control": {
                "sha256": "a" * 64,
                "size_bytes": len(binary) + 1024,
            },
            "candidate": {
                "version": version,
                "sha256": hashlib.sha256(binary).hexdigest(),
                "size": size_ev,
            },
        },
        "profile": {"sha256": "c" * 64, "size_bytes": 128, "merged_raw_profiles": 1},
        "corpus": {
            "manifest_sha256": corpus_sha,
            "training": {"passed": len(training_results), "failed": 0, "skipped": 0, "results": list(training_results)},
            "candidate": {"passed": len(candidate_results), "failed": 0, "skipped": 0, "results": list(candidate_results)},
        },
        "startup": startup,
        "heavy_workloads": heavy,
        "interactive_workloads": interactive,
        "aa_noise": {"interactive": interactive_aa},
    }
    if extra_evidence:
        evidence.update(extra_evidence)
    return {
        "schema_version": 1,
        "command": "distributed",
        "status": "passed",
        "stage": "complete",
        "eligible": eligible,
        "error": None,
        "evidence": evidence,
    }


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


def stage_good_release(
    root: pathlib.Path,
    *,
    corpus_path: pathlib.Path,
    arm64_pre_size: int = 4096,
    arm64_sign_delta: int = 144,
    tar_prefix: str = "",
    sha_sep: str = "  ",
    upper_sha: bool = False,
    extra_evidence: dict[str, object] | None = None,
) -> tuple[pathlib.Path, pathlib.Path, pathlib.Path, str]:
    archives = root / "archives"
    manifests = root / "manifests"
    proofs = root / "proofs"
    archives.mkdir()
    manifests.mkdir()
    proofs.mkdir()
    corpus_sha = model.read_sha256(corpus_path, "corpus")

    for target in ("aarch64-linux", "x86_64-linux"):
        fx = make_binary(target, 4096, strip_sections=(target == "aarch64-linux"))
        m = make_manifest(target=target, binary=fx, corpus_sha=corpus_sha, extra_evidence=extra_evidence)
        (manifests / target).mkdir()
        (manifests / target / "manifest.json").write_text(json.dumps(m), encoding="utf-8")
        write_tarball(archives / rg.TARGET_TO_ARCHIVE[target], fx, prefix=tar_prefix, sha_sep=sha_sep, upper_sha=upper_sha)

    mac_pre = make_binary("aarch64-macos", arm64_pre_size, signature="adhoc")
    mac_m = make_manifest(target="aarch64-macos", binary=mac_pre, corpus_sha=corpus_sha, extra_evidence=extra_evidence)
    (manifests / "aarch64-macos").mkdir()
    (manifests / "aarch64-macos" / "manifest.json").write_text(json.dumps(mac_m), encoding="utf-8")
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
        self.corpus = self.root / "corpus.json"
        self.corpus.write_text('{"version": 1}\n', encoding="utf-8")

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def test_good_release_passes_with_v_prefix_or_bare_semver(self) -> None:
        archives, manifests, proofs, intel_sha = stage_good_release(self.root, corpus_path=self.corpus)
        for ver in (f"v{VERSION}", VERSION):
            with self.subTest(version=ver):
                res = rg.check_release(
                    archives_dir=archives,
                    manifests_dir=manifests,
                    proofs_dir=proofs,
                    intel_sha256=intel_sha,
                    commit_sha=COMMIT,
                    version=ver,
                    corpus_path=self.corpus,
                )
                self.assertEqual(res["status"], "passed")
                self.assertEqual(res["version"], VERSION)

    def test_good_release_tolerates_signing_overhead_at_headroom_boundary_and_small_shrink(self) -> None:
        ceiling_bytes = int(platforms.for_target("aarch64-macos").SIZE_CEILING_MIB * model.MIB)
        headroom_bytes = int(model.PREFERRED_HEADROOM_MIB * model.MIB)
        exact_boundary = ceiling_bytes - headroom_bytes
        for label, pre_size, delta in (
            ("v0.0.21 measured +144B", exact_boundary, 144),
            ("growth at headroom boundary +200KiB", exact_boundary, 200 * 1024),
            ("page-size shrink -16KiB", exact_boundary, -16 * 1024),
        ):
            with self.subTest(label=label):
                case_root = self.root / label.replace(" ", "_")
                case_root.mkdir()
                archives, manifests, proofs, intel_sha = stage_good_release(
                    case_root,
                    corpus_path=self.corpus,
                    arm64_pre_size=pre_size,
                    arm64_sign_delta=delta,
                )
                res = rg.check_release(
                    archives_dir=archives,
                    manifests_dir=manifests,
                    proofs_dir=proofs,
                    intel_sha256=intel_sha,
                    commit_sha=COMMIT,
                    version=f"v{VERSION}",
                    corpus_path=self.corpus,
                    binary_ratchet_path=None,
                )
                self.assertEqual(res["status"], "passed")

    def test_good_release_tolerates_dot_slash_tar_prefix_sha_formats_and_future_evidence_keys(self) -> None:
        extra = {
            "differential": {"status": "passed", "failed": 0},
            "unit_tests": {"status": "passed", "failed": 0},
            "future_gate": {"ok": True},
        }
        archives, manifests, proofs, intel_sha = stage_good_release(
            self.root,
            corpus_path=self.corpus,
            tar_prefix="./",
            sha_sep=" *",
            upper_sha=True,
            extra_evidence=extra,
        )
        res = rg.check_release(
            archives_dir=archives,
            manifests_dir=manifests,
            proofs_dir=proofs,
            intel_sha256=intel_sha,
            commit_sha=COMMIT,
            version=f"v{VERSION}",
            corpus_path=self.corpus,
        )
        self.assertEqual(res["status"], "passed")

    def test_dynamic_ceiling_change_is_respected(self) -> None:
        # A candidate 1 MiB above the old ceiling passes when the platform ceiling rises.
        big_size = int(9.5 * model.MIB)
        fx = make_binary("aarch64-linux", big_size)
        fake_platform = dataclasses.replace(platforms.for_target("aarch64-linux"), SIZE_CEILING_MIB=10.5)
        with mock.patch.object(platforms, "for_target", return_value=fake_platform):
            m = make_manifest(target="aarch64-linux", binary=fx, corpus_sha=model.read_sha256(self.corpus, "c"))
            mpath = self.root / "manifest.json"
            bpath = self.root / "fx"
            mpath.write_text(json.dumps(m), encoding="utf-8")
            bpath.write_bytes(fx)
            res = rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
            )
            self.assertEqual(res["size_bytes"], big_size)

    def test_rejects_v0_0_21_style_plain_release_safe_linux_binaries(self) -> None:
        archives, manifests, proofs, intel_sha = stage_good_release(self.root, corpus_path=self.corpus)
        # Replace Linux arm64 with a 15 MiB plain ReleaseSafe binary and delete x86_64 manifest + 18 MiB binary.
        plain_arm64 = make_binary("aarch64-linux", int(15.0 * model.MIB))
        write_tarball(archives / "fx-linux-aarch64.tar.gz", plain_arm64)
        plain_x64 = make_binary("x86_64-linux", int(18.0 * model.MIB))
        write_tarball(archives / "fx-linux-x86_64.tar.gz", plain_x64)
        (manifests / "x86_64-linux" / "manifest.json").unlink()

        with self.assertRaises(rg.ReleaseGuardError) as ctx:
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256=intel_sha,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
                corpus_path=self.corpus,
            )
        msg = str(ctx.exception)
        self.assertIn("exceeds 9.000 MiB ceiling", msg)
        self.assertIn("exceeds 11.500 MiB ceiling", msg)
        self.assertIn("missing qualified PGSO manifest", msg)
        self.assertIn("packaged fx SHA-256", msg)

    def test_rejects_manifest_identity_and_qualification_mismatches(self) -> None:
        corpus_sha = model.read_sha256(self.corpus, "c")
        fx = make_binary("aarch64-linux", 4096)
        bpath = self.root / "fx"
        bpath.write_bytes(fx)
        mpath = self.root / "manifest.json"

        cases = [
            ("wrong commit", dict(commit="f" * 40)),
            ("dev channel", dict(channel="dev")),
            ("not eligible", dict(eligible=False)),
            ("wrong version", dict(version="0.0.99")),
            ("warnings present", dict(warnings=1)),
            ("failed differential", dict(extra_evidence={"differential": {"status": "failed", "failed": 1}})),
            ("failed unit_tests", dict(extra_evidence={"unit_tests": {"status": "failed", "failed": 2}})),
        ]
        for name, kwargs in cases:
            with self.subTest(case=name):
                m = make_manifest(target="aarch64-linux", binary=fx, corpus_sha=corpus_sha, **kwargs)
                mpath.write_text(json.dumps(m), encoding="utf-8")
                with self.assertRaises(rg.ReleaseGuardError):
                    rg.check_candidate(
                        manifest_path=mpath,
                        binary_path=bpath,
                        target="aarch64-linux",
                        commit_sha=COMMIT,
                        version=VERSION,
                        corpus_path=self.corpus,
                    )

    def test_rejects_profile_sections_wrong_arch_and_experimental_markers(self) -> None:
        self.assertTrue(rg.check_binary_format(make_binary("aarch64-linux", sections=("__llvm_prf_cnts",)), "aarch64-linux", "elf"))
        self.assertTrue(rg.check_binary_format(make_binary("aarch64-macos", sections=("__llvm_prf_data",)), "aarch64-macos", "macho"))
        self.assertTrue(rg.check_binary_format(make_binary("x86_64-linux"), "aarch64-linux", "wrong-elf-arch"))
        self.assertTrue(rg.check_binary_format(make_binary("x86_64-macos"), "aarch64-macos", "wrong-macho-arch"))
        self.assertTrue(rg.check_binary_format(make_binary("aarch64-linux", extra=b"experimental."), "aarch64-linux", "marker"))

    def test_rejects_tampered_sha_missing_archive_and_bad_macos_proof(self) -> None:
        archives, manifests, proofs, intel_sha = stage_good_release(self.root, corpus_path=self.corpus)
        # Tamper Intel pre-sign SHA expected from build job.
        with self.assertRaises(rg.ReleaseGuardError):
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256="0" * 64,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
                corpus_path=self.corpus,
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
                corpus_path=self.corpus,
            )

    def test_check_binary_only_enforces_pgso_ceiling_and_sha(self) -> None:
        good = make_binary("aarch64-macos", 4096)
        bpath = self.root / "mac-arm64"
        bpath.write_bytes(good)
        sha = hashlib.sha256(good).hexdigest()
        self.assertEqual(rg.check_binary_only(binary_path=bpath, target="aarch64-macos", expected_sha256=sha)["status"], "passed")
        bpath.write_bytes(make_binary("aarch64-macos", int(14.5 * model.MIB)))
        with self.assertRaisesRegex(rg.ReleaseGuardError, "exceeds 8.750 MiB ceiling"):
            rg.check_binary_only(binary_path=bpath, target="aarch64-macos")

    def test_check_candidate_and_check_binary_only_accept_adhoc_macos_candidates(self) -> None:
        corpus_sha = model.read_sha256(self.corpus, "c")
        adhoc_arm64 = make_binary("aarch64-macos", 4096, signature="adhoc")
        bpath = self.root / "fx-arm64-adhoc"
        bpath.write_bytes(adhoc_arm64)
        mpath = self.root / "manifest.json"
        m = make_manifest(target="aarch64-macos", binary=adhoc_arm64, corpus_sha=corpus_sha)
        mpath.write_text(json.dumps(m), encoding="utf-8")

        cand_res = rg.check_candidate(
            manifest_path=mpath,
            binary_path=bpath,
            target="aarch64-macos",
            commit_sha=COMMIT,
            version=VERSION,
            corpus_path=self.corpus,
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

    def test_write_signing_proof_rejects_unsigned_adhoc_malformed_and_unchanged_macos_binaries(self) -> None:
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

            # Even a Developer ID signed binary must differ from pre_sign_sha256.
            dev_signed = make_binary(target, 4240, signature="developer_id")
            dev_sha = hashlib.sha256(dev_signed).hexdigest()
            bpath = self.root / f"{target}-unchanged"
            bpath.write_bytes(dev_signed)
            apath = self.root / f"{target}-unchanged.tar.gz"
            write_tarball(apath, dev_signed)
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
            for mode, pattern in (("none", "LC_CODE_SIGNATURE"), ("adhoc", "CS_ADHOC")):
                for with_proofs in (False, True):
                    with self.subTest(target=target, mode=mode, with_proofs=with_proofs):
                        case_root = self.root / f"sig-{target}-{mode}-{with_proofs}"
                        case_root.mkdir()
                        archives, manifests, proofs, intel_sha = stage_good_release(case_root, corpus_path=self.corpus)
                        bad_size = 4096 + 144 if target == "aarch64-macos" else 8192 + 256
                        bad_bin = make_binary(target, bad_size, signature=mode)
                        archive_path = archives / rg.TARGET_TO_ARCHIVE[target]
                        archive_sha = write_tarball(archive_path, bad_bin)
                        if with_proofs:
                            # Forge a matching signing proof to prove check_release inspects the Mach-O itself.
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
                                corpus_path=self.corpus,
                            )

            # Reject a forged proof where pre_sign_sha256 == post_sign_sha256.
            with self.subTest(target=target, case="proof_pre_equals_post"):
                case_root = self.root / f"same-sha-{target}"
                case_root.mkdir()
                archives, manifests, proofs, intel_sha = stage_good_release(case_root, corpus_path=self.corpus)
                proof_path = proofs / rg.TARGET_TO_PROOF[target]
                proof = json.loads(proof_path.read_text(encoding="utf-8"))
                proof["pre_sign_sha256"] = proof["post_sign_sha256"]
                proof_path.write_text(json.dumps(proof), encoding="utf-8")
                if target == "aarch64-macos":
                    mpath = manifests / "aarch64-macos" / "manifest.json"
                    m = json.loads(mpath.read_text(encoding="utf-8"))
                    m["evidence"]["artifacts"]["candidate"]["sha256"] = proof["post_sign_sha256"]
                    mpath.write_text(json.dumps(m), encoding="utf-8")
                effective_intel_sha = proof["post_sign_sha256"] if target == "x86_64-macos" else intel_sha
                with self.assertRaisesRegex(rg.ReleaseGuardError, "pre_sign_sha256|pre-sign"):
                    rg.check_release(
                        archives_dir=archives,
                        manifests_dir=manifests,
                        proofs_dir=proofs,
                        intel_sha256=effective_intel_sha,
                        commit_sha=COMMIT,
                        version=f"v{VERSION}",
                        corpus_path=self.corpus,
                    )

    def test_rejects_malformed_corpus_results_entries_without_attribute_error(self) -> None:
        corpus_sha = model.read_sha256(self.corpus, "c")
        fx = make_binary("aarch64-linux", 4096)
        bpath = self.root / "fx"
        bpath.write_bytes(fx)
        mpath = self.root / "manifest.json"

        for phase in ("training", "candidate"):
            for bad_entry in (None, "direct-help", 42, ["direct-help"]):
                with self.subTest(phase=phase, entry=bad_entry):
                    m = make_manifest(target="aarch64-linux", binary=fx, corpus_sha=corpus_sha)
                    m["evidence"]["corpus"][phase]["results"] = [bad_entry]
                    mpath.write_text(json.dumps(m), encoding="utf-8")
                    with self.assertRaises(rg.ReleaseGuardError):
                        rg.check_candidate(
                            manifest_path=mpath,
                            binary_path=bpath,
                            target="aarch64-linux",
                            commit_sha=COMMIT,
                            version=VERSION,
                            corpus_path=self.corpus,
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
        corpus_sha = model.read_sha256(self.corpus, "c")
        fx = make_binary("aarch64-linux", 4096)
        bpath = self.root / "fx"
        bpath.write_bytes(fx)
        mpath = self.root / "manifest.json"

        def mutate_manifest(key_path: tuple[str, ...], value: object) -> dict[str, object]:
            m = make_manifest(target="aarch64-linux", binary=fx, corpus_sha=corpus_sha)
            cur: dict[str, object] = m
            for key in key_path[:-1]:
                cur = cur[key]  # type: ignore[assignment]
            cur[key_path[-1]] = value
            return m

        bool_manifest_cases = [
            ("schema_version=True", ("schema_version",), True),
            ("warnings=False", ("evidence", "artifacts", "warnings"), False),
            ("training.passed=True", ("evidence", "corpus", "training", "passed"), True),
            ("training.failed=False", ("evidence", "corpus", "training", "failed"), False),
            ("training.skipped=False", ("evidence", "corpus", "training", "skipped"), False),
            ("candidate.failed=False", ("evidence", "corpus", "candidate", "failed"), False),
            ("candidate.skipped=False", ("evidence", "corpus", "candidate", "skipped"), False),
            ("differential.failed=False", ("evidence", "differential"), {"status": "passed", "failed": False}),
            ("unit_tests.failed=False", ("evidence", "unit_tests"), {"status": "passed", "failed": False}),
        ]
        for label, key_path, val in bool_manifest_cases:
            with self.subTest(case=label):
                m = mutate_manifest(key_path, val)
                mpath.write_text(json.dumps(m), encoding="utf-8")
                with self.assertRaises(rg.ReleaseGuardError):
                    rg.check_candidate(
                        manifest_path=mpath,
                        binary_path=bpath,
                        target="aarch64-linux",
                        commit_sha=COMMIT,
                        version=VERSION,
                        corpus_path=self.corpus,
                    )

        # Signing proof bool fields must also be rejected.
        for field in ("schema_version", "pre_sign_size_bytes", "post_sign_size_bytes"):
            with self.subTest(proof_field=field):
                case_root = self.root / f"proof-bool-{field}"
                case_root.mkdir()
                archives, manifests, proofs, intel_sha = stage_good_release(case_root, corpus_path=self.corpus)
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
                        corpus_path=self.corpus,
                    )

        # write_signing_proof rejects bool pre_sign_size.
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
        archives, manifests, proofs, intel_sha = stage_good_release(self.root, corpus_path=self.corpus)
        (archives / "fx-windows-x86_64.tar.gz.sha256").write_text(f"{'0' * 64}  fx-windows-x86_64.tar.gz\n", encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "unexpected release checksum files"):
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256=intel_sha,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
                corpus_path=self.corpus,
            )


class ReleaseGuardWorkflowWiringTests(unittest.TestCase):
    def _assert_release_workflow_guarded(
        self,
        path: pathlib.Path,
        arm64_linux_job: str,
        x64_linux_job: str,
        arm64_macos_job: str,
    ) -> None:
        text = path.read_text(encoding="utf-8")

        pkg = workflow_job(text, "package-linux")
        self.assertIn("python3 -m scripts.release_guard check-candidate", pkg)
        self.assertLess(pkg.index("scripts.release_guard check-candidate"), pkg.index("tar -czf"))

        if "sign-macos-arm64:" in text and "sign-macos-x86_64:" in text:
            sign_arm64 = workflow_job(text, "sign-macos-arm64")
            sign_x64 = workflow_job(text, "sign-macos-x86_64")
            self.assertIn("python3 -m scripts.release_guard check-candidate", sign_arm64)
            self.assertLess(
                sign_arm64.index("scripts.release_guard check-candidate"),
                sign_arm64.index('scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/fx-pgso-aggregate/candidate/fx"'),
            )
            self.assertIn("release-proof-macos-x86_64", sign_x64)
            self.assertIn("release-proof-macos-aarch64", sign_arm64)
        else:
            sign = workflow_job(text, "sign-macos")
            self.assertIn("python3 -m scripts.release_guard check-candidate", sign)
            self.assertLess(
                sign.index("scripts.release_guard check-candidate"),
                sign.index('scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/fx-pgso-aggregate/candidate/fx"'),
            )
            self.assertIn("release-proof-macos-x86_64", sign)
            self.assertIn("release-proof-macos-aarch64", sign)

        verify_text = workflow_job(text, "verify-release")
        self.assertIn("needs.check-version.outputs.needed == 'true'", verify_text)
        self.assertIn("actions: read", verify_text)
        self.assertIn("contents: read", verify_text)
        self.assertNotIn("contents: write", verify_text)
        self.assertIn(f"needs.{arm64_linux_job}.outputs.artifact-id", verify_text)
        self.assertIn(f"needs.{x64_linux_job}.outputs.artifact-id", verify_text)
        self.assertIn(f"needs.{arm64_macos_job}.outputs.artifact-id", verify_text)
        self.assertIn("python3 -m scripts.release_guard check-release", verify_text)
        self.assertIn("--proofs-dir", verify_text)
        self.assertIn("--intel-sha256", verify_text)

        rel_text = workflow_job(text, "release")
        self.assertIn("verify-release", rel_text.splitlines()[0])
        self.assertIn("actions: read", rel_text)
        guard_pos = rel_text.index("python3 -m scripts.release_guard check-release")
        self.assertLess(guard_pos, rel_text.index("Create git tag"))
        self.assertLess(guard_pos, rel_text.index("Create GitHub Release"))
        self.assertLess(guard_pos, rel_text.index("Publish to CDN"))

    def test_release_yml_is_guarded(self) -> None:
        self._assert_release_workflow_guarded(
            RELEASE_PATH,
            "build-linux-aarch64",
            "build-linux-x86_64",
            "build-macos-arm64",
        )
        text = RELEASE_PATH.read_text(encoding="utf-8")
        for fast_job, target in (
            ("build-linux-aarch64-fast", "aarch64-linux"),
            ("build-linux-x86_64-fast", "x86_64-linux"),
            ("build-macos-arm64-fast", "aarch64-macos"),
        ):
            with self.subTest(fast_job=fast_job):
                job = workflow_job(text, fast_job)
                self.assertIn("python3 -m scripts.pgso train", job)
                self.assertIn("python3 -m scripts.release_guard fast-verify", job)
                self.assertIn(f"--target {target}", job)
                self.assertLess(job.index("scripts.pgso train"), job.index("scripts.release_guard fast-verify"))
                self.assertLess(job.index("scripts.release_guard fast-verify"), job.index("Upload fast PGSO evidence"))
        verify_text = workflow_job(text, "verify-release")
        for fast_job in ("build-linux-aarch64-fast", "build-linux-x86_64-fast", "build-macos-arm64-fast"):
            self.assertIn(f"needs.{fast_job}.outputs.artifact-id", verify_text)
        self.assertIn('--mode "$PGSO_MODE"', verify_text)
        self.assertIn('--mode "$PGSO_MODE"', workflow_job(text, "release"))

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


class FastReleaseGuardTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="fx-fast-release-guard-")
        self.root = pathlib.Path(self._tmp.name)
        self.corpus = self.root / "corpus.json"
        self.corpus.write_text('{"version": 1}\n', encoding="utf-8")
        self.corpus_sha = model.read_sha256(self.corpus, "test corpus")

    def tearDown(self) -> None:
        self._tmp.cleanup()

    def _make_supplements(self) -> dict[str, object]:
        return {
            plan.selector: {
                "profile_module": plan.profile_module,
                "bitcode_sha256": "1" * 64,
                "merged_raw_profiles": 2,
                "benchmark_profile_sha256": "2" * 64,
                "candidate_profile_sha256": "3" * 64,
                "mapped_profile_sha256": "4" * 64,
                "mapped_compatible_functions": 10,
                "mapped_counter_total": 1000,
                "control_sha256": "5" * 64,
                "candidate_sha256": "6" * 64,
                "supplement_sha256": "7" * 64,
                "normalized_counter_total": 500,
                "functions": {"core.workspace.file_index.scan": "speed"},
                "benchmark_functions": {"core.workspace.file_index.scan": "speed"},
                "supplement_function_names": ["fx;core.workspace.file_index.scan"],
                "supplement_source_function_names": [f"{plan.profile_module};core.workspace.file_index.scan"],
            }
            for plan in qualify.BENCHMARK_PLANS
        }

    def _make_interactive_results(self, *, passed: bool = True) -> list[dict[str, object]]:
        return [
            make_measurement_dict(name, phase="interactive_workloads", passed=passed)
            for name in rg.FAST_INTERACTIVE_WORKLOADS
        ]

    def _make_aa_noise(self) -> dict[str, dict[str, dict[str, object]]]:
        return {
            "startup": {
                f"startup-{name}": {"samples": rg.FAST_STARTUP_AA_SAMPLES, "p50_change": 0.0, "p95_change": 0.0}
                for name, _ in qualify.STARTUP_COMMANDS
            },
            "heavy_workloads": {
                w.name: {"samples": rg.FAST_HEAVY_AA_SAMPLES, "p50_change": 0.0, "p95_change": 0.0}
                for p in qualify.BENCHMARK_PLANS
                for w in p.workloads
            },
            "interactive": {
                name: {
                    "samples": rg.FAST_FIRST_FRAME_RUNS if name in ("ff-bare", "ff-pop") else rg.FAST_ASK_ROUNDS,
                    "p50_change": 0.0,
                    "p95_change": 0.0,
                }
                for name in rg.FAST_INTERACTIVE_WORKLOADS
            },
        }

    def _make_differential_evidence(
        self,
        *,
        scenarios: Sequence[str] = _REAL_TRAINING_SCENARIOS,
        failed: int = 0,
        mismatches: int = 0,
    ) -> dict[str, object]:
        return {
            "status": "passed" if (failed == 0 and mismatches == 0) else "failed",
            "passed": len(scenarios),
            "failed": failed,
            "mismatches": mismatches,
            "results": [{"name": name, "status": "passed", "mismatches": []} for name in scenarios],
        }

    def _make_fast_manifest(self, *, target: str, binary: bytes) -> dict[str, object]:
        m = make_manifest(target=target, binary=binary, corpus_sha=self.corpus_sha, eligible=False)
        m["command"] = "fast-train"
        m["fast_release"] = True
        ev = m["evidence"]
        assert isinstance(ev, dict)
        corpus_ev = ev["corpus"]
        assert isinstance(corpus_ev, dict)
        fast_results = [{"name": s, "status": "passed"} for s in _REAL_TRAINING_SCENARIOS]
        corpus_ev["candidate"] = {"passed": len(fast_results), "failed": 0, "skipped": 0, "results": list(fast_results)}
        profile = ev["profile"]
        assert isinstance(profile, dict)
        profile["supplements"] = self._make_supplements()
        ev["interactive_workloads"] = self._make_interactive_results(passed=True)
        ev["differential"] = self._make_differential_evidence()
        ev["aa_noise"] = self._make_aa_noise()
        return m

    def test_fast_manifest_passes_fast_mode_and_fails_full_mode(self) -> None:
        binary = make_binary("aarch64-linux", 4096)
        bpath = self.root / "fx"
        bpath.write_bytes(binary)
        mpath = self.root / "manifest.json"
        mpath.write_text(json.dumps(self._make_fast_manifest(target="aarch64-linux", binary=binary)), encoding="utf-8")

        res = rg.check_candidate(
            manifest_path=mpath,
            binary_path=bpath,
            target="aarch64-linux",
            commit_sha=COMMIT,
            version=VERSION,
            corpus_path=self.corpus,
            mode="fast",
        )
        self.assertEqual("fast", res["mode"])
        with self.assertRaisesRegex(rg.ReleaseGuardError, "unsupported command|eligible"):
            rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
                mode="full",
            )

    def test_fast_mode_rejects_missing_benchmark_supplements_or_corpus_failure(self) -> None:
        binary = make_binary("aarch64-macos", 4096, signature="adhoc")
        bpath = self.root / "fx"
        bpath.write_bytes(binary)
        mpath = self.root / "manifest.json"

        m_no_supp = self._make_fast_manifest(target="aarch64-macos", binary=binary)
        m_no_supp["evidence"]["profile"]["supplements"].pop(qualify.BENCHMARK_PLANS[0].selector)  # type: ignore[index]
        mpath.write_text(json.dumps(m_no_supp), encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "profile supplements"):
            rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-macos",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
                mode="fast",
            )

        # Empty or fake supplement entries must fail closed.
        for bad_label, mutate in (
            ("empty dict", lambda s: s.clear()),
            ("bad profile_module", lambda s: s.__setitem__("profile_module", "wrong")),
            ("bad sha256", lambda s: s.__setitem__("supplement_sha256", "not-a-sha")),
            ("zero counter", lambda s: s.__setitem__("normalized_counter_total", 0)),
            ("bool counter", lambda s: s.__setitem__("mapped_compatible_functions", True)),
            ("minsize function", lambda s: s.__setitem__("functions", {"f": "minsize"})),
            ("empty function names", lambda s: s.__setitem__("supplement_function_names", [])),
        ):
            with self.subTest(bad_supplement=bad_label):
                m_bad = self._make_fast_manifest(target="aarch64-macos", binary=binary)
                mutate(m_bad["evidence"]["profile"]["supplements"][qualify.BENCHMARK_PLANS[0].selector])  # type: ignore[index]
                mpath.write_text(json.dumps(m_bad), encoding="utf-8")
                with self.assertRaisesRegex(rg.ReleaseGuardError, "profile supplement"):
                    rg.check_candidate(
                        manifest_path=mpath,
                        binary_path=bpath,
                        target="aarch64-macos",
                        commit_sha=COMMIT,
                        version=VERSION,
                        corpus_path=self.corpus,
                        mode="fast",
                    )

        m_fail = self._make_fast_manifest(target="aarch64-macos", binary=binary)
        m_fail["evidence"]["corpus"]["candidate"]["failed"] = 1  # type: ignore[index]
        mpath.write_text(json.dumps(m_fail), encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "corpus.candidate.failed"):
            rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-macos",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
                mode="fast",
            )

        # Fast manifests must enforce startup, heavy_workloads, interactive_workloads, and differential.
        for missing_section in ("startup", "heavy_workloads", "interactive_workloads", "differential"):
            with self.subTest(missing_section=missing_section):
                m_miss = self._make_fast_manifest(target="aarch64-macos", binary=binary)
                m_miss["evidence"].pop(missing_section, None)  # type: ignore[index]
                mpath.write_text(json.dumps(m_miss), encoding="utf-8")
                with self.assertRaisesRegex(rg.ReleaseGuardError, missing_section):
                    rg.check_candidate(
                        manifest_path=mpath,
                        binary_path=bpath,
                        target="aarch64-macos",
                        commit_sha=COMMIT,
                        version=VERSION,
                        corpus_path=self.corpus,
                        mode="fast",
                    )

        m_diff_fail = self._make_fast_manifest(target="aarch64-macos", binary=binary)
        m_diff_fail["evidence"]["differential"]["mismatches"] = 1  # type: ignore[index]
        mpath.write_text(json.dumps(m_diff_fail), encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "differential"):
            rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-macos",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
                mode="fast",
            )

    def test_binary_size_ratchet_enforces_no_growth_limit(self) -> None:
        ratchet_data = json.loads(rg.DEFAULT_BINARY_RATCHET.read_text(encoding="utf-8"))
        self.assertEqual("no-growth from 0.0.22", ratchet_data["baseline_release"])
        # Decision 119 pins only aarch64-macos binary size (<= max_bytes) while
        # keeping the JSON format extensible to other targets later.
        self.assertEqual(["aarch64-macos"], sorted(ratchet_data["binaries"].keys()))
        max_bytes = ratchet_data["binaries"]["aarch64-macos"]
        self.assertIsInstance(max_bytes, int)
        self.assertGreater(max_bytes, 0)

        # Real file at exact max_bytes passes (<= semantics); +1 B fails.
        at_limit = self.root / "fx-at-limit"
        at_limit.write_bytes(b"\x00" * max_bytes)
        ok = rg.check_binary_ratchet(at_limit, "aarch64-macos")
        self.assertEqual("passed", ok["status"])
        self.assertEqual(max_bytes, ok["size_bytes"])
        self.assertEqual(max_bytes, ok["max_bytes"])
        self.assertEqual(max_bytes, ok["max_allowed_bytes"])
        self.assertEqual(0, ok["headroom_bytes"])

        over_by_one = self.root / "fx-over-by-one"
        over_by_one.write_bytes(b"\x00" * (max_bytes + 1))
        with self.assertRaisesRegex(
            rg.ReleaseGuardError,
            rf"aarch64-macos.*{max_bytes + 1:,} B.*exceeds no-growth from 0\.0\.22 ratchet {max_bytes:,} B \(\+1 B\)",
        ):
            rg.check_binary_ratchet(over_by_one, "aarch64-macos")

        # Pre-sign check reserves 16 KiB signing margin so signed binary stays <= max_bytes.
        pre_max = max_bytes - rg.MACOS_PRE_SIGN_RATCHET_MARGIN_BYTES
        pre_ok = self.root / "fx-presign-ok"
        pre_ok.write_bytes(b"\x00" * pre_max)
        res_pre = rg.check_binary_ratchet(pre_ok, "aarch64-macos", pre_sign=True)
        self.assertEqual(pre_max, res_pre["max_allowed_bytes"])
        self.assertEqual(rg.MACOS_PRE_SIGN_RATCHET_MARGIN_BYTES, res_pre["signing_margin_bytes"])
        self.assertEqual(0, res_pre["headroom_bytes"])

        pre_over = self.root / "fx-presign-over"
        pre_over.write_bytes(b"\x00" * (pre_max + 1))
        with self.assertRaisesRegex(rg.ReleaseGuardError, r"pre-sign binary size.*signing margin.*\+1 B"):
            rg.check_binary_ratchet(pre_over, "aarch64-macos", pre_sign=True)

        # Unconstrained targets (x86_64-macos, Linux) are not blocked by the macOS arm64 ratchet.
        intel_bin = self.root / "fx-intel"
        intel_bin.write_bytes(b"\x00" * 10_000_000)
        ok_intel = rg.check_binary_ratchet(intel_bin, "x86_64-macos")
        self.assertEqual("unconstrained", ok_intel["status"])
        self.assertIsNone(ok_intel["max_bytes"])

        # Extensible format: adding another target in ratchet JSON enforces it with no code change.
        ext_ratchet = self.root / "ext-ratchet.json"
        ext_ratchet.write_text(
            json.dumps({
                "baseline_release": "no-growth from 0.0.22",
                "binaries": {"aarch64-macos": max_bytes, "aarch64-linux": 2048},
            }),
            encoding="utf-8",
        )
        linux_ok = self.root / "fx-linux-ok"
        linux_ok.write_bytes(b"\x00" * 2048)
        self.assertEqual("passed", rg.check_binary_ratchet(linux_ok, "aarch64-linux", ratchet_path=ext_ratchet)["status"])
        linux_over = self.root / "fx-linux-over"
        linux_over.write_bytes(b"\x00" * 2049)
        with self.assertRaisesRegex(rg.ReleaseGuardError, r"aarch64-linux.*2,049 B.*exceeds no-growth from 0\.0\.22 ratchet 2,048 B"):
            rg.check_binary_ratchet(linux_over, "aarch64-linux", ratchet_path=ext_ratchet)

        # check_release enforces the ratchet on the exact shipped signed fx binary
        # inside fx-macos-aarch64.tar.gz (and does NOT cap the .tar.gz size).
        rel_ok_root = self.root / "rel-ratchet-ok"
        rel_ok_root.mkdir()
        archives_ok, manifests_ok, proofs_ok, intel_sha_ok = stage_good_release(
            rel_ok_root,
            corpus_path=self.corpus,
            arm64_pre_size=4096,
            arm64_sign_delta=144,  # signed fx = 4240 B
        )
        exact_ratchet = self.root / "exact-ratchet.json"
        exact_ratchet.write_text(
            json.dumps({"baseline_release": "no-growth from 0.0.22", "binaries": {"aarch64-macos": 4240}}),
            encoding="utf-8",
        )
        res_ok = rg.check_release(
            archives_dir=archives_ok,
            manifests_dir=manifests_ok,
            proofs_dir=proofs_ok,
            intel_sha256=intel_sha_ok,
            commit_sha=COMMIT,
            version=f"v{VERSION}",
            corpus_path=self.corpus,
            binary_ratchet_path=exact_ratchet,
        )
        self.assertEqual("passed", res_ok["status"])

        # +1 B (signed fx == 4240 B with max_bytes == 4239 B) fails check_release.
        tight_ratchet = self.root / "tight-ratchet.json"
        tight_ratchet.write_text(
            json.dumps({"baseline_release": "no-growth from 0.0.22", "binaries": {"aarch64-macos": 4239}}),
            encoding="utf-8",
        )
        with self.assertRaisesRegex(rg.ReleaseGuardError, r"aarch64-macos.*4,240 B.*exceeds no-growth from 0\.0\.22 ratchet 4,239 B"):
            rg.check_release(
                archives_dir=archives_ok,
                manifests_dir=manifests_ok,
                proofs_dir=proofs_ok,
                intel_sha256=intel_sha_ok,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
                corpus_path=self.corpus,
                binary_ratchet_path=tight_ratchet,
            )

        # Truncated .tar.gz must fail cleanly via ReleaseGuardError (no uncaught EOFError/zlib.error).
        trunc_root = self.root / "rel-truncated"
        trunc_root.mkdir()
        archives_t, manifests_t, proofs_t, intel_sha_t = stage_good_release(trunc_root, corpus_path=self.corpus)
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
                corpus_path=self.corpus,
            )

    def test_verify_manifest_rejects_vacuous_samples_missing_aa_noise_and_partial_results(self) -> None:
        binary = make_binary("aarch64-linux", 4096)
        bpath = self.root / "fx-forgery"
        bpath.write_bytes(binary)
        mpath = self.root / "manifest-forgery.json"

        def assert_rejected(mutate, pattern: str, label: str) -> None:
            with self.subTest(case=label):
                m = self._make_fast_manifest(target="aarch64-linux", binary=binary)
                mutate(m)
                mpath.write_text(json.dumps(m), encoding="utf-8")
                with self.assertRaisesRegex(rg.ReleaseGuardError, pattern):
                    rg.check_candidate(
                        manifest_path=mpath,
                        binary_path=bpath,
                        target="aarch64-linux",
                        commit_sha=COMMIT,
                        version=VERSION,
                        corpus_path=self.corpus,
                        mode="fast",
                    )

        # A9: 0 requested samples / empty sample arrays
        assert_rejected(
            lambda m: m["evidence"]["startup"][0].__setitem__("requested_samples", 0),
            "requested_samples",
            "A9-zero-requested-samples",
        )
        assert_rejected(
            lambda m: m["evidence"]["startup"][0].__setitem__("control_samples", []),
            "samples missing or below required",
            "A9-empty-control-samples",
        )
        assert_rejected(
            lambda m: m["evidence"]["startup"][0].__setitem__("requested_samples", qualify.TAIL_SAMPLES + 50),
            "samples missing or below required",
            "A9b-fewer-samples-than-requested",
        )
        assert_rejected(
            lambda m: m["evidence"]["startup"][0].__setitem__("errors", ["timeout"]),
            "errors must be empty list",
            "A9c-nonempty-errors-list",
        )
        # A10: missing comparison or comparison.passed=False
        assert_rejected(
            lambda m: m["evidence"]["heavy_workloads"][0].__setitem__("comparison", None),
            "comparison missing",
            "A10-missing-comparison",
        )
        assert_rejected(
            lambda m: m["evidence"]["heavy_workloads"][0]["comparison"].__setitem__("passed", False),
            "comparison missing or did not pass",
            "A10-comparison-failed",
        )
        # A11: forged passed=True with regressed samples (+50%)
        assert_rejected(
            lambda m: m["evidence"]["interactive_workloads"][0].__setitem__(
                "candidate_samples", [0.015] * rg.FAST_FIRST_FRAME_RUNS
            ),
            "recorded samples fail",
            "A11-forged-pass-with-slow-samples",
        )
        # A12/A13/A14: missing aa_noise or missing subgroup
        assert_rejected(
            lambda m: m["evidence"].pop("aa_noise"),
            "aa_noise",
            "A12-missing-aa-noise",
        )
        assert_rejected(
            lambda m: m["evidence"]["aa_noise"].pop("startup"),
            "aa_noise.startup",
            "A13-missing-aa-startup",
        )
        assert_rejected(
            lambda m: m["evidence"]["aa_noise"].pop("heavy_workloads"),
            "aa_noise.heavy_workloads",
            "A13b-missing-aa-heavy",
        )
        assert_rejected(
            lambda m: m["evidence"]["aa_noise"].pop("interactive"),
            "aa_noise.interactive",
            "A14-missing-aa-interactive",
        )
        # Per-group AA sample minimums (50 startup, 10 heavy, 30 ff, 30 ask)
        assert_rejected(
            lambda m: m["evidence"]["aa_noise"]["startup"]["startup-help"].__setitem__("samples", 1),
            "minimum 50",
            "aa-startup-below-50",
        )
        assert_rejected(
            lambda m: m["evidence"]["aa_noise"]["heavy_workloads"]["file-index-100k"].__setitem__("samples", 1),
            "minimum 10",
            "aa-heavy-below-10",
        )
        assert_rejected(
            lambda m: m["evidence"]["aa_noise"]["interactive"]["ff-bare"].__setitem__("samples", 1),
            f"minimum {rg.FAST_FIRST_FRAME_RUNS}",
            f"aa-ff-below-{rg.FAST_FIRST_FRAME_RUNS}",
        )
        assert_rejected(
            lambda m: m["evidence"]["aa_noise"]["interactive"]["ask-streaming-tools"].__setitem__("samples", 1),
            "minimum 30",
            "aa-ask-below-30",
        )
        # A16/A19/A20: partial differential, empty results, or failing scenario inside results
        assert_rejected(
            lambda m: m["evidence"].__setitem__(
                "differential", self._make_differential_evidence(scenarios=_REAL_TRAINING_SCENARIOS[:2])
            ),
            "differential scenarios",
            "A16-partial-differential",
        )
        assert_rejected(
            lambda m: m["evidence"]["differential"].__setitem__("results", []),
            "differential.results count",
            "A19-empty-differential-results",
        )
        assert_rejected(
            lambda m: m["evidence"]["differential"]["results"][0].__setitem__("status", "failed"),
            "differential has non-passing",
            "A20-failing-scenario-in-differential",
        )
        # A21/A22: partial corpus.training or corpus.candidate (<18)
        assert_rejected(
            lambda m: m["evidence"]["corpus"].__setitem__(
                "training",
                {"passed": 1, "failed": 0, "skipped": 0, "results": [{"name": "direct-help", "status": "passed"}]},
            ),
            "corpus.training scenarios",
            "A21-partial-training-corpus",
        )
        assert_rejected(
            lambda m: m["evidence"]["corpus"].__setitem__(
                "candidate",
                {"passed": 1, "failed": 0, "skipped": 0, "results": [{"name": "direct-help", "status": "passed"}]},
            ),
            "corpus.candidate scenarios",
            "A22-partial-candidate-corpus",
        )
        # Control == candidate SHA in manifest
        assert_rejected(
            lambda m: m["evidence"]["artifacts"]["control"].__setitem__(
                "sha256", m["evidence"]["artifacts"]["candidate"]["sha256"]
            ),
            "control.sha256 must differ",
            "control-matches-candidate-sha",
        )

    def test_startup_aa_uses_explicit_sample_count_without_clamping_to_tail_samples(self) -> None:
        ctrl = self.root / "ctrl-aa.sh"
        ctrl.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
        ctrl.chmod(0o755)
        fake_hf = self.root / "fake-hf-aa"
        fake_hf.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_hf.chmod(0o755)
        seen_runs: list[int] = []

        def fake_run(argv, **kwargs):
            import subprocess as _subprocess

            runs_idx = argv.index("--runs") + 1
            count = int(argv[runs_idx])
            seen_runs.append(count)
            export_path = pathlib.Path(argv[argv.index("--export-json") + 1])
            export_path.write_text(
                json.dumps({
                    "results": [
                        {"command": "control", "times": [0.001] * count, "user": 0.0005, "system": 0.0005},
                        {"command": "candidate", "times": [0.001] * count, "user": 0.0005, "system": 0.0005},
                    ]
                }),
                encoding="utf-8",
            )
            return _subprocess.CompletedProcess(argv, 0, "", "")

        with mock.patch.object(rg.child_process, "run", side_effect=fake_run):
            aa = rg._measure_fast_startup_aa(
                control_binary=ctrl,
                hyperfine_binary=fake_hf,
                output_dir=self.root / "aa-out",
                samples=rg.FAST_STARTUP_AA_SAMPLES,
            )
        self.assertEqual(len(qualify.STARTUP_COMMANDS), len(aa))
        # Each of the 4 startup commands runs 2 rounds of 25 = 50 samples total (NOT 1,000!).
        self.assertEqual([25, 25] * len(qualify.STARTUP_COMMANDS), seen_runs)
        for entry in aa.values():
            self.assertEqual(rg.FAST_STARTUP_AA_SAMPLES, entry["samples"])

    def test_heavy_and_startup_aa_run_unmocked_with_real_benchmark_pairs_and_fail_closed_on_zero_samples(self) -> None:
        import shutil as _shutil

        stub = self.root / "stub-bin.sh"
        stub.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
        stub.chmod(0o755)

        # Build a real executable hyperfine (use system hyperfine if installed,
        # else a real Python CLI executable that actually runs the commands and
        # writes Hyperfine's JSON export — zero unittest.mock patching).
        real_hf = _shutil.which("hyperfine")
        if real_hf:
            hf_bin = pathlib.Path(real_hf)
        else:
            hf_bin = self.root / "real-hyperfine.py"
            hf_bin.write_text(
                "#!/usr/bin/env python3\n"
                "import json, pathlib, shlex, subprocess, sys, time\n"
                "argv = sys.argv[1:]\n"
                "runs = int(argv[argv.index('--runs') + 1])\n"
                "export = pathlib.Path(argv[argv.index('--export-json') + 1])\n"
                "results = []\n"
                "i = 0\n"
                "while i < len(argv):\n"
                "    if argv[i] == '--command-name':\n"
                "        name, cmd = argv[i + 1], argv[i + 2]\n"
                "        times = []\n"
                "        for _ in range(runs):\n"
                "            t0 = time.perf_counter()\n"
                "            subprocess.run(shlex.split(cmd), check=True, stdout=subprocess.DEVNULL)\n"
                "            times.append(max(time.perf_counter() - t0, 1e-6))\n"
                "        results.append({'command': name, 'times': times, 'user': 0.0001, 'system': 0.0001})\n"
                "        i += 3\n"
                "    else:\n"
                "        i += 1\n"
                "export.write_text(json.dumps({'results': results}), encoding='utf-8')\n",
                encoding="utf-8",
            )
            hf_bin.chmod(0o755)

        # Real qualify.BenchmarkPair instances (catches field-name bugs like pair.control vs pair.control_binary).
        pairs = {
            plan.selector: qualify.BenchmarkPair(
                selector=plan.selector,
                control_binary=stub,
                candidate_binary=stub,
                bitcode_sha256="a" * 64,
                merged_raw_profiles=2,
            )
            for plan in qualify.BENCHMARK_PLANS
        }
        heavy_aa = rg._measure_fast_heavy_aa(
            heavy_pairs=pairs,
            hyperfine_binary=hf_bin,
            output_dir=self.root / "real-heavy-aa",
            samples=rg.FAST_HEAVY_AA_SAMPLES,
        )
        expected_heavy = {w.name for p in qualify.BENCHMARK_PLANS for w in p.workloads}
        self.assertEqual(expected_heavy, set(heavy_aa.keys()))
        for entry in heavy_aa.values():
            self.assertEqual(rg.FAST_HEAVY_AA_SAMPLES, entry["samples"])

        startup_aa = rg._measure_fast_startup_aa(
            control_binary=stub,
            hyperfine_binary=hf_bin,
            output_dir=self.root / "real-startup-aa",
            samples=rg.FAST_STARTUP_AA_SAMPLES,
        )
        expected_startup = {f"startup-{n}" for n, _ in qualify.STARTUP_COMMANDS}
        self.assertEqual(expected_startup, set(startup_aa.keys()))
        for entry in startup_aa.values():
            self.assertEqual(rg.FAST_STARTUP_AA_SAMPLES, entry["samples"])

        # _measure_hyperfine_aa must fail closed on samples <= 0.
        for bad_samples in (0, -1):
            with self.assertRaisesRegex(rg.ReleaseGuardError, "positive integer"):
                rg._measure_hyperfine_aa(
                    name="bad-aa",
                    control_binary=stub,
                    argv=(),
                    hyperfine_binary=hf_bin,
                    output_dir=self.root / f"bad-aa-{bad_samples}",
                    samples=bad_samples,
                    warmup=0,
                    timeout_s=10.0,
                    env={},
                )

    def test_check_binary_ratchet_cli_handles_constrained_and_unconstrained_targets(self) -> None:
        import contextlib as _contextlib

        arm_bin = self.root / "fx-arm64"
        intel_bin = self.root / "fx-x64"
        arm_bin.write_bytes(b"a" * 1024)
        intel_bin.write_bytes(b"b" * 2048)

        buf_arm = io.StringIO()
        with _contextlib.redirect_stdout(buf_arm):
            rc = rg.main(["check-binary-ratchet", "--binary", str(arm_bin), "--target", "aarch64-macos"])
        self.assertEqual(0, rc)
        self.assertIn("within no-growth from 0.0.22 ratchet", buf_arm.getvalue())

        buf_intel = io.StringIO()
        with _contextlib.redirect_stdout(buf_intel):
            rc = rg.main(["check-binary-ratchet", "--binary", str(intel_bin), "--target", "x86_64-macos"])
        self.assertEqual(0, rc)
        self.assertIn("unconstrained by no-growth from 0.0.22 ratchet", buf_intel.getvalue())

    def test_ask_rounds_is_30_and_p95_does_not_equal_max(self) -> None:
        self.assertEqual(30, rg.FAST_ASK_ROUNDS)
        self.assertEqual(30, qualify.INTERACTIVE_ASK_ROUNDS)
        # With 30 samples, one extreme outlier at rank 30 must not set p95 to max().
        ctrl = [0.010] * 30
        cand_with_one_outlier = [0.010] * 29 + [0.100]
        comp = qualify.compare_samples(
            ctrl,
            cand_with_one_outlier,
            minimum_samples=qualify.INTERACTIVE_ASK_ROUNDS,
            maximum_regression=qualify.MAXIMUM_REGRESSION,
        )
        self.assertLess(comp.candidate_p95, max(cand_with_one_outlier))
        self.assertTrue(comp.passed)

    def test_full_mode_rejects_missing_aa_noise_or_fast_release_flag(self) -> None:
        binary = make_binary("aarch64-linux", 4096)
        bpath = self.root / "fx-full-check"
        bpath.write_bytes(binary)
        mpath = self.root / "manifest-full-check.json"

        m_no_aa = make_manifest(target="aarch64-linux", binary=binary, corpus_sha=self.corpus_sha, eligible=True)
        m_no_aa["evidence"].pop("aa_noise")  # type: ignore[union-attr]
        mpath.write_text(json.dumps(m_no_aa), encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "evidence.aa_noise.interactive is missing"):
            rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
                mode="full",
            )

        m_fast_flag = make_manifest(target="aarch64-linux", binary=binary, corpus_sha=self.corpus_sha, eligible=True)
        m_fast_flag["fast_release"] = True
        mpath.write_text(json.dumps(m_fast_flag), encoding="utf-8")
        with self.assertRaisesRegex(rg.ReleaseGuardError, "must not set fast_release=true"):
            rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
                mode="full",
            )

    def test_interactive_gate_failure_prints_and_saves_aa_noise_unmocked(self) -> None:
        import contextlib as _contextlib
        import subprocess as _subprocess

        # 1. Run real unmocked qualify.measure_interactive_workloads against real
        #    executable stubs (planted slow candidate) using a real stub bun runner.
        ctrl = self.root / "ctrl-ask.sh"
        cand = self.root / "cand-ask-slow.sh"
        ctrl.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        cand.write_text("#!/bin/sh\nsleep 0.03\nexit 0\n", encoding="utf-8")
        ctrl.chmod(0o755)
        cand.chmod(0o755)
        fake_bun = self.root / "real-bun-stub.sh"
        # Executes the binary passed as the 3rd arg (`bun run ./script <binary>`).
        fake_bun.write_text('#!/bin/sh\nexec "$3"\n', encoding="utf-8")
        fake_bun.chmod(0o755)

        stdout_buf = io.StringIO()
        stderr_buf = io.StringIO()
        inter_dir = self.root / "unmocked-interactive-fail"
        with _contextlib.redirect_stdout(stdout_buf), _contextlib.redirect_stderr(stderr_buf):
            results, aa_noise = qualify.measure_interactive_workloads(
                repo_root=REPO_ROOT,
                control_binary=ctrl,
                candidate_binary=cand,
                output_dir=inter_dir,
                bun=fake_bun,
                workload_names=("ask-file-search-edits",),
                ask_rounds=4,
                ask_warmup=0,
                retry_speed_failures=False,
            )
        self.assertEqual(1, len(results))
        self.assertFalse(results[0].passed)
        self.assertIn("ask-file-search-edits", aa_noise)
        self.assertEqual(4, aa_noise["ask-file-search-edits"]["samples"])
        # Job log must print aa_noise even on failure.
        combined_log = stdout_buf.getvalue() + stderr_buf.getvalue()
        self.assertIn("aa_noise(n=4):", combined_log)
        self.assertIn("passed=False", combined_log)
        # Saved evidence JSON must preserve aa_noise on disk even on failure.
        saved = json.loads((inter_dir / "interactive-evidence.json").read_text(encoding="utf-8"))
        self.assertIn("ask-file-search-edits", saved["aa_noise"])
        self.assertFalse(saved["measurements"][0]["passed"])

        # 2. Prove fast_verify saves failed manifest.json WITH full aa_noise AND
        #    prints aa_noise to stderr before raising ReleaseGuardError (and does
        #    not stage candidate/fx).
        train_dir = self.root / "train-inter-fail"
        (train_dir / "candidate").mkdir(parents=True)
        (train_dir / "control" / "bin").mkdir(parents=True)
        binary = make_binary("x86_64-linux", 4096)
        control_bytes = make_binary("x86_64-linux", 6144)
        (train_dir / "candidate" / "fx").write_bytes(binary)
        (train_dir / "candidate" / "fx").chmod(0o755)
        (train_dir / "control" / "bin" / "fx").write_bytes(control_bytes)
        (train_dir / "control" / "bin" / "fx").chmod(0o755)
        supplements = self._make_supplements()
        for plan in qualify.BENCHMARK_PLANS:
            h_ctrl = train_dir / "heavy" / plan.selector / "external-control" / plan.profile_module
            h_cand = train_dir / "heavy" / plan.selector / "candidate" / plan.profile_module
            h_ctrl.parent.mkdir(parents=True, exist_ok=True)
            h_cand.parent.mkdir(parents=True, exist_ok=True)
            h_ctrl.write_bytes(b"bench-ctrl-" + plan.selector.encode())
            h_cand.write_bytes(b"bench-cand-" + plan.selector.encode())
            h_ctrl.chmod(0o755)
            h_cand.chmod(0o755)
            supplements[plan.selector]["control_sha256"] = rg.model.sha256_file(h_ctrl)  # type: ignore[index]
            supplements[plan.selector]["candidate_sha256"] = rg.model.sha256_file(h_cand)  # type: ignore[index]
        fake_hf = self.root / "fake-hf-inter-fail"
        fake_hf.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_hf.chmod(0o755)
        real_corpus = rg.pgso_corpus.load_corpus(rg.DEFAULT_CORPUS, repo_root=REPO_ROOT)
        train_manifest = make_manifest(target="x86_64-linux", binary=binary, corpus_sha=real_corpus.manifest_sha256, eligible=False)
        train_manifest["command"] = "train"
        train_manifest["stage"] = "train-complete"
        ev = train_manifest["evidence"]
        assert isinstance(ev, dict)
        for k in ("startup", "heavy_workloads", "interactive_workloads", "aa_noise", "corpus"):
            ev.pop(k, None)
        ev["artifacts"]["control"] = {"sha256": hashlib.sha256(control_bytes).hexdigest(), "size_bytes": len(control_bytes)}  # type: ignore[index]
        ev["profile"]["supplements"] = supplements  # type: ignore[index]
        ev["training_corpus"] = {
            "passed": len(real_corpus.scenarios),
            "failed": 0,
            "skipped": 0,
            "results": [{"name": s.name, "status": "passed"} for s in real_corpus.scenarios],
        }
        (train_dir / "manifest.json").write_text(json.dumps(train_manifest), encoding="utf-8")

        fake_diff = rg.pgso_differential.DifferentialResult(
            status="passed",
            passed=len(real_corpus.scenarios),
            failed=0,
            results=tuple(
                rg.pgso_differential.ScenarioDiffResult(
                    name=s.name, status="passed", control_elapsed_seconds=0.1, candidate_elapsed_seconds=0.1, mismatches=(), error=None
                )
                for s in real_corpus.scenarios
            ),
        )
        fake_startup = tuple(
            qualify.MeasurementResult(
                name=f"startup-{n}", argv=(), requested_samples=qualify.TAIL_SAMPLES,
                control_samples=(0.01,) * qualify.TAIL_SAMPLES, candidate_samples=(0.01,) * qualify.TAIL_SAMPLES,
                control_failures=0, candidate_failures=0, errors=(),
                comparison=qualify.compare_samples([0.01] * qualify.TAIL_SAMPLES, [0.01] * qualify.TAIL_SAMPLES, minimum_samples=qualify.TAIL_SAMPLES),
                passed=True,
            )
            for n, _ in qualify.STARTUP_COMMANDS
        )
        fake_heavy = tuple(
            qualify.MeasurementResult(
                name=w.name, argv=(), requested_samples=qualify.heavy_workload_samples(w.name),
                control_samples=(0.01,) * qualify.heavy_workload_samples(w.name),
                candidate_samples=(0.01,) * qualify.heavy_workload_samples(w.name),
                control_failures=0, candidate_failures=0, errors=(),
                comparison=qualify.compare_samples(
                    [0.01] * qualify.heavy_workload_samples(w.name),
                    [0.01] * qualify.heavy_workload_samples(w.name),
                    minimum_samples=qualify.heavy_workload_samples(w.name),
                    maximum_regression=p.maximum_regression,
                ),
                passed=True,
            )
            for p in qualify.BENCHMARK_PLANS for w in p.workloads
        )
        failed_interactive = self._make_interactive_results(passed=False)
        fake_aa = self._make_aa_noise()
        out_fail = self.root / "fast-evidence-inter-fail"
        fv_stderr = io.StringIO()
        with (
            _contextlib.redirect_stderr(fv_stderr),
            mock.patch.object(rg.child_process, "run", side_effect=lambda argv, **kw: _subprocess.CompletedProcess(argv, 0, f"{VERSION}\n" if argv[1] == "--version" else "Usage: fx\n", "")),
            mock.patch.object(rg.check_stable, "check_commands"),
            mock.patch.object(rg.pgso_differential, "run_differential_corpus", return_value=fake_diff),
            mock.patch.object(rg.qualify, "measure_startup", return_value=fake_startup),
            mock.patch.object(rg, "_measure_fast_startup_aa", return_value=fake_aa["startup"]),
            mock.patch.object(rg.qualify, "measure_heavy_workloads", return_value=fake_heavy),
            mock.patch.object(rg, "_measure_fast_heavy_aa", return_value=fake_aa["heavy_workloads"]),
            mock.patch.object(rg, "_measure_fast_interactive", return_value=(failed_interactive, fake_aa["interactive"])),
            self.assertRaisesRegex(rg.ReleaseGuardError, "interactive qualification failed.*aa_noise"),
        ):
            rg.fast_verify(
                train_dir=train_dir,
                output_dir=out_fail,
                target="x86_64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=rg.DEFAULT_CORPUS,
                hyperfine=fake_hf,
            )
        self.assertIn("[pgso] aa_noise interactive/ff-pop", fv_stderr.getvalue())
        self.assertFalse((out_fail / "candidate" / "fx").exists())
        saved_manifest = json.loads((out_fail / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual("failed", saved_manifest["status"])
        self.assertFalse(saved_manifest["eligible"])
        self.assertIn("interactive", saved_manifest["evidence"]["aa_noise"])
        self.assertIn("startup", saved_manifest["evidence"]["aa_noise"])
        self.assertIn("heavy_workloads", saved_manifest["evidence"]["aa_noise"])

    def test_planted_slow_candidate_fails_fast_speed_gate_after_retry(self) -> None:
        # Plant a real slow candidate (+40ms sleep) against a fast control on the
        # production interleaved speed gate + qualify._measure_with_one_retry.
        fast_bin = self.root / "fast_control.sh"
        slow_bin = self.root / "slow_candidate.sh"
        fast_bin.write_text("#!/bin/sh\necho ok\n", encoding="utf-8")
        slow_bin.write_text("#!/bin/sh\nsleep 0.04\necho ok\n", encoding="utf-8")
        fast_bin.chmod(0o755)
        slow_bin.chmod(0o755)

        attempts = 0
        def run_attempt(attempt_logs: pathlib.Path) -> qualify.MeasurementResult:
            nonlocal attempts
            attempts += 1
            arms = [("control", fast_bin), ("candidate", slow_bin)]
            bucket: dict[str, list[float]] = {"control": [], "candidate": []}
            for r in range(5):
                order = arms if r % 2 == 0 else list(reversed(arms))
                for label, binary in order:
                    bucket[label].append(rg._time_command([binary], cwd=self.root, env=None, timeout_s=5.0))
            comp = qualify.compare_samples(
                bucket["control"],
                bucket["candidate"],
                minimum_samples=5,
                maximum_regression=qualify.MAXIMUM_REGRESSION,
            )
            return qualify.MeasurementResult(
                name="planted-startup-slow",
                argv=(),
                requested_samples=5,
                control_samples=tuple(bucket["control"]),
                candidate_samples=tuple(bucket["candidate"]),
                control_failures=0,
                candidate_failures=0,
                errors=(),
                comparison=comp,
                passed=comp.passed,
            )

        res = qualify._measure_with_one_retry(run_attempt, self.root / "planted-slow-logs")
        self.assertEqual(2, attempts, "speed failure must retry exactly once like full Measure")
        self.assertFalse(res.passed)
        self.assertIsNotNone(res.comparison)
        self.assertGreater(res.comparison.p50_change, qualify.MAXIMUM_REGRESSION)
        with self.assertRaisesRegex(qualify.PgsoError, "planted-startup-slow"):
            qualify.require_measurements_passed("fast-speed", (res,))

    def test_planted_behavior_divergence_fails_fast_differential_gate(self) -> None:
        ctrl_bin = self.root / "diff_ctrl.sh"
        cand_bin = self.root / "diff_cand.sh"
        ctrl_bin.write_text("#!/bin/sh\necho 'Usage: fx control'\n", encoding="utf-8")
        cand_bin.write_text("#!/bin/sh\necho 'Usage: fx DIVERGED'\n", encoding="utf-8")
        ctrl_bin.chmod(0o755)
        cand_bin.chmod(0o755)

        real_corpus = rg.pgso_corpus.load_corpus(rg.DEFAULT_CORPUS, repo_root=REPO_ROOT)
        one_scenario = dataclasses.replace(
            real_corpus,
            scenarios=tuple(s for s in real_corpus.scenarios if s.name == "direct-help"),
            verification_scenarios=(),
        )
        with self.assertRaisesRegex(qualify.PgsoError, "differential check failed.*direct-help"):
            rg.pgso_differential.run_differential_corpus(
                one_scenario,
                ctrl_bin,
                cand_bin,
                self.root / "planted-diff",
                include_verification=False,
            )

    def test_check_release_supports_fast_mode_with_macos_signing_proofs(self) -> None:
        archives, manifests, proofs, intel_sha = stage_good_release(self.root, corpus_path=self.corpus)
        fast_results = [{"name": s, "status": "passed"} for s in _REAL_TRAINING_SCENARIOS]
        for target in rg.PGSO_TARGETS:
            mpath = manifests / target / "manifest.json"
            full = json.loads(mpath.read_text(encoding="utf-8"))
            full["command"] = "fast-train"
            full["eligible"] = False
            full["fast_release"] = True
            full["evidence"]["corpus"]["candidate"] = {
                "passed": len(fast_results),
                "failed": 0,
                "skipped": 0,
                "results": list(fast_results),
            }
            full["evidence"]["profile"]["supplements"] = self._make_supplements()
            full["evidence"]["interactive_workloads"] = self._make_interactive_results(passed=True)
            full["evidence"]["differential"] = self._make_differential_evidence()
            full["evidence"]["aa_noise"] = self._make_aa_noise()
            mpath.write_text(json.dumps(full), encoding="utf-8")

        res = rg.check_release(
            archives_dir=archives,
            manifests_dir=manifests,
            proofs_dir=proofs,
            intel_sha256=intel_sha,
            commit_sha=COMMIT,
            version=f"v{VERSION}",
            corpus_path=self.corpus,
            mode="fast",
        )
        self.assertEqual("passed", res["status"])
        with self.assertRaises(rg.ReleaseGuardError):
            rg.check_release(
                archives_dir=archives,
                manifests_dir=manifests,
                proofs_dir=proofs,
                intel_sha256=intel_sha,
                commit_sha=COMMIT,
                version=f"v{VERSION}",
                corpus_path=self.corpus,
                mode="full",
            )

    def test_scenario_list_enforcement_distinguishes_full_and_fast_modes(self) -> None:
        self.assertGreater(len(_REAL_CANDIDATE_SCENARIOS), len(_REAL_TRAINING_SCENARIOS))
        binary = make_binary("aarch64-linux", 4096)
        bpath = self.root / "fx-scenarios"
        bpath.write_bytes(binary)
        mpath = self.root / "manifest-scenarios.json"

        def make_results(names: Sequence[str], *, diff: bool = False) -> dict[str, object]:
            if diff:
                return {
                    "status": "passed",
                    "passed": len(names),
                    "failed": 0,
                    "mismatches": 0,
                    "results": [{"name": name, "status": "passed", "mismatches": []} for name in names],
                }
            return {
                "passed": len(names),
                "failed": 0,
                "skipped": 0,
                "results": [{"name": name, "status": "passed"} for name in names],
            }

        def run_check(manifest: dict[str, object], mode: str) -> dict[str, object]:
            mpath.write_text(json.dumps(manifest), encoding="utf-8")
            return rg.check_candidate(
                manifest_path=mpath,
                binary_path=bpath,
                target="aarch64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=self.corpus,
                mode=mode,
            )

        # Full mode passes with training=18, candidate=33, differential=33.
        full_ok = make_manifest(
            target="aarch64-linux",
            binary=binary,
            corpus_sha=self.corpus_sha,
            eligible=True,
            extra_evidence={"differential": make_results(_REAL_CANDIDATE_SCENARIOS, diff=True)},
        )
        self.assertEqual("passed", run_check(full_ok, "full")["status"])

        # Fast mode passes with training=18, candidate=18, differential=18.
        fast_ok = self._make_fast_manifest(target="aarch64-linux", binary=binary)
        self.assertEqual("passed", run_check(fast_ok, "fast")["status"])

        full_bad_cases: list[tuple[str, str, Sequence[str], str]] = [
            ("full_candidate_missing_one", "candidate", _REAL_CANDIDATE_SCENARIOS[:-1], r"corpus\.candidate.*missing="),
            ("full_candidate_extra_one", "candidate", (*_REAL_CANDIDATE_SCENARIOS, "extra-scenario"), r"corpus\.candidate.*extra="),
            ("full_candidate_duplicate_same_len", "candidate", (*_REAL_CANDIDATE_SCENARIOS[:-1], _REAL_CANDIDATE_SCENARIOS[0]), r"corpus\.candidate.*duplicates="),
            ("full_candidate_duplicate_extra_len", "candidate", (*_REAL_CANDIDATE_SCENARIOS, _REAL_CANDIDATE_SCENARIOS[0]), r"corpus\.candidate.*duplicates="),
            ("full_candidate_fast_list_rejected", "candidate", _REAL_TRAINING_SCENARIOS, r"corpus\.candidate.*missing="),
            ("full_diff_missing_one", "differential", _REAL_CANDIDATE_SCENARIOS[:-1], r"evidence\.differential.*missing="),
            ("full_diff_extra_one", "differential", (*_REAL_CANDIDATE_SCENARIOS, "extra-scenario"), r"evidence\.differential.*extra="),
            ("full_diff_duplicate", "differential", (*_REAL_CANDIDATE_SCENARIOS[:-1], _REAL_CANDIDATE_SCENARIOS[0]), r"evidence\.differential.*duplicates="),
            ("full_diff_fast_list_rejected", "differential", _REAL_TRAINING_SCENARIOS, r"evidence\.differential.*missing="),
        ]
        for name, field, names, pattern in full_bad_cases:
            with self.subTest(case=name):
                bad = copy.deepcopy(full_ok)
                if field == "candidate":
                    bad["evidence"]["corpus"]["candidate"] = make_results(names)  # type: ignore[index]
                else:
                    bad["evidence"]["differential"] = make_results(names, diff=True)  # type: ignore[index]
                with self.assertRaisesRegex(rg.ReleaseGuardError, pattern):
                    run_check(bad, "full")

        fast_bad_cases: list[tuple[str, str, Sequence[str], str]] = [
            ("fast_candidate_missing_one", "candidate", _REAL_TRAINING_SCENARIOS[:-1], r"corpus\.candidate.*missing="),
            ("fast_candidate_extra_one", "candidate", (*_REAL_TRAINING_SCENARIOS, "extra-scenario"), r"corpus\.candidate.*extra="),
            ("fast_candidate_duplicate", "candidate", (*_REAL_TRAINING_SCENARIOS[:-1], _REAL_TRAINING_SCENARIOS[0]), r"corpus\.candidate.*duplicates="),
            ("fast_candidate_full_list_rejected", "candidate", _REAL_CANDIDATE_SCENARIOS, r"corpus\.candidate.*extra="),
            ("fast_diff_missing_one", "differential", _REAL_TRAINING_SCENARIOS[:-1], r"evidence\.differential.*missing="),
            ("fast_diff_extra_one", "differential", (*_REAL_TRAINING_SCENARIOS, "extra-scenario"), r"evidence\.differential.*extra="),
            ("fast_diff_duplicate", "differential", (*_REAL_TRAINING_SCENARIOS[:-1], _REAL_TRAINING_SCENARIOS[0]), r"evidence\.differential.*duplicates="),
            ("fast_diff_full_list_rejected", "differential", _REAL_CANDIDATE_SCENARIOS, r"evidence\.differential.*extra="),
        ]
        for name, field, names, pattern in fast_bad_cases:
            with self.subTest(case=name):
                bad = copy.deepcopy(fast_ok)
                if field == "candidate":
                    bad["evidence"]["corpus"]["candidate"] = make_results(names)  # type: ignore[index]
                else:
                    bad["evidence"]["differential"] = make_results(names, diff=True)  # type: ignore[index]
                with self.assertRaisesRegex(rg.ReleaseGuardError, pattern):
                    run_check(bad, "fast")

        # Also verify check_release fails closed on fast-list, missing, extra, and duplicate in full mode.
        rel_bad_cases: list[tuple[str, Sequence[str], str]] = [
            ("fast_list", _REAL_TRAINING_SCENARIOS, r"aarch64-macos: corpus\.candidate.*missing="),
            ("missing_one", _REAL_CANDIDATE_SCENARIOS[:-1], r"aarch64-macos: corpus\.candidate.*missing="),
            ("extra_one", (*_REAL_CANDIDATE_SCENARIOS, "extra-scenario"), r"aarch64-macos: corpus\.candidate.*extra="),
            ("duplicate", (*_REAL_CANDIDATE_SCENARIOS[:-1], _REAL_CANDIDATE_SCENARIOS[0]), r"aarch64-macos: corpus\.candidate.*duplicates="),
        ]
        for case_name, names, pattern in rel_bad_cases:
            with self.subTest(check_release_case=case_name):
                rel_root = self.root / f"rel-full-{case_name}"
                rel_root.mkdir()
                archives, manifests, proofs, intel_sha = stage_good_release(rel_root, corpus_path=self.corpus)
                mac_mpath = manifests / "aarch64-macos" / "manifest.json"
                mac_m = json.loads(mac_mpath.read_text(encoding="utf-8"))
                mac_m["evidence"]["corpus"]["candidate"] = make_results(names)
                mac_mpath.write_text(json.dumps(mac_m), encoding="utf-8")
                with self.assertRaisesRegex(rg.ReleaseGuardError, pattern):
                    rg.check_release(
                        archives_dir=archives,
                        manifests_dir=manifests,
                        proofs_dir=proofs,
                        intel_sha256=intel_sha,
                        commit_sha=COMMIT,
                        version=f"v{VERSION}",
                        corpus_path=self.corpus,
                        mode="full",
                    )

        # Strict differential item validation: reject bad `mismatches` types/values, missing key, and non-empty `error`.
        _MISSING = object()
        bad_mm_cases: list[tuple[str, object]] = [
            ("str_3", "3"),
            ("float_1_5", 1.5),
            ("dict", {"a": 1}),
            ("bool_false", False),
            ("bool_true", True),
            ("none", None),
            ("missing_key", _MISSING),
            ("nonempty_list", ["diff"]),
            ("nonzero_int", 2),
        ]
        for mode_name, base_manifest in (("full", full_ok), ("fast", fast_ok)):
            # Both int 0 and [] are accepted as valid zero-mismatch values.
            for ok_mm in (0, []):
                ok_copy = copy.deepcopy(base_manifest)
                ok_copy["evidence"]["differential"]["results"][0]["mismatches"] = ok_mm  # type: ignore[index]
                ok_copy["evidence"]["differential"]["results"][0]["error"] = None  # type: ignore[index]
                self.assertEqual("passed", run_check(ok_copy, mode_name)["status"])
            for case_name, bad_val in bad_mm_cases:
                with self.subTest(mode=mode_name, mismatches=case_name):
                    bad = copy.deepcopy(base_manifest)
                    item = bad["evidence"]["differential"]["results"][0]  # type: ignore[index]
                    if bad_val is _MISSING:
                        item.pop("mismatches", None)
                    else:
                        item["mismatches"] = bad_val
                    with self.assertRaisesRegex(rg.ReleaseGuardError, r"evidence\.differential has non-passing scenarios"):
                        run_check(bad, mode_name)
            with self.subTest(mode=mode_name, case="passed_with_nonempty_error"):
                bad = copy.deepcopy(base_manifest)
                bad["evidence"]["differential"]["results"][0]["error"] = "boom"  # type: ignore[index]
                with self.assertRaisesRegex(rg.ReleaseGuardError, r"evidence\.differential has non-passing scenarios"):
                    run_check(bad, mode_name)

        # Corpus-load fail-closed path when neither corpus_path nor DEFAULT_CORPUS can load scenario names.
        with mock.patch.object(rg, "_expected_corpus_scenario_names", return_value=None):
            with self.assertRaisesRegex(rg.ReleaseGuardError, r"could not load expected PGSO corpus scenario names"):
                run_check(full_ok, "full")
            with self.assertRaisesRegex(rg.ReleaseGuardError, r"could not load expected PGSO corpus scenario names"):
                run_check(fast_ok, "fast")

    def test_fast_verify_stages_evidence_strips_secret_and_fails_on_bad_rerun(self) -> None:
        import os as _os
        import subprocess as _subprocess

        train_dir = self.root / "train"
        (train_dir / "candidate").mkdir(parents=True)
        (train_dir / "control" / "bin").mkdir(parents=True)
        binary = make_binary("x86_64-linux", 4096)
        control_bytes = make_binary("x86_64-linux", 6144)
        cand = train_dir / "candidate" / "fx"
        cand.write_bytes(binary)
        cand.chmod(0o755)
        control_bin = train_dir / "control" / "bin" / "fx"
        control_bin.write_bytes(control_bytes)
        control_bin.chmod(0o755)
        supplements = self._make_supplements()
        for plan in qualify.BENCHMARK_PLANS:
            h_ctrl = train_dir / "heavy" / plan.selector / "external-control" / plan.profile_module
            h_cand = train_dir / "heavy" / plan.selector / "candidate" / plan.profile_module
            h_ctrl.parent.mkdir(parents=True, exist_ok=True)
            h_cand.parent.mkdir(parents=True, exist_ok=True)
            h_ctrl.write_bytes(b"bench-ctrl-" + plan.selector.encode())
            h_cand.write_bytes(b"bench-cand-" + plan.selector.encode())
            h_ctrl.chmod(0o755)
            h_cand.chmod(0o755)
            supplements[plan.selector]["control_sha256"] = rg.model.sha256_file(h_ctrl)  # type: ignore[index]
            supplements[plan.selector]["candidate_sha256"] = rg.model.sha256_file(h_cand)  # type: ignore[index]
        fake_hyperfine = self.root / "fake-hyperfine"
        fake_hyperfine.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        fake_hyperfine.chmod(0o755)
        real_corpus = rg.pgso_corpus.load_corpus(rg.DEFAULT_CORPUS, repo_root=REPO_ROOT)
        train_manifest = make_manifest(
            target="x86_64-linux",
            binary=binary,
            corpus_sha=real_corpus.manifest_sha256,
            eligible=False,
        )
        train_manifest["command"] = "train"
        train_manifest["stage"] = "train-complete"
        ev = train_manifest["evidence"]
        assert isinstance(ev, dict)
        ev.pop("startup", None)
        ev.pop("heavy_workloads", None)
        ev.pop("corpus", None)
        ev["artifacts"]["control"] = {  # type: ignore[index]
            "sha256": hashlib.sha256(control_bytes).hexdigest(),
            "size_bytes": len(control_bytes),
        }
        ev["profile"]["supplements"] = supplements  # type: ignore[index]
        ev["training_corpus"] = {
            "passed": len(real_corpus.scenarios),
            "failed": 0,
            "skipped": 0,
            "results": [{"name": s.name, "status": "passed"} for s in real_corpus.scenarios],
        }
        (train_dir / "manifest.json").write_text(json.dumps(train_manifest), encoding="utf-8")

        seen_secret: list[str | None] = []
        seen_control: list[pathlib.Path | None] = []

        def fake_child_run(argv, **kwargs):
            seen_secret.append((kwargs.get("env") or {}).get("FX_GOOGLE_OAUTH_CLIENT_SECRET"))
            if argv[1] == "--version":
                return _subprocess.CompletedProcess(argv, 0, f"{VERSION}\n", "")
            return _subprocess.CompletedProcess(argv, 0, "Usage: fx\n", "")

        fake_diff = rg.pgso_differential.DifferentialResult(
            status="passed",
            passed=len(real_corpus.scenarios),
            failed=0,
            results=tuple(
                rg.pgso_differential.ScenarioDiffResult(
                    name=s.name,
                    status="passed",
                    control_elapsed_seconds=0.1,
                    candidate_elapsed_seconds=0.1,
                    mismatches=(),
                    error=None,
                )
                for s in real_corpus.scenarios
            ),
        )

        def fake_diff_run(corpus_arg, ctrl_arg, _cand_arg, _out_dir, **kwargs):
            seen_secret.append(_os.environ.get("FX_GOOGLE_OAUTH_CLIENT_SECRET"))
            seen_control.append(ctrl_arg)
            self.assertFalse(kwargs.get("include_verification"))
            self.assertEqual((), corpus_arg.verification_scenarios)
            self.assertEqual(len(real_corpus.scenarios), len(corpus_arg.scenarios))
            return fake_diff

        def make_passed_mr(name: str, phase: str) -> qualify.MeasurementResult:
            min_samples, max_reg = rg._workload_limits(phase, name)
            ctrl = [0.01] * min_samples
            cand_s = [0.01] * min_samples
            comp = qualify.compare_samples(ctrl, cand_s, minimum_samples=min_samples, maximum_regression=max_reg)
            return qualify.MeasurementResult(
                name=name,
                argv=(),
                requested_samples=min_samples,
                control_samples=tuple(ctrl),
                candidate_samples=tuple(cand_s),
                control_failures=0,
                candidate_failures=0,
                errors=(),
                comparison=comp,
                passed=True,
            )

        fake_startup = tuple(make_passed_mr(f"startup-{name}", "startup") for name, _ in qualify.STARTUP_COMMANDS)
        fake_heavy = tuple(make_passed_mr(w.name, "heavy_workloads") for p in qualify.BENCHMARK_PLANS for w in p.workloads)
        fake_interactive = self._make_interactive_results(passed=True)
        fake_aa = self._make_aa_noise()

        out_dir = self.root / "fast-evidence"
        with (
            mock.patch.dict(_os.environ, {"FX_GOOGLE_OAUTH_CLIENT_SECRET": "top-secret"}, clear=False),
            mock.patch.object(rg.child_process, "run", side_effect=fake_child_run),
            mock.patch.object(rg.check_stable, "check_commands"),
            mock.patch.object(rg.pgso_differential, "run_differential_corpus", side_effect=fake_diff_run),
            mock.patch.object(rg.qualify, "measure_startup", return_value=fake_startup),
            mock.patch.object(rg, "_measure_fast_startup_aa", return_value=fake_aa["startup"]),
            mock.patch.object(rg.qualify, "measure_heavy_workloads", return_value=fake_heavy),
            mock.patch.object(rg, "_measure_fast_heavy_aa", return_value=fake_aa["heavy_workloads"]),
            mock.patch.object(rg, "_measure_fast_interactive", return_value=(fake_interactive, fake_aa["interactive"])),
        ):
            res = rg.fast_verify(
                train_dir=train_dir,
                output_dir=out_dir,
                target="x86_64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=rg.DEFAULT_CORPUS,
                hyperfine=fake_hyperfine,
            )
            self.assertEqual("top-secret", _os.environ.get("FX_GOOGLE_OAUTH_CLIENT_SECRET"))
        self.assertEqual("fast", res["mode"])
        self.assertEqual([None, None, None], seen_secret)
        self.assertEqual([control_bin.resolve()], seen_control)
        self.assertTrue((out_dir / "candidate" / "fx").is_file())
        staged_manifest = json.loads((out_dir / "manifest.json").read_text(encoding="utf-8"))
        self.assertEqual("fast-train", staged_manifest["command"])
        self.assertFalse(staged_manifest["eligible"])
        self.assertTrue(staged_manifest["fast_release"])
        self.assertEqual("passed", staged_manifest["evidence"]["differential"]["status"])
        self.assertEqual(len(qualify.STARTUP_COMMANDS), len(staged_manifest["evidence"]["startup"]))
        self.assertEqual(len(fake_heavy), len(staged_manifest["evidence"]["heavy_workloads"]))
        self.assertEqual(len(rg.FAST_INTERACTIVE_WORKLOADS), len(staged_manifest["evidence"]["interactive_workloads"]))
        self.assertIn("heavy_workloads", staged_manifest["evidence"]["aa_noise"])

        # Replacing control/bin/fx with candidate/fx must fail closed before any measurement.
        control_bin.write_bytes(binary)
        with self.assertRaisesRegex(rg.ReleaseGuardError, "control SHA-256.*matches candidate"):
            rg.fast_verify(
                train_dir=train_dir,
                output_dir=self.root / "bad-control-swap",
                target="x86_64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=rg.DEFAULT_CORPUS,
                hyperfine=fake_hyperfine,
            )
        control_bin.write_bytes(control_bytes)

        # Substring/dev --version output must be rejected (exact match required).
        for bad_ver in (f"{VERSION}-abcdef1 (dev)\n", f"fx {VERSION}\n", f"{VERSION}0\n"):
            with self.subTest(bad_version=bad_ver):
                bad_out = self.root / f"bad-ver-{abs(hash(bad_ver))}"
                with (
                    mock.patch.object(
                        rg.child_process,
                        "run",
                        return_value=_subprocess.CompletedProcess(["fx", "--version"], 0, bad_ver, ""),
                    ),
                    self.assertRaisesRegex(rg.ReleaseGuardError, "--version reported"),
                ):
                    rg.fast_verify(
                        train_dir=train_dir,
                        output_dir=bad_out,
                        target="x86_64-linux",
                        commit_sha=COMMIT,
                        version=VERSION,
                        corpus_path=rg.DEFAULT_CORPUS,
                        hyperfine=fake_hyperfine,
                    )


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
            fx = make_binary(target, linux_size)
            summary_path_for(target).write_text(
                json.dumps(make_split_opt_summary(target=target, binary=fx)),
                encoding="utf-8",
            )
            write_tarball(archives / rg.TARGET_TO_ARCHIVE[target], fx)

        mac_pre = make_binary("aarch64-macos", arm64_pre_size, signature="adhoc")
        summary_path_for("aarch64-macos").write_text(
            json.dumps(make_split_opt_summary(target="aarch64-macos", binary=mac_pre)),
            encoding="utf-8",
        )
        mac_signed = make_binary("aarch64-macos", arm64_pre_size + arm64_sign_delta, signature="developer_id")
        mac_signed_path = root / "signed-arm64"
        mac_signed_path.write_bytes(mac_signed)
        mac_archive = archives / rg.TARGET_TO_ARCHIVE["aarch64-macos"]
        write_tarball(mac_archive, mac_signed)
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
        write_tarball(intel_archive, intel_signed)
        rg.write_signing_proof(
            target="x86_64-macos",
            pre_sign_sha256=intel_pre_sha,
            pre_sign_size=len(intel_pre),
            binary_path=intel_signed_path,
            archive_path=intel_archive,
            output_path=proofs / rg.TARGET_TO_PROOF["x86_64-macos"],
        )
        return archives, manifests, proofs, intel_pre_sha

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
            stack.enter_context(mock.patch.object(rg, name, _ForbiddenPgsoModule(name)))
        return stack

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
                    "--corpus",
                    str(self.root / "does-not-exist-corpus.json"),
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

        # Legacy verify_manifest rejects split-opt mode.
        _sha, _size, m_errors = rg.verify_manifest(
            {},
            target="aarch64-linux",
            commit_sha=COMMIT,
            version=VERSION,
            corpus_sha256=None,
            label="aarch64-linux",
            mode="split-opt",
        )
        self.assertTrue(any("unsupported release mode" in err for err in m_errors))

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
                    corpus_path=self.root / "missing-corpus.json",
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
        missing_corpus = self.root / "nonexistent-corpus.json"

        with self._forbidden_pgso_patches():
            c_res = rg.check_split_opt_candidate(spath, bpath, "aarch64-linux", COMMIT, VERSION)
            self.assertEqual(c_res["status"], "passed")

            cc_res = rg.check_candidate(
                manifest_path=spath,
                binary_path=bpath,
                target="aarch64-linux",
                commit_sha=COMMIT,
                version=VERSION,
                corpus_path=missing_corpus,
                mode="split-opt",
            )
            self.assertEqual(cc_res["status"], "passed")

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
                corpus_path=missing_corpus,
                mode="split-opt",
            )
            self.assertEqual(cr_res["status"], "passed")


if __name__ == "__main__":
    unittest.main()
