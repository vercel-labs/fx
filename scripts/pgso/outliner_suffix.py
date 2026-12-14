"""AArch64 outliner suffix sharing on PGSO assembly before `llvm-mc`.

MachineOutliner leaves small `OUTLINED_FUNCTION_*` helpers whose entire body
equals the tail of a longer helper. Redirecting direct `b`/`bl` sites from the
small helper to `<big>+<offset>` lets the linker dead-strip the small helper
with zero extra runtime instructions.
"""
from __future__ import annotations

import collections
import pathlib
import re
import struct
from collections.abc import Iterable

from scripts.pgso.model import PgsoError, path_error

N_COLD_FUNC = 0x0400
MAX_MACHO_BRANCH_ADDEND = 0x7FFFFF
MAX_HELPER_INSNS = 256

# Explicit allowlist of pure 4-byte AArch64 mnemonics (no control flow, no
# PC-relative loads/adr, no PAC/BTI/system/trap instructions).
_PURE_ALU_OPS = frozenset(
    "adc add adds and ands asr bfi bfxil bic bics ccmn ccmp cinc clrex clz cmn "
    "cmp csel cset csinc csinv csneg eor extr lsl lsr madd mov movk movn movz "
    "msub mul mvn neg orn orr rev rev16 rev32 ror sbc sbcs sbfiz sbfx sdiv "
    "smaddl smsubl smulh smull sub subs sxtb sxth sxtw tst ubfiz ubfx udiv "
    "umaddl umsubl umulh umull add.2d add.4s addp addp.2s addv addv.8b and.8b "
    "and.16b bic.2s bic.4h bif.16b bsl.8b bsl.16b cmeq.8b cmeq.16b cmhi "
    "cmhi.2s cmlt cmlt.2d cmlt.8b cnt cnt.8b cnt.16b dup dup.2d dup.2s eor.8b "
    "eor.16b eor3.16b ext ext.16b fadd fcmp fcsel fdiv fmov fmul frinta fsub "
    "mov.16b mov.8b mov.b mov.d mov.h mov.s movi movi.16b movi.2d movi.2s "
    "movi.8b mul.2s mvn.16b orr.16b orr.8b shl shl.2d shl.8b tbl uaddlp uaddw "
    "uaddw.4s udot.4s umaxp umaxp.2s umaxv umaxv.16b umaxv.8b uminv.16b "
    "uminv.8b ushl ushl.2d ushll ushll.2d ushll.4s ushll.8h ushll2.2d uzp1 "
    "uzp1.4s uzp1.8b uzp1.8h xtn xtn.2s xtn.4h xtn.8b xtn2 xtn2.16b zip1 zip2 "
    "zip2.16b".split()
)

# Memory operations require `[` in operands (register addressing; rejects literal-pool loads).
_MEM_OPS = frozenset(
    "casa casal casalb casalh casl ld1 ld1.s ldadd ldaddal ldaddl ldapr ldaprb "
    "ldaprh ldar ldarb ldarh ldaxr ldaxrb ldaxrh ldclral ldp ldr ldrb ldrh "
    "ldrsb ldrsh ldrsw ldur ldurb ldurh ldursb ldursh ldursw ldxr ldxrb ldxrh "
    "st1 stlr stlrb stlrh stlur stlurb stlurh stlxr stlxrb stlxrh stp str strb "
    "strh stur sturb sturh stxr stxrb stxrh swp swpa swpal swpalb swpalh swpl".split()
)

_SAFE_BODY_DIRECTIVES = frozenset(
    ".cfi_startproc .cfi_endproc .size .loc .file .type".split()
)
_DEF_METADATA_DIRECTIVES = (".section", ".type", ".size", ".p2align", ".align", ".local")
_LABEL_DEF_RE = re.compile(r'^("(?:[^"\\]|\\.)*"|[A-Za-z0-9_.$]+):')
_LOCAL_LABEL_RE = re.compile(r"(?:^|[^A-Za-z0-9_])\.?L(?:BB|JTI|tmp|eh_|loh)[0-9_]")
_LOH_LABEL_RE = re.compile(r"\b\.?Lloh[0-9_]+\b")
_OUTLINED_TOKEN_RE = re.compile(r"\b_?OUTLINED_FUNCTION_[0-9_]+\b")
_PLAIN_ASM_SYM_RE = re.compile(r"^[A-Za-z0-9_.$]+$")
_IR_TRIPLE_RE = re.compile(r'^target triple = "([^"]+)"', re.MULTILINE)
_IR_CPU_RE = re.compile(r'"target-cpu"="([^"]+)"')
_IR_ATTR_GROUP_RE = re.compile(r"^attributes #(\d+) = \{([^}]*)\}", re.MULTILINE)
_IR_DEFINE_NAME_RE = re.compile(r'@("(?:[^"\\]|\\.)*"|[^(\s]+)\(')
_IR_HEX_ESCAPE_RE = re.compile(rb"\\([0-9A-Fa-f]{2}|\\)")
_ASM_ESCAPE_RE = re.compile(r"\\(.)")


class OutlinerSuffixError(PgsoError):
    """Raised when outliner suffix sharing fails closed and must fall back."""


def _unescape_asm_symbol(token: str) -> str:
    if len(token) >= 2 and token[0] == '"' and token[-1] == '"':
        return _ASM_ESCAPE_RE.sub(r"\1", token[1:-1])
    return token


def _format_asm_symbol(name: str) -> str:
    if _PLAIN_ASM_SYM_RE.fullmatch(name):
        return name
    return '"' + name.replace("\\", "\\\\").replace('"', '\\"') + '"'


def _read_raw_text(path: pathlib.Path, label: str) -> str:
    """Read raw bytes via 1:1 latin-1 mapping so every byte 0x00..0xFF round-trips."""
    try:
        return path.read_bytes().decode("latin-1")
    except OSError as error:
        raise OutlinerSuffixError(f"could not read {label}: {path_error(path, error)}") from error


def _write_raw_text(path: pathlib.Path, text: str, label: str) -> None:
    """Write latin-1 text back as exact raw bytes without newline translation."""
    try:
        path.write_bytes(text.encode("latin-1"))
    except OSError as error:
        raise OutlinerSuffixError(f"could not write {label}: {path_error(path, error)}") from error


def _decode_ir_name(raw_token: str) -> str:
    if not (len(raw_token) >= 2 and raw_token[0] == '"' and raw_token[-1] == '"'):
        return raw_token
    inner = raw_token[1:-1].encode("latin-1")
    decoded = _IR_HEX_ESCAPE_RE.sub(
        lambda m: b"\\" if m.group(1) == b"\\" else bytes((int(m.group(1), 16),)),
        inner,
    )
    return decoded.decode("latin-1")


def parse_ir_target_info(ir_path: pathlib.Path) -> tuple[str, str | None]:
    """Return `(target_triple, target_cpu)` from textual LLVM IR, or fail closed."""
    text = _read_raw_text(ir_path, "profile-use IR")
    triple_match = _IR_TRIPLE_RE.search(text[:8192])
    if triple_match is None:
        raise OutlinerSuffixError("profile-use IR is missing target triple")
    cpus = set(_IR_CPU_RE.findall(text))
    if len(cpus) > 1:
        raise OutlinerSuffixError(f"profile-use IR has multiple target CPUs: {sorted(cpus)}")
    return triple_match.group(1), (next(iter(cpus)) if cpus else None)


def parse_ir_cold_symbols(ir_path: pathlib.Path) -> set[str]:
    """Return exact Mach-O assembly symbol names for every `cold` defined IR function."""
    text = _read_raw_text(ir_path, "profile-use IR")
    cold_groups = {m.group(1) for m in _IR_ATTR_GROUP_RE.finditer(text) if "cold" in m.group(2).split()}
    cold_symbols: set[str] = set()
    for line in text.splitlines():
        if not line.startswith("define "):
            continue
        name_match = _IR_DEFINE_NAME_RE.search(line)
        close_paren = line.rfind(")")
        if name_match is None or close_paren < 0:
            continue
        tail_tokens = line[close_paren + 1:].split()
        if "cold" not in tail_tokens and not any(t.startswith("#") and t[1:] in cold_groups for t in tail_tokens):
            continue
        prefix_tokens = line[:name_match.start()].split()
        if "available_externally" in prefix_tokens:
            continue
        is_private = "private" in prefix_tokens
        cold_symbols.add(("l_" if is_private else "_") + _decode_ir_name(name_match.group(1)))
    return cold_symbols


def read_macho_cold_symbols(obj_path: pathlib.Path) -> set[str]:
    """Read every symbol with `N_COLD_FUNC` (`0x0400`) from a 64-bit Mach-O `.o`."""
    try:
        raw = obj_path.read_bytes()
    except OSError as error:
        raise OutlinerSuffixError(f"could not read Mach-O object: {path_error(obj_path, error)}") from error
    if len(raw) < 32 or struct.unpack_from("<I", raw, 0)[0] != 0xFEEDFACF:
        raise OutlinerSuffixError("object is not a 64-bit little-endian Mach-O")
    offset = 32
    for _ in range(struct.unpack_from("<I", raw, 16)[0]):
        if offset + 8 > len(raw):
            raise OutlinerSuffixError("truncated Mach-O load command")
        cmd, cmdsize = struct.unpack_from("<II", raw, offset)
        if cmdsize < 8 or offset + cmdsize > len(raw):
            raise OutlinerSuffixError("invalid Mach-O load command size")
        if cmd == 2:
            if cmdsize < 24:
                raise OutlinerSuffixError("truncated Mach-O LC_SYMTAB")
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", raw, offset + 8)
            if symoff + nsyms * 16 > len(raw) or stroff + strsize > len(raw):
                raise OutlinerSuffixError("Mach-O symbol or string table out of bounds")
            cold: set[str] = set()
            for idx in range(nsyms):
                strx, _nt, _ns, ndesc, _nv = struct.unpack_from("<IBBHQ", raw, symoff + idx * 16)
                if ndesc & N_COLD_FUNC:
                    if strx >= strsize:
                        raise OutlinerSuffixError("Mach-O symbol string offset out of bounds")
                    nul = raw.find(b"\x00", stroff + strx, stroff + strsize)
                    if nul < 0:
                        raise OutlinerSuffixError("unterminated Mach-O symbol string")
                    cold.add(raw[stroff + strx:nul].decode("latin-1"))
            return cold
        offset += cmdsize
    raise OutlinerSuffixError("Mach-O object has no LC_SYMTAB")


def verify_macho_cold_symbols(obj_path: pathlib.Path, *, expected: set[str]) -> None:
    """Fail closed unless `obj_path`'s `N_COLD_FUNC` symbol set matches `expected` exactly."""
    actual = read_macho_cold_symbols(obj_path)
    if actual != expected:
        raise OutlinerSuffixError(
            f"Mach-O N_COLD_FUNC mismatch: expected {len(expected)}, got {len(actual)} "
            f"(missing={sorted(expected - actual)[:3]}, extra={sorted(actual - expected)[:3]})"
        )


def _strip_comment(line: str, *, is_macos: bool) -> str:
    text = line.split("//", 1)[0]
    if is_macos:
        text = text.split(";", 1)[0]
    return text.strip()


def _parse_clean_helper(lines: list[str], start: int, end: int, *, is_macos: bool) -> tuple[tuple[str, ...], set[str]]:
    seq: list[str] = []
    inner_labels: set[str] = set()
    eligible = True
    for idx in range(start + 1, end):
        code = _strip_comment(lines[idx], is_macos=is_macos)
        if not code:
            continue
        if not is_macos and ";" in code:
            eligible = False
            continue
        if code.endswith(":"):
            if not code.startswith((".Lfunc_end", "Lfunc_end")):
                inner_labels.add(code[:-1])
                eligible = False
            continue
        if code.startswith("."):
            if code.split()[0] not in _SAFE_BODY_DIRECTIVES:
                eligible = False
            continue
        if not eligible or len(seq) >= MAX_HELPER_INSNS or (seq and seq[-1].split()[0] in ("ret", "b")):
            eligible = False
            continue
        parts = code.split(None, 1)
        op, rest = parts[0], (re.sub(r"\s+", " ", parts[1]) if len(parts) > 1 else "")
        if _LOCAL_LABEL_RE.search(rest) or "@GOT" in rest or ":got:" in rest or "GOTPAGE" in rest:
            eligible = False
            continue
        if (
            (op == "ret" and not rest)
            or (op == "b" and rest and _PLAIN_ASM_SYM_RE.fullmatch(rest))
            or (op == "adrp" and rest)
            or (op in _MEM_OPS and "[" in rest)
            or op in _PURE_ALU_OPS
        ):
            seq.append(f"{op} {rest}" if rest else op)
        else:
            eligible = False
    if not eligible or len(seq) < 2 or seq[-1].split()[0] not in ("ret", "b"):
        return (), inner_labels
    return tuple(seq), inner_labels


def rewrite_assembly(
    in_asm: pathlib.Path,
    out_asm: pathlib.Path,
    *,
    is_macos: bool,
    ir_path: pathlib.Path | None = None,
    order_symbols: Iterable[str] = (),
    apply_rewrites: bool = True,
) -> dict[str, object]:
    """Rewrite safe `OUTLINED_FUNCTION_*` suffixes in `in_asm` and write `out_asm`."""
    lines = _read_raw_text(in_asm, "candidate assembly").splitlines(keepends=True)
    out_pat = re.compile(r"^_OUTLINED_FUNCTION_[0-9_]+$" if is_macos else r"^OUTLINED_FUNCTION_[0-9_]+$")

    all_defined: dict[str, int] = collections.Counter()
    set_aliases: list[tuple[str, str]] = []
    outlined_ranges: dict[str, tuple[int, int]] = {}
    cur_out: str | None = None
    cur_start = 0
    for idx, line in enumerate(lines):
        if line and not line[0].isspace() and not line.startswith((".", "/", ";")):
            m = _LABEL_DEF_RE.match(line)
            if m:
                sym = _unescape_asm_symbol(m.group(1))
                all_defined[sym] += 1
                if cur_out is not None:
                    outlined_ranges[cur_out] = (cur_start, idx)
                    cur_out = None
                if out_pat.fullmatch(sym):
                    cur_out, cur_start = sym, idx
                continue
        if is_macos:
            code = _strip_comment(line, is_macos=True)
            if code.startswith((".set ", ".set\t")) and "," in code:
                alias_tok, target_tok = (part.strip() for part in code[4:].split(",", 1))
                set_aliases.append((_unescape_asm_symbol(alias_tok), _unescape_asm_symbol(target_tok)))
            elif " = " in code and not line[0].isspace():
                alias_tok, target_tok = (part.strip() for part in code.split(" = ", 1))
                set_aliases.append((_unescape_asm_symbol(alias_tok), _unescape_asm_symbol(target_tok)))
        if cur_out is not None:
            stripped = line.lstrip()
            if stripped.startswith((".size", ".cfi_endproc")) or "-- End function" in line:
                outlined_ranges[cur_out] = (cur_start, idx + 1)
                cur_out = None
    if cur_out is not None:
        outlined_ranges[cur_out] = (cur_start, len(lines))

    cold_symbols: set[str] = set()
    expected_cold_symbols: set[str] = set()
    if is_macos and ir_path is not None:
        cold_symbols = parse_ir_cold_symbols(ir_path)
        missing = sorted(sym for sym in cold_symbols if all_defined.get(sym, 0) == 0)
        ambiguous = sorted(sym for sym in cold_symbols if all_defined.get(sym, 0) > 1)
        if missing:
            raise OutlinerSuffixError(f"cold IR functions missing from assembly ({len(missing)}): {missing[:3]}")
        if ambiguous:
            raise OutlinerSuffixError(f"cold IR functions defined multiple times ({len(ambiguous)}): {ambiguous[:3]}")
        expected_cold_symbols = set(cold_symbols)
        changed = True
        while changed:
            changed = False
            for alias_sym, target_sym in set_aliases:
                if target_sym in expected_cold_symbols and alias_sym not in expected_cold_symbols:
                    expected_cold_symbols.add(alias_sym)
                    changed = True

    direct_callers: dict[str, list[int]] = collections.defaultdict(list)
    refused: set[str] = set(order_symbols)
    loh_labels_used: set[str] = set()
    for idx, line in enumerate(lines):
        stripped = line.lstrip()
        if stripped.startswith(".loh"):
            loh_labels_used.update(_LOH_LABEL_RE.findall(stripped))
        if "OUTLINED_FUNCTION_" not in line:
            continue
        code = _strip_comment(line, is_macos=is_macos)
        if not code or code.startswith(_DEF_METADATA_DIRECTIVES):
            continue
        if not is_macos and ";" in code:
            refused.update(_OUTLINED_TOKEN_RE.findall(code))
            continue
        m_lbl = _LABEL_DEF_RE.match(line)
        if m_lbl and out_pat.fullmatch(_unescape_asm_symbol(m_lbl.group(1))):
            continue
        toks = _OUTLINED_TOKEN_RE.findall(code)
        if not toks:
            continue
        parts = code.split()
        if len(parts) == 2 and parts[0] in ("b", "bl") and out_pat.fullmatch(parts[1]):
            direct_callers[parts[1]].append(idx)
        else:
            refused.update(toks)

    clean: dict[str, tuple[str, ...]] = {}
    for sym, (start, end) in outlined_ranges.items():
        if all_defined[sym] != 1:
            refused.add(sym)
            continue
        seq, inner_labels = _parse_clean_helper(lines, start, end, is_macos=is_macos)
        if inner_labels & loh_labels_used:
            refused.add(sym)
            continue
        if seq:
            clean[sym] = seq

    mapping: dict[str, tuple[str, int]] = {}
    if apply_rewrites:
        suffix: dict[tuple[str, ...], tuple[str, int]] = {}
        for sym in sorted(clean, key=lambda name: (-len(clean[name]), name)):
            seq = clean[sym]
            if sym not in refused and direct_callers.get(sym) and seq in suffix:
                host, off = suffix[seq]
                if off <= 0 or off % 4 != 0 or off > MAX_MACHO_BRANCH_ADDEND:
                    raise OutlinerSuffixError(f"invalid suffix offset {off} for {sym} -> {host}")
                mapping[sym] = (host, off)
                continue
            for k in range(1, len(seq) - 1):
                suffix.setdefault(seq[k:], (sym, k * 4))

    line_repl = {idx: (s, f"{b}+{off}") for s, (b, off) in mapping.items() for idx in direct_callers[s]}
    out_lines = [
        line.replace(line_repl[i][0], line_repl[i][1], 1) if i in line_repl else line
        for i, line in enumerate(lines)
    ]
    if is_macos and cold_symbols:
        desc_lines = [f"\t.desc {_format_asm_symbol(sym)}, 0x400\n" for sym in sorted(cold_symbols)]
        sub_idx = next((i for i in range(len(out_lines) - 1, -1, -1) if out_lines[i].strip() == ".subsections_via_symbols"), len(out_lines))
        out_lines[sub_idx:sub_idx] = desc_lines

    _write_raw_text(out_asm, "".join(out_lines), "rewritten candidate assembly")
    return {
        "applied": bool(mapping) or (not apply_rewrites),
        "fallback": False,
        "fallback_reason": None,
        "outlined_helpers": len(outlined_ranges),
        "eligible_helpers": len(clean),
        "refused_helpers": len(refused),
        "rewritten_helpers": len(mapping),
        "rewritten_call_sites": len(line_repl),
        "saved_text_bytes_estimate": sum(len(clean[s]) * 4 for s in mapping),
        "cold_func_descs": len(cold_symbols),
        "expected_cold_symbols": sorted(expected_cold_symbols),
    }
