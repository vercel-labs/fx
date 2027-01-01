"""Decides whether an `architecture` pull request's size change may merge.

The binary must not grow without notice (fx-architect v2 rules, section 3).
Growth on any target needs one `Size reason:` line in the PR text, and growth
of 16 KB or more also needs the `size-ok` label, Pranit's OK. A size that
cannot be read may hide growth, so it fails too, unless the label accepts it.
"""

from __future__ import annotations

import pr_rules
import size_report

# The same 16 KB at which .github/actions/binary-size-report warns.
LABEL_GROWTH_BYTES = 16 * 1024
OK_LABEL = "size-ok"
REASON_FIELD = "Size reason"


def problems(sizes: list[size_report.TargetSize], labels: set[str], body: str) -> list[str]:
    """Every reason the sizes may not merge. A target in size_report.TARGETS
    with no size counts as unknown."""
    by_target = {size.target: size for size in sizes}
    approved = OK_LABEL in labels
    has_reason = len(pr_rules.field_values(body, REASON_FIELD)) == 1
    found = []
    for target in size_report.TARGETS:
        size = by_target.get(target)
        if size is None or size.delta_bytes is None:
            if not approved:
                why = size.note if size is not None else "no report for this target"
                found.append(
                    f"{target}: the size is unknown ({why}); the binary may have grown, "
                    f"so it must be measured, or the `{OK_LABEL}` label accepts it"
                )
            continue
        grown = size.delta_bytes
        if grown > 0 and not has_reason:
            found.append(f"{target} grows {grown:,} bytes and needs exactly one filled `{REASON_FIELD}:` line in the PR text")
        if grown >= LABEL_GROWTH_BYTES and not approved:
            found.append(f"{target} grows {grown:,} bytes, 16 KB or more, and needs the `{OK_LABEL}` label (Pranit's OK)")
    return found
