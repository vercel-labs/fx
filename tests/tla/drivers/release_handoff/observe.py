"""Run the receiver and importer on temporary producers, with no network.

Each mode has its own signer list. Each external target gets one import per
delivery kind of the model, all with `--run-attempt 1`, the only attempt either
run accepts. A bundle signed by the other run's key is imported as a separate
`signer_refusals` row. Two command-line cases per target must be refused: the
other run's mode, and a rerun attempt.

Every receipt reports signing_eligible=false in both modes. A receipt is never
authority to sign.

Simulated: the coordinator's uploads to GitHub's staging draft. `fetch_for`
returns the uploaded files. The draft's creation and discard are GitHub steps,
and they are checked by the model, not here.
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
MODES = (DRY_RUN, RELEASE)
# Each target's bundle name, and the label the model uses for it.
TARGETS = (("aarch64-macos", "mac-arm"), ("x86_64-linux", "linux-x86"))
# The model's deliveries of this run's own bundle. "valid" is the good bundle.
KINDS = ("valid", "partial", "wrong-mode", "untrusted", "wrong-attempt", "wrong-digest")
SIGNER_KIND = "other-signers"
# A rerun keeps the run ID and increments the attempt number.
RUN_ATTEMPT = 1
RERUN_ATTEMPT = 2
RECEIVE_TIMEOUT_S = 5
PRINCIPAL = {DRY_RUN: "dry-signer@example.com", RELEASE: "release-signer@example.com"}
KEY_NAME = {DRY_RUN: "id_ed25519_dry", RELEASE: "id_ed25519_release"}


def other(mode):
    return RELEASE if mode == DRY_RUN else DRY_RUN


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
            raise AssertionError(f"{name} exceeds the receiver limit")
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
            raise AssertionError("rejected upload left verified output")
        return False, False
    if run_import(import_args(incoming, output, allowed, target, mode, run_attempt)) != 0:
        if output.exists():
            raise AssertionError("rejected upload left verified output")
        return False, False
    load_read_only_manifest(output)
    receipt = json.loads((output / "verified-handoff.json").read_text())
    if receipt["target"] != target or receipt["mode"] != mode:
        raise AssertionError("receipt describes a different target or mode")
    return True, receipt["signing_eligible"]


def fresh_folder(root, name):
    folder = root / name
    folder.mkdir()
    return folder


def write_bundle(root, target, mode, run_attempt, signer_mode, keys, corpus):
    """A bundle for `mode` and `target`, signed by `signer_mode`'s key and principal."""
    return fixture._write_bundle(
        root / target / f"{mode}-{run_attempt}-{signer_mode}",
        target=target,
        mode=mode,
        run_attempt=run_attempt,
        signer=PRINCIPAL[signer_mode],
        key_path=keys[signer_mode],
        loaded_corpus=corpus,
    )


def observations_for(mode, root, corpus, keys, allowed):
    rows, refusals, signer_rows = [], [], []
    for target, label in TARGETS:
        own = write_bundle(root, target, mode, RUN_ATTEMPT, mode, keys, corpus)
        wrong_mode = write_bundle(root, target, other(mode), RUN_ATTEMPT, mode, keys, corpus)
        rerun = write_bundle(root, target, mode, RERUN_ATTEMPT, mode, keys, corpus)
        other_signer = write_bundle(root, target, mode, RUN_ATTEMPT, other(mode), keys, corpus)
        other_mode = write_bundle(root, target, other(mode), RUN_ATTEMPT, other(mode), keys, corpus)
        sources = {"wrong-mode": wrong_mode, "wrong-attempt": rerun}
        for kind in KINDS:
            accepted, eligible = import_once(
                sources.get(kind, own),
                fresh_folder(root, f"{mode}-{label}-{kind}"),
                allowed[mode],
                target,
                kind,
                mode,
                RUN_ATTEMPT,
            )
            rows.append([label, kind, accepted, eligible])
        accepted, eligible = import_once(
            other_signer, fresh_folder(root, f"{mode}-{label}-{SIGNER_KIND}"), allowed[mode], target, SIGNER_KIND, mode, RUN_ATTEMPT
        )
        signer_rows.append([label, SIGNER_KIND, accepted, eligible])
        accepted, eligible = import_once(
            other_mode, fresh_folder(root, f"{mode}-{label}-{other(mode)}-mode"), allowed[mode], target, "valid", other(mode), RUN_ATTEMPT
        )
        refusals.append([label, f"{other(mode)}-mode", accepted, eligible])
        accepted, eligible = import_once(
            rerun, fresh_folder(root, f"{mode}-{label}-rerun"), allowed[mode], target, "valid", mode, RERUN_ATTEMPT
        )
        refusals.append([label, "rerun-attempt", accepted, eligible])
    return {"observations": rows, "cli_refusals": refusals, "signer_refusals": signer_rows}


def observe_all():
    corpus = fixture.pgso_corpus.load_corpus(fixture.DEFAULT_CORPUS, repo_root=fixture.REPO_ROOT)
    with tempfile.TemporaryDirectory() as td:
        root = Path(td)
        keys, allowed = {}, {}
        for mode in MODES:
            key, public = fixture._generate_ed25519_keypair(root, KEY_NAME[mode])
            keys[mode] = key
            allowed[mode] = root / f"signers-{mode}"
            allowed[mode].write_text(f"{PRINCIPAL[mode]} {public}\n")
        return {mode: observations_for(mode, root, corpus, keys, allowed) for mode in MODES}


if __name__ == "__main__":
    print(json.dumps(observe_all()))
