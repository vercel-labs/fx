"""Select one immutable artifact from the producer chosen for this release."""

import os
import re
from pathlib import Path


def main() -> None:
    env = os.environ
    if env["EXTERNAL"] == "true" and env["GITHUB_RUN_ATTEMPT"] == "1":
        selected, unused = "RECEIVED", "HOSTED"
    elif env["EXTERNAL"] == "false":
        selected, unused = "HOSTED", "RECEIVED"
    else:
        raise SystemExit("An external release needs a fresh version push.")

    artifact = env[selected + "_ID"]
    if (env[selected + "_RESULT"] != "success" or env[unused + "_RESULT"] != "skipped"
            or env[unused + "_ID"] or not re.fullmatch(r"[1-9][0-9]*", artifact)):
        raise SystemExit("Expected one verified release artifact from the selected builder.")
    with Path(env["GITHUB_OUTPUT"]).open("a", encoding="ascii") as output:
        print(f"artifact-id={artifact}", file=output)


if __name__ == "__main__":
    main()
