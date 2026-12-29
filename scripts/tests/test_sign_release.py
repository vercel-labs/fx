from __future__ import annotations
import base64, hashlib, json, os, pathlib, random, re, shlex, shutil, stat, subprocess, tempfile, unittest
from scripts.tests.workflow_text import has_line, run_script, workflow_job, workflow_step

ROOT = pathlib.Path(__file__).resolve().parents[2]; SCRIPT = ROOT / "scripts/sign-release.sh"
PLATFORMS = ("linux-aarch64", "linux-x86_64", "macos-aarch64", "macos-x86_64"); OUT_FILES = ("SHA256SUMS", "SHA256SUMS.sig")
OK_EVENTS = ["sign.start", "sign.input_verified", "sign.manifest_written", "sign.key_loaded", "sign.signed", "sign.self_verified"]
DEV_REF, STABLE_ARGS = "dev/" + "a" * 40, ("stable", "v0.0.22", "0.0.22", "0")
SEMVER = re.compile(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}")
OPENSSL = next((c for c in ("/opt/homebrew/bin/openssl", shutil.which("openssl") or "") if c and os.path.isfile(c) and "-rawin" in subprocess.run([c, "pkeyutl", "-help"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout), "")

def _seed(inp: pathlib.Path) -> dict[str, str]:
    inp.mkdir(parents=True, exist_ok=True); dig: dict[str, str] = {}
    for i, p in enumerate(PLATFORMS):
        n, d = f"fx-{p}.tar.gz", f"payload-{p}-{i}\n".encode()
        (inp / n).write_bytes(d); dig[p] = hashlib.sha256(d).hexdigest()
        (inp / f"{n}.sha256").write_text(f"{dig[p]}  {n}\n", "ascii")
    return dig

class TestSignRelease(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        if not OPENSSL: return
        td = tempfile.TemporaryDirectory(); cls.addClassCleanup(td.cleanup); d = pathlib.Path(td.name)
        kp, cls.pub, rp, cls.no_rawin = d / "k", d / "p", d / "r", d / "no-rawin"
        for cmd in (["genpkey", "-algorithm", "ED25519", "-out", kp], ["pkey", "-in", kp, "-pubout", "-out", cls.pub], ["genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", rp]):
            subprocess.run([OPENSSL, *map(str, cmd)], check=True, capture_output=True)
        cls.key_b64, cls.rsa_b64 = (base64.b64encode(p.read_bytes()).decode("ascii") for p in (kp, rp))
        kp.unlink(); rp.unlink()
        cls.no_rawin.write_text(f'#!/bin/sh\ncase "$*" in *pkeyutl*) exit 1;; esac\nexec {shlex.quote(OPENSSL)} "$@"\n', "utf-8"); cls.no_rawin.chmod(0o755)
    def _require(self) -> None:
        self.assertTrue(SCRIPT.is_file(), "missing scripts/sign-release.sh")
        if not OPENSSL: self.skipTest("openssl with -rawin required")
    def _run(self, td: pathlib.Path, args: list[str], key: object = ..., trace: pathlib.Path | None = None, ssl: str | None = None) -> subprocess.CompletedProcess[str]:
        sc = td / "scratch"; sc.mkdir(exist_ok=True)
        env = {k: v for k, v in os.environ.items() if k not in ("FX_SIGNING_KEY_BASE64", "FX_SIGN_TRACE_LOG")}
        env.update(FX_SIGNING_OPENSSL_BIN=ssl or OPENSSL, TMPDIR=str(sc), RUNNER_TEMP=str(sc))
        if isinstance(kv := self.key_b64 if key is ... else key, str): env["FX_SIGNING_KEY_BASE64"] = kv
        if trace is not None: env["FX_SIGN_TRACE_LOG"] = str(trace)
        return subprocess.run(["bash", str(SCRIPT), *args], cwd=td, env=env, capture_output=True, text=True)
    def _trace(self, path: pathlib.Path) -> list[object]:
        if not path.exists(): return []
        recs = [json.loads(ln) for ln in path.read_text("utf-8").splitlines()]
        self.assertTrue(all(r.get("v") == "sign.v1" for r in recs), recs)
        return [r.get("event") for r in recs]
    def _verify(self, sums: pathlib.Path, sig: pathlib.Path) -> int:
        return subprocess.run([OPENSSL, "pkeyutl", "-verify", "-pubin", "-inkey", str(self.pub), "-rawin", "-in", str(sums), "-sigfile", str(sig)], capture_output=True).returncode
    def _assert_fail(self, r: subprocess.CompletedProcess[str], out: pathlib.Path, tr: pathlib.Path, sc: pathlib.Path, tag: object, ends_err: bool = False) -> None:
        self.assertTrue(r.returncode != 0 and not any(sc.iterdir()) and not any(os.path.lexists(out / f) or os.path.lexists(pathlib.Path("/") / f) for f in OUT_FILES), (tag, r.returncode))
        evs = self._trace(tr)
        self.assertTrue((evs[-1:] == ["sign.error"] if ends_err else "sign.error" in evs) and "sign.signed" not in evs and "sign.self_verified" not in evs, (tag, evs, r.stderr))
    def test_valid_stable_and_dev(self) -> None:
        self._require()
        in_names = {f"fx-{p}.tar.gz{s}" for p in PLATFORMS for s in ("", ".sha256")}
        for ch, ref, ver, bld, key in (("stable", "v0.0.22", "0.0.22", "0", f"  {self.key_b64} \n"), ("dev", DEV_REF, "0.0.22", "42", f"\n{self.key_b64[:32]}\n{self.key_b64[32:]} \n")):
            with self.subTest(ch=ch), tempfile.TemporaryDirectory() as tmp:
                td = pathlib.Path(tmp); inp, out, tr, sc = td / "in", td / "out", td / "tr", td / "scratch"; dig = _seed(inp)
                want = (f"# fx-checksums-v1 channel={ch} ref={ref} version={ver} build={bld}\n" + "".join(f"{dig[p]}  {ref}/fx-{p}.tar.gz\n" for p in PLATFORMS)).encode("ascii")
                r = self._run(td, [str(inp), str(out), ch, ref, ver, bld], key=key, trace=tr)
                self.assertEqual((r.returncode, r.stdout, list(sc.iterdir())), (0, "", []), r.stderr); self.assertEqual({p.name for p in out.iterdir()}, set(OUT_FILES))
                sums, sig = out / "SHA256SUMS", out / "SHA256SUMS.sig"; sb, gb = sums.read_bytes(), sig.read_bytes()
                self.assertEqual((sb, len(gb), stat.S_IMODE(sums.stat().st_mode), stat.S_IMODE(sig.stat().st_mode), b"\r" in sb), (want, 64, 0o644, 0o644, False))
                bad = td / "bad"; bad.write_bytes(bytes([gb[0] ^ 1]) + gb[1:])
                evs = self._trace(tr)
                self.assertEqual((self._verify(sums, sig), self._verify(sums, bad) != 0, evs, "sign.error" in evs), (0, True, OK_EVENTS, False))
                before = set(td.iterdir())
                for dst in (out, inp, inp):
                    r2 = self._run(td, [str(inp), str(dst), ch, ref, ver, bld])
                    self.assertEqual((r2.returncode, r2.stdout), (0, ""), r2.stderr); self.assertEqual(((dst / "SHA256SUMS").read_bytes(), self._verify(dst / "SHA256SUMS", dst / "SHA256SUMS.sig")), (want, 0))
                self.assertEqual((set(td.iterdir()), list(sc.iterdir()), {p.name for p in out.iterdir()}, {p.name for p in inp.iterdir()}), (before, [], set(OUT_FILES), in_names | set(OUT_FILES)))
    def test_rejects_invalid_inputs(self) -> None:
        self._require(); t0, s0 = "fx-linux-aarch64.tar.gz", "fx-linux-aarch64.tar.gz.sha256"
        def sym(i, t): p = i / t0; p.rename(t / "real"); p.symlink_to(t / "real")
        def sc(fn): return lambda i, t: (p := i / s0).write_bytes(fn(p.read_bytes()))
        cases = [("chan", ("beta", "v0.0.22", "0.0.22", "0"), None, {}, None), ("st_bld", ("stable", "v0.0.22", "0.0.22", "1"), None, {}, None), ("dv_bld", ("dev", DEV_REF, "0.0.22", "0"), None, {}, None), ("lead0", ("stable", "v01.0.0", "01.0.0", "0"), None, {}, None), ("ref_mis", ("stable", "v0.0.23", "0.0.22", "0"), None, {}, None), ("ref_dev", ("dev", "dev/short", "0.0.22", "1"), None, {}, None),
                 ("missing", None, lambda i, t: (i / t0).unlink(), {}, None), ("extra", None, lambda i, t: (i / "fx-extra.tar.gz").write_bytes(b"x"), {}, None), ("dangle", None, lambda i, t: (i / "fx-extra.tar.gz").symlink_to("nope"), {}, None), ("sym_req", None, sym, {}, None), ("corrupt", None, sc(lambda b: (b"1" if b[0] == 48 else b"0") + b[1:]), {}, None), ("crlf", None, sc(lambda b: b.replace(b"\n", b"\r\n")), {}, None), ("upper", None, sc(lambda b: b[:64].upper() + b[64:]), {}, None),
                 ("no_key", None, None, {"key": None}, None), ("ws_key", None, None, {"key": " \n\t"}, None), ("bad_b64", None, None, {"key": "!!!not-b64!!!"}, None), ("rsa_key", None, None, {"key": self.rsa_b64}, None), ("no_rawin", None, None, {"ssl": str(self.no_rawin)}, None), ("dash_out", None, None, {}, "-out"), ("empty_out", None, None, {}, "")]
        for name, argv, mut, kw, oa in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as tmp:
                td = pathlib.Path(tmp); inp, tr = td / "in", td / "tr"; _seed(inp); out_s = str(td / "out") if oa is None else oa
                if mut: mut(inp, td)
                self._assert_fail(self._run(td, [str(inp), out_s, *(argv or STABLE_ARGS)], trace=tr, **kw), pathlib.Path("/") if out_s == "" else td / out_s, tr, td / "scratch", name)
    def test_fuzz_sidecar_and_args_fixed_seed(self) -> None:
        self._require(); rng = random.Random(20261228)
        muts = (lambda b: b.replace(b"\n", b"\r\n"), lambda b: b[: (k := rng.randrange(len(b)))] + b"\x00" + b[k:], lambda b: rng.randbytes(rng.randint(1, 96)), lambda b: b + b"extra\n", lambda b: b" " + b if rng.randint(0, 1) else b.replace(b"  ", b"\t"), lambda b: b[: rng.randrange(len(b))])
        pool = (("beta", "STABLE", "", "stable ", "dev\n"), ("v0.0.23", "0.0.22", "dev/" + "g" * 40, "dev/" + "A" * 40, "dev/" + "a" * 39, "../v0.0.22", ""), ("01.0.0", "0.0", "0.0.22-rc1", "v0.0.22", "0.02.0", "a.b.c", ""), ("0", "1", "-1", "01", "4294967296", "99999999999", "abc", ""))
        with tempfile.TemporaryDirectory() as tmp:
            td = pathlib.Path(tmp); inp, out, tr, sc = td / "in", td / "out", td / "tr", td / "scratch"; _seed(inp)
            for i in range(40):
                p = inp / f"fx-{rng.choice(PLATFORMS)}.tar.gz.sha256"; orig = p.read_bytes(); tr.unlink(missing_ok=True)
                while (bad := rng.choice(muts)(orig)) in (orig, orig.replace(b"  ", b" *")): pass
                p.write_bytes(bad); r = self._run(td, [str(inp), str(out), *STABLE_ARGS], trace=tr); p.write_bytes(orig)
                self._assert_fail(r, out, tr, sc, ("sc", i), ends_err=True)
            for i in range(40):
                tr.unlink(missing_ok=True)
                while True:
                    a = list(rng.choice([STABLE_ARGS, ("dev", DEV_REF, "0.0.22", "42")])); k = rng.randrange(4)
                    a[k] = rng.choice(pool[k]) if rng.randint(0, 2) else a[k] + rng.choice("! /0A\n")
                    if not (SEMVER.fullmatch(a[2]) and ((a[0] == "stable" and a[1] == f"v{a[2]}" and a[3] == "0") or (a[0] == "dev" and re.fullmatch(r"dev/[0-9a-f]{40}", a[1]) and re.fullmatch(r"[1-9][0-9]*", a[3]) and int(a[3]) <= 4294967295))): break
                self._assert_fail(self._run(td, [str(inp), str(out), *a], trace=tr), out, tr, sc, ("arg", i, a), ends_err=True)
            for i in range(15):
                d2 = td / f"k{i}"; _seed(d2); tr.unlink(missing_ok=True); m = i % 3; bk = self.key_b64 if m == 1 else rng.choice((base64.b64encode(rng.randbytes(rng.randint(0, 96))).decode(), "".join(rng.choices("ab!@#=\n ", k=rng.randint(1, 48))), self.key_b64[: rng.randrange(len(self.key_b64))]))
                if m: (d2 / f"fx-x{i}.tar.gz{rng.choice(('', '.sha256'))}").write_bytes(b"x") if i % 4 == 1 else ((d2 / f"fx-x{i}.tar.gz").symlink_to("nope") if i % 4 == 2 else (tp := d2 / f"fx-{rng.choice(PLATFORMS)}.tar.gz").rename(d2 / "r") and tp.symlink_to(d2 / "r"))
                self._assert_fail(self._run(td, [str(d2), str(out), *STABLE_ARGS], key=bk, trace=tr), out, tr, sc, ("kd", i, m), ends_err=True)
    def test_release_and_dev_workflow_signing_contract(self) -> None:
        rel = (ROOT / ".github/workflows/release.yml").read_text("utf-8"); sj, rj = workflow_job(rel, "sign-release"), workflow_job(rel, "release")
        self.assertTrue(has_line(sj, "environment: release-signing") and "FX_RELEASE_SIGNING_KEY_BASE64" in sj and "FX_RELEASE_SIGNING_KEY_BASE64" not in rj and "scripts/sign-release.sh" in sj)
        self.assertRegex(rj, r"(?m)^\s*needs:[^\n]*\bsign-release\b")
        gh = workflow_step(rj, "      - name: Create GitHub Release"); self.assertTrue(has_line(gh, "SHA256SUMS.sig") and has_line(gh, "SHA256SUMS"))
        pub = run_script(workflow_step(rj, "      - name: Publish to CDN"), "        "); up = pub[max(pub.find("for "), 0) :]
        si, su, la = up.find("SHA256SUMS.sig"), re.search(r"SHA256SUMS(?!\.sig)", up), up.find("latest.txt")
        self.assertTrue(0 <= si < (su.start() if su else -1) < la, (si, su, la))
        self.assertRegex(up[la:], r'HTTP_CODE"?\s*(?:-lt\s+200|-ge\s+300|!=\s*2|in\s+2)')
        dp = workflow_job((ROOT / ".github/workflows/dev.yml").read_text("utf-8"), "publish")
        self.assertTrue("FX_DEV_SIGNING_KEY_BASE64" in dp and all((rs := re.findall(rf"uses:\s*{a}@(\S+)", dp)) and all(re.fullmatch(r"[0-9a-f]{40}", x) for x in rs) for a in ("actions/checkout", "actions/download-artifact")))
        self.assertRegex(dp.split("-X PUT", 1)[0], r"(?s)(?:curl.{0,160}(?:-[A-Za-z]*[If]|--head|HEAD|http_code)|-[fe]\s).{0,240}SHA256SUMS")
