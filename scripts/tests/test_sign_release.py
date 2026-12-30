from __future__ import annotations
import base64, hashlib, json, os, pathlib, random, re, shlex, shutil, stat, subprocess, tempfile, unittest
from scripts import zig_text
from scripts.tests.workflow_text import has_line, permissions_entries, run_script, workflow_job, workflow_jobs, workflow_step
ROOT = pathlib.Path(__file__).resolve().parents[2]; SCRIPT = ROOT / "scripts/sign-release.sh"
PLATFORMS = ("linux-aarch64", "linux-x86_64", "macos-aarch64", "macos-x86_64"); OUT_FILES = ("SHA256SUMS", "SHA256SUMS.sig")
OK_EVENTS = ["sign.start", "sign.input_verified", "sign.manifest_written", "sign.key_loaded", "sign.signed", "sign.self_verified"]
DEV_REF, STABLE_ARGS = "dev/" + "a" * 40, ("stable", "v0.0.22", "0.0.22", "0")
DEV_ARGS = ("dev", DEV_REF, "0.0.22", "42")
PINNED_KEYS = (
    ("stable", "88f8d74038441faaebaab7132aa366071b2f4c84d45f544f7a808eccc9910c67"),
    ("stable", "797091e8eb6ae8f498b67c6f6d4c28dd9bd399223a967d4c2d18dac09cf7670b"),
    ("dev", "33f02f548190d425247fb9c305354c724690e6068dc8e754740245678b728f71"),
    ("dev", "b1c5ec4e9d6c3156888e165ceb1450782454deec578a83f98df90787501bb200"),
)
PINNED_HEX = [h for _, h in PINNED_KEYS]
FORBIDDEN_HEX = {
    "8a88e3dd7409f195fd52db2d3cba5d72ca6709bf1d94121bf3748801b40f6f5c",
    "8139770ea87d175f56a35466c34c7ecccb8d8a91b4ee37a25df60f5b8fc9b394",
}
STABLE_SPKI_B64 = (
    "MCowBQYDK2VwAyEAiPjXQDhEH6rrqrcTKqNmBxsvTITUX1RPeoCOzMmRDGc=",
    "MCowBQYDK2VwAyEAeXCR6Otq6PSYtnxvbUwo3ZvTmSI6ln1MLRjawJz3Zws=",
)
SEMVER = re.compile(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}")
OPENSSL = next((c for c in ("/opt/homebrew/bin/openssl", shutil.which("openssl") or "") if c and os.path.isfile(c) and "-rawin" in subprocess.run([c, "pkeyutl", "-help"], stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True).stdout), "")
def _assert_pinned_keys_match_zig(zig_text: str) -> None:
    m = re.search(r"(?m)^\s*(?:pub\s+)?const pinned_keys\b[^;]*;", zig_text)
    if not m: raise AssertionError("missing const pinned_keys")
    lits = re.findall(r'"([^"]*)"', m.group(0))
    got = [s.replace("\\x", "").lower() for s in lits if re.fullmatch(r"(?:\\x[0-9a-fA-F]{2}){32}", s)]
    if len(lits) != 4 or got != PINNED_HEX: raise AssertionError(f"pinned_keys mismatch: {got!r} != {PINNED_HEX!r}")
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
        cls.raw = SCRIPT
        if not (OPENSSL and SCRIPT.is_file()): return
        td = tempfile.TemporaryDirectory(); cls.addClassCleanup(td.cleanup); d = pathlib.Path(td.name)
        cls.keys: dict[str, tuple[str, pathlib.Path, str]] = {}
        for nm in ("s1", "s2", "d1", "d2", "unk"):
            kp, pp = d / f"{nm}.k", d / f"{nm}.p"
            subprocess.run([OPENSSL, "genpkey", "-algorithm", "ED25519", "-out", str(kp)], check=True, capture_output=True)
            subprocess.run([OPENSSL, "pkey", "-in", str(kp), "-pubout", "-out", str(pp)], check=True, capture_output=True)
            der = subprocess.run([OPENSSL, "pkey", "-pubin", "-in", str(pp), "-outform", "DER"], check=True, capture_output=True).stdout
            b64 = base64.b64encode(kp.read_bytes()).decode("ascii"); kp.unlink()
            cls.keys[nm] = (b64, pp, der[-32:].hex())
        rp = d / "r"
        subprocess.run([OPENSSL, "genpkey", "-algorithm", "RSA", "-pkeyopt", "rsa_keygen_bits:2048", "-out", str(rp)], check=True, capture_output=True)
        cls.rsa_b64 = base64.b64encode(rp.read_bytes()).decode("ascii"); rp.unlink()
        cls.secrets = tuple(v[0] for v in cls.keys.values()) + (cls.rsa_b64, "PRIVATE " + "KEY")
        src = SCRIPT.read_text("utf-8")
        for real_hex, nm in zip(PINNED_HEX, ("s1", "s2", "d1", "d2")):
            if src.count(real_hex) != 1: raise AssertionError(f"expected 1 occurrence of {real_hex}")
            src = src.replace(real_hex, cls.keys[nm][2])
        cls.patched = d / "sign-release.sh"; cls.patched.write_text(src, "utf-8"); cls.patched.chmod(0o755)
        q = shlex.quote(OPENSSL)
        for nm, body in (("no_rawin", 'case "$*" in *pkeyutl*) exit 1;; esac'), ("bad_verify", 'case "$*" in *"pkeyutl "*"-verify"*) exit 1;; esac'), ("sig63", f'case "$*" in *"pkeyutl "*"-sign"*) {q} "$@" || exit $?; o=""; p=""; for a in "$@"; do [ "$p" = "-out" ] && o=$a; p=$a; done; dd if="$o" of="$o.t" bs=63 count=1 2>/dev/null && mv "$o.t" "$o"; exit $?;; esac')):
            wp = d / nm; wp.write_text(f'#!/bin/sh\n{body}\nexec {q} "$@"\n', "utf-8"); wp.chmod(0o755); setattr(cls, nm, wp)
    def _require(self) -> None: self.assertTrue(SCRIPT.is_file() and OPENSSL, "missing sign-release.sh or openssl with -rawin")
    def _run(self, td: pathlib.Path, args: list[str], key: object = ..., trace: pathlib.Path | None = None, ssl: str | None = None, script: pathlib.Path | None = None, cwd: pathlib.Path | None = None) -> subprocess.CompletedProcess[str]:
        sc = td / "scratch"; sc.mkdir(exist_ok=True)
        env = {k: v for k, v in os.environ.items() if k not in ("FX_SIGNING_KEY_BASE64", "FX_SIGN_TRACE_LOG")}
        env.update(FX_SIGNING_OPENSSL_BIN=ssl or OPENSSL, TMPDIR=str(sc), RUNNER_TEMP=str(sc))
        if isinstance(kv := self.keys["s1"][0] if key is ... else key, str): env["FX_SIGNING_KEY_BASE64"] = kv
        if trace is not None: env["FX_SIGN_TRACE_LOG"] = str(trace)
        r = subprocess.run(["bash", str(script or self.patched), *args], cwd=cwd or td, env=env, capture_output=True, text=True)
        blob = r.stdout + r.stderr + (trace.read_text("utf-8", "replace") if trace and trace.exists() else ""); self.assertFalse(any(s in blob for s in self.secrets), "secret leaked")
        return r
    def _trace(self, path: pathlib.Path) -> list[object]:
        if not path.exists(): return []
        recs = [json.loads(ln) for ln in path.read_text("utf-8").splitlines()]
        self.assertTrue(all(r.get("v") == "sign.v1" for r in recs), recs)
        return [r.get("event") for r in recs]
    def _verify(self, sums: pathlib.Path, sig: pathlib.Path, pub: pathlib.Path) -> int: return subprocess.run([OPENSSL, "pkeyutl", "-verify", "-pubin", "-inkey", str(pub), "-rawin", "-in", str(sums), "-sigfile", str(sig)], capture_output=True).returncode
    def _assert_fail(self, r: subprocess.CompletedProcess[str], out: pathlib.Path, tr: pathlib.Path, sc: pathlib.Path, tag: object, ends_err: bool = False, forbid_ev: tuple[str, ...] | set[str] = ("sign.signed", "sign.self_verified"), err: str = "", allow_dir: bool = False) -> None:
        blob = r.stdout + r.stderr + (tr.read_text("utf-8", "replace") if tr.exists() else "")
        self.assertTrue(r.returncode != 0 and not any(sc.iterdir()) and err in r.stderr and not any(s in blob for s in self.secrets) and not any((os.path.lexists(out / f) and not (allow_dir and not (out / f).is_symlink() and (out / f).is_dir())) or os.path.lexists(pathlib.Path("/") / f) for f in OUT_FILES), (tag, r.returncode, r.stderr))
        evs = self._trace(tr); self.assertTrue((evs[-1:] == ["sign.error"] if ends_err else "sign.error" in evs) and all(ev not in evs for ev in forbid_ev), (tag, evs, r.stderr))
    def test_key_allowed_inside(self) -> None:
        self._require(); text = SCRIPT.read_text("utf-8"); lines = text.splitlines(keepends=True)
        cut = next(i for i, ln in enumerate(lines) if ln.lstrip().startswith('probe=0 '))
        s1, s2, d1, d2 = PINNED_HEX
        neg = [("stable", d1), ("stable", d2), ("dev", s1), ("dev", s2), ("stable", "0" * 64), ("dev", "0" * 64), ("stable", s1.upper()), ("stable", self.keys["s1"][2]), ("stable", "*"), ("stable", s1 + "0"), ("stable", ""), ("", s1), ("", ""), ("beta", s1), (f"stable:{s1}", ""), (f"stable:{s1[:8]}", s1[8:]), ("", f"stable:{s1}"), ("st", f"able:{s1}")]
        rng, valid, fuzz, hch = random.Random(20261228), set(PINNED_KEYS), [], "0123456789abcdefABCDEF*"
        while len(fuzz) < 30:
            ch, hx = rng.choice(PINNED_KEYS)
            if rng.randrange(3) == 0:
                ch = rng.choice(("beta", "STABLE", "DEV", "", "stable ", "dev\n", "stable:", "*")) if rng.randrange(2) else ch + rng.choice(" :*|\n0?")
            else:
                i = rng.randrange(len(hx))
                hx = rng.choice((hx[:i] + rng.choice(hch) + hx[i + 1 :], hx[:i], hx + rng.choice("0a:*|\n "), hx[:i] + rng.choice(":*?[| \n") + hx[i:], hx.upper(), "".join(rng.choices(hch, k=rng.randint(0, 70)))))
            if (ch, hx) not in valid: fuzz.append((ch, hx))
        all_cases = list(PINNED_KEYS) + neg + fuzz
        with tempfile.TemporaryDirectory() as tmp:
            fn = pathlib.Path(tmp) / "fn.sh"; fn.write_text("".join(lines[:cut]), "utf-8")
            argv = ["/bin/bash", "-c", 'source "$1"; shift; while [ "$#" -gt 0 ]; do rc=0; key_allowed "$1" "$2" || rc=$?; printf "%d\\n" "$rc"; shift 2; done', "_", str(fn)]
            for ch, hx in all_cases: argv.extend((ch, hx))
            r = subprocess.run(argv, capture_output=True, text=True); rcs = r.stdout.splitlines()
        self.assertEqual((r.returncode, r.stderr, len(rcs)), (0, "", len(all_cases)))
        for pair, rc in zip(PINNED_KEYS, rcs): self.assertEqual(rc, "0", (pair, rc))
        for pair, rc in zip(neg + fuzz, rcs[len(PINNED_KEYS) :]): self.assertNotEqual(rc, "0", (pair, rc))
        self.assertRegex(text, r"(?m)^#.*src/core/upgrade/upgrade_helpers\.zig")
        self.assertEqual(len(set(PINNED_HEX)), 4); self.assertTrue(set(PINNED_HEX).isdisjoint(FORBIDDEN_HEX))
        for hx, spki in zip((s1, s2), STABLE_SPKI_B64): self.assertEqual(base64.b64decode(spki).hex(), "302a300506032b6570032100" + hx)
        esc = lambda h: "".join(f"\\x{h[i : i + 2]}" for i in range(0, 64, 2))
        syn = f'const pinned_keys: [2][2][32]u8 = .{{ .{{ "{esc(s1)}".*, "{esc(s2)}".* }}, .{{ "{esc(d1)}".*, "{esc(d2)}".* }} }};\n'
        _assert_pinned_keys_match_zig(syn)
        bad_s1 = f"{int(s1[:2], 16) ^ 1:02x}" + s1[2:]
        with self.assertRaises(AssertionError): _assert_pinned_keys_match_zig(syn.replace(esc(s1), esc(bad_s1), 1))
        zig = ROOT / "src/core/upgrade/upgrade_helpers.zig"
        if zig.is_file() and "const pinned_keys" in (zt := zig_text.read(zig)): _assert_pinned_keys_match_zig(zt)
    def test_valid_stable_and_dev(self) -> None:
        self._require(); in_names = {f"fx-{p}.tar.gz{s}" for p in PLATFORMS for s in ("", ".sha256")}
        for args, kn, wrap in ((STABLE_ARGS, "s1", lambda k: f"  {k} \n"), (STABLE_ARGS, "s2", lambda k: k), (DEV_ARGS, "d1", lambda k: f"\n{k[:32]}\n{k[32:]} \n"), (DEV_ARGS, "d2", lambda k: k)):
            ch, ref, ver, bld = args; kb, pub, _ = self.keys[kn]
            with self.subTest(ch=ch, key=kn), tempfile.TemporaryDirectory() as tmp:
                td = pathlib.Path(tmp); inp, out, tr, sc = td / "in", td / "out", td / "tr", td / "scratch"; dig = _seed(inp)
                want = (f"# fx-checksums-v1 channel={ch} ref={ref} version={ver} build={bld}\n" + "".join(f"{dig[p]}  {ref}/fx-{p}.tar.gz\n" for p in PLATFORMS)).encode("ascii")
                r = self._run(td, [str(inp), str(out), ch, ref, ver, bld], key=wrap(kb), trace=tr)
                self.assertEqual((r.returncode, r.stdout, list(sc.iterdir())), (0, "", []), r.stderr); self.assertEqual({p.name for p in out.iterdir()}, set(OUT_FILES))
                sums, sig = out / "SHA256SUMS", out / "SHA256SUMS.sig"; sb, gb = sums.read_bytes(), sig.read_bytes()
                self.assertEqual((sb, len(gb), stat.S_IMODE(sums.stat().st_mode), stat.S_IMODE(sig.stat().st_mode), b"\r" in sb), (want, 64, 0o644, 0o644, False))
                bad = td / "bad"; bad.write_bytes(bytes([gb[0] ^ 1]) + gb[1:]); evs = self._trace(tr)
                self.assertEqual((self._verify(sums, sig, pub), self._verify(sums, bad, pub) != 0, evs, "sign.error" in evs), (0, True, OK_EVENTS, False))
                before = set(td.iterdir())
                for dst in (out, inp, inp):
                    r2 = self._run(td, [str(inp), str(dst), ch, ref, ver, bld], key=kb)
                    self.assertEqual((r2.returncode, r2.stdout), (0, ""), r2.stderr); self.assertEqual(((dst / "SHA256SUMS").read_bytes(), self._verify(dst / "SHA256SUMS", dst / "SHA256SUMS.sig", pub)), (want, 0))
                self.assertEqual((set(td.iterdir()), list(sc.iterdir()), {p.name for p in out.iterdir()}, {p.name for p in inp.iterdir()}), (before, [], set(OUT_FILES), in_names | set(OUT_FILES)))
    def test_rejects_invalid_inputs(self) -> None:
        self._require(); t0, s0 = "fx-linux-aarch64.tar.gz", "fx-linux-aarch64.tar.gz.sha256"
        wck = {"forbid_ev": ("sign.key_loaded", "sign.signed", "sign.self_verified"), "err": "wrong channel key"}
        def sym(i, t): p = i / t0; p.rename(t / "real"); p.symlink_to(t / "real")
        def sc(fn): return lambda i, t: (p := i / s0).write_bytes(fn(p.read_bytes()))
        cases = [("chan", ("beta", "v0.0.22", "0.0.22", "0"), None, {}), ("st_bld", ("stable", "v0.0.22", "0.0.22", "1"), None, {}), ("dv_bld", ("dev", DEV_REF, "0.0.22", "0"), None, {}), ("lead0", ("stable", "v01.0.0", "01.0.0", "0"), None, {}), ("ref_mis", ("stable", "v0.0.23", "0.0.22", "0"), None, {}), ("ref_dev", ("dev", "dev/short", "0.0.22", "1"), None, {}),
                 ("missing", None, lambda i, t: (i / t0).unlink(), {}), ("extra", None, lambda i, t: (i / "fx-extra.tar.gz").write_bytes(b"x"), {}), ("dangle", None, lambda i, t: (i / "fx-extra.tar.gz").symlink_to("nope"), {}), ("sym_req", None, sym, {}), ("corrupt", None, sc(lambda b: (b"1" if b[0] == 48 else b"0") + b[1:]), {}), ("crlf", None, sc(lambda b: b.replace(b"\n", b"\r\n")), {}), ("upper", None, sc(lambda b: b[:64].upper() + b[64:]), {}),
                 ("no_key", None, None, {"key": None}), ("ws_key", None, None, {"key": " \n\t"}), ("bad_b64", None, None, {"key": "!!!not-b64!!!"}), ("rsa_key", None, None, {"key": self.rsa_b64, "fk": {"forbid_ev": ("sign.key_loaded", "sign.signed", "sign.self_verified"), "err": "bad key"}}), ("no_rawin", None, None, {"ssl": str(self.no_rawin), "fk": {"forbid_ev": ("sign.manifest_written", "sign.signed", "sign.self_verified")}}),
                 ("verify_fail", None, None, {"ssl": str(self.bad_verify), "fk": {"forbid_ev": ("sign.self_verified",), "err": "verify failed"}}), ("sig63", None, None, {"ssl": str(self.sig63), "fk": {"err": "sign failed"}}), ("dir_out", None, lambda i, t: (t / "out/SHA256SUMS").mkdir(parents=True), {"fk": {"forbid_ev": (), "err": "bad out", "allow_dir": True}}), ("ro_out", None, lambda i, t: ((o := t / "out").mkdir(), o.chmod(0o555)), {"fk": {"forbid_ev": (), "err": "write failed"}}), ("sym_in", None, lambda i, t: (t / "sym_in").symlink_to(i), {"ia": "sym_in/"}), ("sym_out", None, lambda i, t: ((r := t / "real_out").mkdir(), (t / "sym_out").symlink_to(r)), {"oa": "sym_out/"}), ("dash_out", None, None, {"oa": "-out"}), ("empty_out", None, None, {"oa": ""}),
                 ("raw_st_s1", None, None, {"script": self.raw, "key": self.keys["s1"][0], "fk": wck}), ("raw_dv_d1", DEV_ARGS, None, {"script": self.raw, "key": self.keys["d1"][0], "fk": wck}),
                 ("cross_st_d1", None, None, {"key": self.keys["d1"][0], "fk": wck}), ("cross_st_d2", None, None, {"key": self.keys["d2"][0], "fk": wck}), ("cross_dv_s1", DEV_ARGS, None, {"key": self.keys["s1"][0], "fk": wck}), ("cross_dv_s2", DEV_ARGS, None, {"key": self.keys["s2"][0], "fk": wck}), ("unk_st", None, None, {"key": self.keys["unk"][0], "fk": wck}), ("unk_dv", DEV_ARGS, None, {"key": self.keys["unk"][0], "fk": wck})]
        for name, argv, mut, raw_kw in cases:
            with self.subTest(case=name), tempfile.TemporaryDirectory() as tmp:
                td = pathlib.Path(tmp); inp, tr, kw = td / "in", td / "tr", dict(raw_kw); _seed(inp); oa, ia, fk = kw.pop("oa", None), kw.pop("ia", None), kw.pop("fk", {}); in_s, out_s = str(inp) if ia is None else ia, str(td / "out") if oa is None else oa
                try:
                    mut and mut(inp, td); self._assert_fail(self._run(td, [in_s, out_s, *(argv or STABLE_ARGS)], trace=tr, **kw), pathlib.Path("/") if out_s == "" else td / out_s, tr, td / "scratch", name, **fk)
                finally:
                    if (td / "out").exists() and not (td / "out").is_symlink(): (td / "out").chmod(0o755)
    def test_fuzz_sidecar_and_args_fixed_seed(self) -> None:
        self._require(); rng = random.Random(20261228); s1_b64 = self.keys["s1"][0]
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
                    a = list(rng.choice([STABLE_ARGS, DEV_ARGS])); k = rng.randrange(4)
                    a[k] = rng.choice(pool[k]) if rng.randint(0, 2) else a[k] + rng.choice("! /0A\n")
                    if not (SEMVER.fullmatch(a[2]) and ((a[0] == "stable" and a[1] == f"v{a[2]}" and a[3] == "0") or (a[0] == "dev" and re.fullmatch(r"dev/[0-9a-f]{40}", a[1]) and re.fullmatch(r"[1-9][0-9]*", a[3]) and int(a[3]) <= 4294967295))): break
                self._assert_fail(self._run(td, [str(inp), str(out), *a], trace=tr), out, tr, sc, ("arg", i, a), ends_err=True)
            for i in range(15):
                d2 = td / f"k{i}"; _seed(d2); tr.unlink(missing_ok=True); m = i % 3; bk = s1_b64 if m == 1 else rng.choice((base64.b64encode(rng.randbytes(rng.randint(0, 96))).decode(), "".join(rng.choices("ab!@#=\n ", k=rng.randint(1, 48))), s1_b64[: rng.randrange(len(s1_b64))]))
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
    def test_verify_key_only(self) -> None:
        self._require(); q = shlex.quote(OPENSSL)
        probe_events = ["sign.start", "sign.key_loaded", "sign.signed", "sign.self_verified"]
        for kn, wrap in (("s1", lambda k: f"  {k} \n"), ("s2", lambda k: k)):
            kb, _, pub_hex = self.keys[kn]
            with self.subTest(ok=kn), tempfile.TemporaryDirectory() as tmp:
                td = pathlib.Path(tmp); run_cwd, tr, sc, cap = td / "cwd", td / "tr", td / "scratch", td / "signed.bin"
                run_cwd.mkdir(); sc.mkdir()
                cap_ssl = td / "cap_ssl"
                cap_ssl.write_text(f'#!/bin/sh\ncase "$*" in *"pkeyutl "*"-sign"*) p=""; for a in "$@"; do [ "$p" = "-in" ] && cp "$a" {shlex.quote(str(cap))}; p=$a; done;; esac\nexec {q} "$@"\n', "utf-8")
                cap_ssl.chmod(0o755)
                env = {k: v for k, v in os.environ.items() if k not in ("FX_SIGNING_KEY_BASE64", "FX_SIGN_TRACE_LOG")}
                env.update(FX_SIGNING_OPENSSL_BIN=str(cap_ssl), TMPDIR=str(sc), RUNNER_TEMP=str(sc), FX_SIGNING_KEY_BASE64=wrap(kb), FX_SIGN_TRACE_LOG=str(tr))
                r = subprocess.run(["bash", str(self.patched), "--verify-key-only", "stable"], cwd=run_cwd, env=env, capture_output=True, text=True)
                self.assertEqual((r.returncode, r.stdout, r.stderr, list(run_cwd.iterdir()), list(sc.iterdir())), (0, "", "", [], []), r.stderr)
                blob = r.stdout + r.stderr + tr.read_text("utf-8", "replace")
                self.assertFalse(any(s in blob for s in self.secrets + (pub_hex,)), "key material leaked")
                self.assertEqual(self._trace(tr), probe_events)
                signed = cap.read_bytes()
                self.assertEqual(signed, b"fx-release-key-probe-v1\n")
                self.assertFalse(signed.startswith(b"# fx-checksums-v1"))
        bad_cases = [
            ("dev_d1", ["--verify-key-only", "dev"], {"key": self.keys["d1"][0]}, "bad channel"),
            ("dev_s1", ["--verify-key-only", "dev"], {"key": self.keys["s1"][0]}, "bad channel"),
            ("empty_ch", ["--verify-key-only", ""], {}, "bad channel"),
            ("missing_arg", ["--verify-key-only"], {}, "usage"),
            ("extra_arg", ["--verify-key-only", "stable", "extra"], {}, "usage"),
            ("six_args_flag", ["--verify-key-only", "out", "stable", "v0.0.22", "0.0.22", "0"], {}, "usage"),
            ("unk", ["--verify-key-only", "stable"], {"key": self.keys["unk"][0]}, "wrong channel key"),
            ("d1", ["--verify-key-only", "stable"], {"key": self.keys["d1"][0]}, "wrong channel key"),
            ("d2", ["--verify-key-only", "stable"], {"key": self.keys["d2"][0]}, "wrong channel key"),
            ("raw_s1", ["--verify-key-only", "stable"], {"script": self.raw, "key": self.keys["s1"][0]}, "wrong channel key"),
            ("bad_b64", ["--verify-key-only", "stable"], {"key": "!!!not-b64!!!"}, "bad key"),
            ("empty_key", ["--verify-key-only", "stable"], {"key": ""}, "missing key"),
            ("ws_key", ["--verify-key-only", "stable"], {"key": " \n\t"}, "bad key"),
            ("no_key", ["--verify-key-only", "stable"], {"key": None}, "missing key"),
            ("rsa_key", ["--verify-key-only", "stable"], {"key": self.rsa_b64}, "bad key"),
            ("no_rawin", ["--verify-key-only", "stable"], {"ssl": str(self.no_rawin)}, "openssl lacks -rawin"),
            ("bad_verify", ["--verify-key-only", "stable"], {"ssl": str(self.bad_verify)}, "verify failed"),
            ("sig63", ["--verify-key-only", "stable"], {"ssl": str(self.sig63)}, "sign failed"),
        ]
        for name, args, kw, err in bad_cases:
            with self.subTest(bad=name), tempfile.TemporaryDirectory() as tmp:
                td = pathlib.Path(tmp); run_cwd, tr, sc = td / "cwd", td / "tr", td / "scratch"
                run_cwd.mkdir(); sc.mkdir()
                if name == "six_args_flag": (run_cwd / "--verify-key-only").mkdir()
                r = self._run(td, args, trace=tr, cwd=run_cwd, **kw)
                self._assert_fail(r, td / "out", tr, sc, name, forbid_ev=("sign.input_verified", "sign.manifest_written", "sign.self_verified"), err=err)
                self.assertEqual(r.stdout, "")
                self.assertEqual(list(run_cwd.iterdir()), [run_cwd / "--verify-key-only"] if name == "six_args_flag" else [])
    def test_validate_release_key_workflow_contract(self) -> None:
        rel = (ROOT / ".github/workflows/release.yml").read_text("utf-8")
        jobs = workflow_jobs(rel)
        vj = jobs["validate-release-key"]
        self.assertTrue(has_line(vj, "name: Validate stable release signing key", "    "))
        self.assertTrue(has_line(vj, "needs: [check-version]", "    "))
        self.assertTrue(has_line(vj, "if: needs.check-version.outputs.needed == 'true' && github.event_name == 'workflow_dispatch' && inputs.validate_only", "    "))
        self.assertTrue(has_line(vj, "runs-on: ubuntu-latest", "    "))
        self.assertTrue(has_line(vj, "timeout-minutes: 5", "    "))
        self.assertTrue(has_line(vj, "environment: release-signing", "    "))
        self.assertEqual(permissions_entries(vj, "    "), {"contents": "read"})
        self.assertIsNone(re.search(r"(?m)^    env:", vj))
        self.assertIsNone(re.search(r"(?m)^    outputs:", vj))
        shas = re.findall(r"uses:\s*actions/checkout@(\S+)", vj)
        self.assertTrue(len(shas) == 1 and re.fullmatch(r"[0-9a-f]{40}", shas[0]), shas)
        self.assertNotIn("upload-artifact", vj)
        self.assertNotIn("download-artifact", vj)
        self.assertRegex(vj, r"(?m)^        run:\s*(?:\./)?scripts/sign-release\.sh --verify-key-only stable$")
        self.assertIn("FX_RELEASE_SIGNING_KEY_BASE64", vj)
        secret_jobs = sorted(k for k, body in jobs.items() if "FX_RELEASE_SIGNING_KEY_BASE64" in body)
        self.assertEqual(secret_jobs, ["sign-release", "validate-release-key"])
        for downstream in ("release", "verify-release"):
            self.assertIsNone(re.search(r"(?m)^\s*needs:[^\n]*\bvalidate-release-key\b", jobs[downstream]), downstream)
