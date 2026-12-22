"""Unit and workflow tests for scripts/release_guard.py."""

from __future__ import annotations

import dataclasses
import hashlib
import io
import json
import pathlib
import struct
import tarfile
import tempfile
import unittest
from unittest import mock

from scripts import release_guard as rg
from scripts.pgso import model, platforms, qualify, toolchain
from scripts.tests.workflow_text import WORKFLOWS, read_workflow, workflow_job

REPO_ROOT = pathlib.Path(__file__).resolve().parents[2]
RELEASE_PATH = WORKFLOWS / "release.yml"
DRY_RUN_PATH = WORKFLOWS / "release-dry-run.yml"
SIGN_FROM_RUN_PATH = WORKFLOWS / "sign-macos-arm64-from-run.yml"
RELEASE_DRAFT_PATH = REPO_ROOT / ".github" / "release-draft" / "release.yml"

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


def make_macho64(cputype: int, size: int = 1024, *, sections: tuple[str, ...] = ()) -> bytes:
    cmd = bytearray()
    ncmds = 0
    if sections:
        ncmds = 1
        cmdsize = 72 + 80 * len(sections)
        cmd.extend(struct.pack("<II", 0x19, cmdsize))  # LC_SEGMENT_64
        cmd.extend(b"__DATA".ljust(16, b"\x00"))
        cmd.extend(b"\x00" * 40)
        cmd.extend(struct.pack("<II", len(sections), 0))
        for sect in sections:
            cmd.extend(sect.encode("ascii").ljust(16, b"\x00"))
            cmd.extend(b"__DATA".ljust(16, b"\x00"))
            cmd.extend(b"\x00" * 48)
    total = max(size, 32 + len(cmd))
    buf = bytearray(total)
    struct.pack_into("<IIIIIIII", buf, 0, 0xFEEDFACF, cputype, 0, 2, ncmds, len(cmd), 0, 0)
    buf[32 : 32 + len(cmd)] = cmd
    return bytes(buf)


def make_binary(target: str, size: int = 4096, *, extra: bytes = b"", sections: tuple[str, ...] = (), strip_sections: bool = False) -> bytes:
    if target == "aarch64-linux":
        raw = bytearray(make_elf64(183, size, sections=sections, strip_sections=strip_sections))
    elif target == "x86_64-linux":
        raw = bytearray(make_elf64(62, size, sections=sections, strip_sections=strip_sections))
    elif target == "aarch64-macos":
        raw = bytearray(make_macho64(0x0100000C, size, sections=sections))
    elif target == "x86_64-macos":
        raw = bytearray(make_macho64(0x01000007, size, sections=sections))
    else:
        raise ValueError(target)
    if extra:
        raw[-len(extra) :] = extra
    return bytes(raw)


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
    startup = [{"name": f"startup-{name}", "passed": True} for name, _ in qualify.STARTUP_COMMANDS]
    heavy = [{"name": w.name, "passed": True} for plan in qualify.BENCHMARK_PLANS for w in plan.workloads]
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
            "candidate": {
                "version": version,
                "sha256": hashlib.sha256(binary).hexdigest(),
                "size": size_ev,
            },
        },
        "profile": {"sha256": "c" * 64, "size_bytes": 128, "merged_raw_profiles": 1},
        "corpus": {
            "manifest_sha256": corpus_sha,
            "training": {"passed": 1, "failed": 0, "skipped": 0, "results": [{"name": "direct-help", "status": "passed"}]},
            "candidate": {"passed": 1, "failed": 0, "skipped": 0, "results": [{"name": "direct-help", "status": "passed"}]},
        },
        "startup": startup,
        "heavy_workloads": heavy,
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

    mac_pre = make_binary("aarch64-macos", arm64_pre_size)
    mac_m = make_manifest(target="aarch64-macos", binary=mac_pre, corpus_sha=corpus_sha, extra_evidence=extra_evidence)
    (manifests / "aarch64-macos").mkdir()
    (manifests / "aarch64-macos" / "manifest.json").write_text(json.dumps(mac_m), encoding="utf-8")
    mac_signed = make_binary("aarch64-macos", arm64_pre_size + arm64_sign_delta)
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

    intel_pre = make_binary("x86_64-macos", 8192)
    intel_pre_sha = hashlib.sha256(intel_pre).hexdigest()
    intel_signed = make_binary("x86_64-macos", 8192 + 256)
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


class ReleaseGuardWorkflowWiringTests(unittest.TestCase):
    def _assert_release_workflow_guarded(self, path: pathlib.Path, arm64_linux_job: str) -> None:
        text = path.read_text(encoding="utf-8")

        pkg = workflow_job(text, "package-linux")
        self.assertIn("python3 -m scripts.release_guard check-candidate", pkg)
        self.assertLess(pkg.index("scripts.release_guard check-candidate"), pkg.index("tar -czf"))

        sign = workflow_job(text, "sign-macos")
        self.assertIn("python3 -m scripts.release_guard check-candidate", sign)
        self.assertLess(
            sign.index("scripts.release_guard check-candidate"),
            sign.index('scripts/sign-and-notarize-macos.sh "$RUNNER_TEMP/fx-pgso-aggregate/candidate/fx"'),
        )
        self.assertIn("release-proof-macos-x86_64", sign)
        self.assertIn("release-proof-macos-aarch64", sign)

        verify_text = workflow_job(text, "verify-release")
        self.assertIn("if: needs.check-version.outputs.needed == 'true'", verify_text)
        self.assertIn("actions: read", verify_text)
        self.assertIn("contents: read", verify_text)
        self.assertNotIn("contents: write", verify_text)
        self.assertIn(f"needs.{arm64_linux_job}.outputs.artifact-id", verify_text)
        self.assertIn("needs.build-linux-x86_64.outputs.artifact-id", verify_text)
        self.assertIn("needs.build-macos-arm64.outputs.artifact-id", verify_text)
        self.assertIn("python3 -m scripts.release_guard check-release", verify_text)
        self.assertIn("--proofs-dir", verify_text)
        self.assertIn("--intel-sha256", verify_text)

        rel_text = workflow_job(text, "release")
        self.assertIn("verify-release", rel_text.splitlines()[0])
        self.assertIn("actions: read", rel_text)
        guard_pos = rel_text.index("python3 -m scripts.release_guard check-release")
        self.assertLess(guard_pos, rel_text.index("Remove the verified release upload draft"))
        self.assertLess(guard_pos, rel_text.index("Create git tag"))
        self.assertLess(guard_pos, rel_text.index("Create GitHub Release"))
        self.assertLess(guard_pos, rel_text.index("Publish to CDN"))

    def test_release_yml_is_guarded(self) -> None:
        self._assert_release_workflow_guarded(RELEASE_PATH, "build-linux-aarch64")

    def test_release_draft_is_guarded(self) -> None:
        self._assert_release_workflow_guarded(RELEASE_DRAFT_PATH, "pgso-linux-arm64-aggregate")

    def test_sign_from_run_workflows_guard_arm64_binary_before_signing(self) -> None:
        for path, job_name in (
            (SIGN_FROM_RUN_PATH, "sign-macos-arm64"),
            (RELEASE_DRAFT_PATH, "sign-macos-arm64-from-run"),
        ):
            with self.subTest(path=path.name):
                job = workflow_job(path.read_text(encoding="utf-8"), job_name)
                self.assertIn("python3 -m scripts.release_guard check-binary", job)
                self.assertLess(
                    job.index("scripts.release_guard check-binary"),
                    job.index("scripts/sign-and-notarize-macos.sh"),
                )

    def test_dry_run_checks_candidates(self) -> None:
        text = DRY_RUN_PATH.read_text(encoding="utf-8")
        for job_name in ("package-linux", "check-macos-arm64"):
            with self.subTest(job=job_name):
                self.assertIn("python3 -m scripts.release_guard check-candidate", workflow_job(text, job_name))


if __name__ == "__main__":
    unittest.main()
