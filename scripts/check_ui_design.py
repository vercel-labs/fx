"""Validate the modular fx terminal UI design system under src/ui/."""

from __future__ import annotations

import pathlib
import re
import sys

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent

RULE_DEF_RE = re.compile(r"^\s*-\s+\*\*(UI-[A-Z0-9]+(?:\.[0-9]+|-[0-9]+))\b", re.MULTILINE)
RULE_REF_RE = re.compile(r"\b(UI-[A-Z0-9]+(?:\.[0-9]+|-[0-9]+))\b")
MD_LINK_RE = re.compile(r"\[[^\]]+\]\(([^)#\s]+)(?:#[^)\s]+)?\)")
CODE_PATH_RE = re.compile(r"`((?:src|tests|scripts)/[A-Za-z0-9_./-]+\.[A-Za-z0-9]+)`")


def check_repo(root: pathlib.Path) -> list[str]:
    """Return a list of design-system integrity errors for `root`."""
    errors: list[str] = []

    ui_dir = root / "src" / "ui"
    design_index = ui_dir / "DESIGN.md"
    ui_agents = ui_dir / "AGENTS.md"
    root_agents = root / "AGENTS.md"
    design_dir = ui_dir / "design"
    contract_tests = ui_dir / "design_contract_tests.zig"

    for required in (design_index, ui_agents, root_agents, contract_tests):
        if not required.is_file():
            errors.append(f"missing required file: {required.relative_to(root)}")
    if not design_dir.is_dir():
        errors.append("missing required directory: src/ui/design")
        return errors
    if errors:
        return errors

    design_docs = sorted(design_dir.glob("*.md"))
    if not design_docs:
        errors.append("src/ui/design contains no markdown specs")
        return errors

    root_agents_text = root_agents.read_text(encoding="utf-8")
    for expected in ("src/ui/AGENTS.md", "src/ui/DESIGN.md"):
        if expected not in root_agents_text:
            errors.append(f"AGENTS.md must link to {expected}")

    all_spec_docs = [design_index, ui_agents, *design_docs]
    rule_defs: dict[str, pathlib.Path] = {}
    linked_design_docs: set[pathlib.Path] = set()

    for doc in all_spec_docs:
        rel_doc = doc.relative_to(root)
        text = doc.read_text(encoding="utf-8")

        for match in RULE_DEF_RE.finditer(text):
            rule_id = match.group(1)
            if rule_id in rule_defs:
                prev = rule_defs[rule_id].relative_to(root)
                errors.append(f"duplicate rule ID {rule_id}: defined in {prev} and {rel_doc}")
            else:
                rule_defs[rule_id] = doc

        for match in MD_LINK_RE.finditer(text):
            target = match.group(1)
            if target.startswith(("http://", "https://", "mailto:")):
                continue
            resolved = (doc.parent / target).resolve()
            if not resolved.exists():
                errors.append(f"broken link in {rel_doc}: {target}")
            elif doc == design_index and resolved.parent == design_dir.resolve():
                linked_design_docs.add(resolved)

        for match in CODE_PATH_RE.finditer(text):
            rel_path = match.group(1)
            if not (root / rel_path).exists():
                errors.append(f"missing referenced repo path in {rel_doc}: {rel_path}")

    for doc in design_docs:
        if doc.resolve() not in linked_design_docs:
            errors.append(f"unindexed design spec not linked from src/ui/DESIGN.md: {doc.relative_to(root)}")

    if not rule_defs:
        errors.append("no UI-* rule definitions found under src/ui/")

    contract_text = contract_tests.read_text(encoding="utf-8")
    cited_rules = sorted(set(RULE_REF_RE.findall(contract_text)))
    if not cited_rules:
        errors.append("src/ui/design_contract_tests.zig must cite at least one UI-* rule ID")
    for rule_id in cited_rules:
        if rule_id not in rule_defs:
            errors.append(f"src/ui/design_contract_tests.zig cites undefined rule ID: {rule_id}")

    return errors


def main(argv: list[str] | None = None) -> int:
    root = pathlib.Path(argv[0]).resolve() if argv else REPO_ROOT
    errors = check_repo(root)
    if errors:
        for err in errors:
            print(f"check_ui_design: {err}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
