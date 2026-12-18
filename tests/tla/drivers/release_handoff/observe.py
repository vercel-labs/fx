"""Run the dry-run receiver and importer on temporary producers, with no network.

The coordinator's uploads to GitHub's staging draft are simulated: `fetch_for`
returns the uploaded files. Each external target gets one import per delivery
kind of the model, all with `--run-attempt 1`, the only attempt the external dry
run accepts. Two more cases must be refused at the command line: a release-mode
import, and an import of a fresh rerun (attempt 2) bundle. The draft's creation
and discard are GitHub steps. They are checked by the model, not here.
"""

import contextlib
import io
import json
import tempfile
from pathlib import Path

from scripts import release_handoff, release_inbox
from scripts.pgso.__main__ import load_read_only_manifest
from scripts.tests import test_release_handoff as fixture

DRY_RUN = "dry-run"
RELEASE = "release"
# Each target's bundle name, and the label the model uses for it.
TARGETS = (("aarch64-macos", "mac-arm"), ("x86_64-linux", "linux-x86"))
# The model's deliveries. "valid" is the good bundle.
KINDS = ("valid", "partial", "wrong-mode", "untrusted", "wrong-attempt", "wrong-digest")
# The only attempt the external dry run accepts. A GitHub rerun has a fresh run ID.
DRY_RUN_ATTEMPT = 1
RERUN_ATTEMPT = 2
RECEIVE_TIMEOUT_S = 5


def fetch_for(source, kind):
    def fetch(name, limit):
        if kind == "partial" and name == "native-tests.json":
            return None
        data = (source / name).read_bytes()
        if kind == "wrong-digest" and name == "candidate/fx":
            data += b"!"
        if kind == "untrusted" and name == "handoff.json.sig":
            data = b"bad signature"
        if len(data) > limit:
            raise ValueError("oversized test file")
        return data

    return fetch


def import_args(incoming, output, allowed, target, mode, run_attempt):
    return [
        "import-one",
        "--input-dir",
        str(incoming),
        "--output-dir",
        str(output),
        "--allowed-signers",
        str(allowed),
        "--target",
        target,
        "--mode",
        mode,
        "--run-id",
        str(fixture.TEST_RUN_ID),
        "--commit",
        fixture.TEST_COMMIT,
        "--run-attempt",
        str(run_attempt),
    ]


def run_import(args):
    """Return the importer's exit code. An argparse refusal is a SystemExit, which counts as refused."""
    try:
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            return release_handoff.main(args)
    except SystemExit as error:
        return error.code if isinstance(error.code, int) else 1


def import_once(source, root, allowed, target, kind, mode, run_attempt):
    """Import one bundle for one target. Return (accepted, signing_eligible)."""
    incoming, output = root / "incoming", root / "verified"
    try:
        release_inbox.receive(incoming, fetch_for(source, kind), timeout=RECEIVE_TIMEOUT_S, target=target)
    except ValueError:
        if output.exists():
            raise RuntimeError("refused input left output behind")
        return False, False
    if run_import(import_args(incoming, output, allowed, target, mode, run_attempt)) != 0:
        if output.exists():
            raise RuntimeError("refused input left output behind")
        return False, False
    load_read_only_manifest(output)
    receipt = json.loads((output / "verified-handoff.json").read_text())
    if receipt["target"] != target or receipt["mode"] != mode:
        raise RuntimeError("receiver changed the target or mode")
    return True, receipt["signing_eligible"]


def fresh_folder(root, label, name):
    folder = root / f"{label}-{name}"
    folder.mkdir()
    return folder


def write_bundle(root, target, mode, run_attempt, key, corpus):
    return fixture._write_bundle(
        root / target / f"{mode}-{run_attempt}",
        target=target,
        mode=mode,
        run_attempt=run_attempt,
        key_path=key,
        loaded_corpus=corpus,
    )


def observations():
    corpus = fixture.pgso_corpus.load_corpus(fixture.DEFAULT_CORPUS, repo_root=fixture.REPO_ROOT)
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        key, public = fixture._generate_ed25519_keypair(root)
        allowed = root / "signers"
        allowed.write_text(f"{fixture.TEST_SIGNER} {public}\n")
        rows, refusals = [], []
        for target, label in TARGETS:
            dry = write_bundle(root, target, DRY_RUN, DRY_RUN_ATTEMPT, key, corpus)
            release = write_bundle(root, target, RELEASE, DRY_RUN_ATTEMPT, key, corpus)
            rerun = write_bundle(root, target, DRY_RUN, RERUN_ATTEMPT, key, corpus)
            for kind in KINDS:
                source = {"wrong-mode": release, "wrong-attempt": rerun}.get(kind, dry)
                accepted, eligible = import_once(
                    source, fresh_folder(root, label, kind), allowed, target, kind, DRY_RUN, DRY_RUN_ATTEMPT
                )
                rows.append([label, kind, accepted, eligible])
            accepted, eligible = import_once(
                release, fresh_folder(root, label, "release-mode"), allowed, target, "valid", RELEASE, DRY_RUN_ATTEMPT
            )
            refusals.append([label, "release-mode", accepted, eligible])
            accepted, eligible = import_once(
                rerun, fresh_folder(root, label, "rerun"), allowed, target, "valid", DRY_RUN, RERUN_ATTEMPT
            )
            refusals.append([label, "rerun-attempt", accepted, eligible])
    return rows, refusals


if __name__ == "__main__":
    rows, refusals = observations()
    print(json.dumps({"observations": rows, "cli_refusals": refusals}))
