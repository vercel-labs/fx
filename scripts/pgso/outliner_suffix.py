"""AArch64 outliner suffix sharing on PGSO assembly before `llvm-mc`.

MachineOutliner leaves small `OUTLINED_FUNCTION_*` helpers whose entire body
equals the tail of a longer helper. Redirecting direct `b`/`bl` sites from the
small helper to `<big>+<offset>` lets the linker dead-strip the small helper
with zero extra runtime instructions.
"""
from __future__ import annotations

import collections
import dataclasses
import pathlib
import re
import struct
from collections.abc import Iterable

from scripts.pgso.model import (
    LLVM_FUNCTION_NAME,
    PgsoError,
    decode_llvm_identifier,
    find_llvm_function_at,
    path_error,
    skip_llvm_string,
)

N_COLD_FUNC = 0x0400
MAX_MACHO_BRANCH_ADDEND = 0x7FFFFF
MAX_HELPER_INSNS = 256
AARCH64_INSN_BYTES = 4

# 64-bit Mach-O object layout, from <mach-o/loader.h> and <mach-o/nlist.h>.
MH_MAGIC_64 = 0xFEEDFACF
MACHO_HEADER_BYTES = 32
MACHO_NCMDS_OFFSET = 16
LOAD_COMMAND_BYTES = 8
LC_SYMTAB = 0x2
SYMTAB_COMMAND_BYTES = 24
NLIST_64_BYTES = 16
# Debugger (STAB) entries reuse `n_desc` for other data, so `N_COLD_FUNC`
# means nothing on them.
N_STAB = 0xE0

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
# A symbol the assembler reads unquoted. A leading digit would make it a
# numeric local label reference such as `1f` or `1b`.
_PLAIN_ASM_SYM_RE = re.compile(r"^[A-Za-z_.$][A-Za-z0-9_.$]*$")
_NUMERIC_LABEL_RE = re.compile(r"^[0-9]+$")
_IR_TRIPLE_RE = re.compile(r'^target triple = "([^"]+)"', re.MULTILINE)
_IR_CPU_RE = re.compile(r'"target-cpu"="([^"]+)"')
_IR_ATTR_GROUP_RE = re.compile(r"^attributes #(\d+) = \{([^}]*)\}", re.MULTILINE)
_IR_TOKEN_RE = re.compile(r'"(?:[^"\\]|\\.)*"|[^\s"]+')
_ASM_ESCAPE_RE = re.compile(r"\\(.)")
_WS_RUN_RE = re.compile(r"\s+")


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


def _is_assembler_local(name: str, *, is_macos: bool) -> bool:
    """Whether a label is the assembler's own and names no symbol: ELF `.L*`,
    Mach-O `L*` (`l*` names a linker-private symbol), or a numeric label."""
    return name.startswith(".L") or (is_macos and name.startswith("L")) or bool(_NUMERIC_LABEL_RE.fullmatch(name))


def _read_raw_bytes(path: pathlib.Path, label: str) -> bytes:
    try:
        return path.read_bytes()
    except OSError as error:
        raise OutlinerSuffixError(f"could not read {label}: {path_error(path, error)}") from error


def _write_raw_text(path: pathlib.Path, text: str, label: str) -> None:
    try:
        path.write_bytes(text.encode("latin-1"))
    except OSError as error:
        raise OutlinerSuffixError(f"could not write {label}: {path_error(path, error)}") from error


def parse_ir_target_info(ir_path: pathlib.Path) -> tuple[str, str | None]:
    """Return `(target_triple, target_cpu)` from textual LLVM IR, or fail closed."""
    text = _read_raw_bytes(ir_path, "profile-use IR").decode("latin-1")
    triple_match = _IR_TRIPLE_RE.search(text[:8192])
    if triple_match is None:
        raise OutlinerSuffixError("profile-use IR is missing target triple")
    cpus = set(_IR_CPU_RE.findall(text))
    if len(cpus) > 1:
        raise OutlinerSuffixError(f"profile-use IR has multiple target CPUs: {sorted(cpus)}")
    return triple_match.group(1), (next(iter(cpus)) if cpus else None)


def _llvm_parameters_end(line: str, open_index: int) -> int:
    """The index of the `)` that closes the parameter list opening at `open_index`."""
    depth = 0
    index = open_index
    while index < len(line):
        character = line[index]
        if character == '"':
            index = skip_llvm_string(line, index)
            continue
        if character == "(":
            depth += 1
        elif character == ")":
            depth -= 1
            if depth == 0:
                return index
        index += 1
    raise PgsoError("unterminated LLVM parameter list")


def _parse_ir_define(line: str) -> tuple[list[str], str, list[str]]:
    """Split a `define` line into the tokens before the function name, the
    name, and the tokens after the parameter list. The name keeps the IR's
    bytes as Latin-1 characters, the way the assembly is read."""
    at_index = find_llvm_function_at(line)
    match = LLVM_FUNCTION_NAME.match(line, at_index)
    if match is None:
        raise PgsoError("invalid LLVM function definition")
    name = decode_llvm_identifier(match.group(1), encoding="latin-1")
    params_end = _llvm_parameters_end(line, match.end() - 1)
    return _IR_TOKEN_RE.findall(line[:at_index]), name, _IR_TOKEN_RE.findall(line[params_end + 1:])


def parse_ir_cold_symbols(ir_path: pathlib.Path) -> set[str]:
    """Return exact Mach-O assembly symbol names for every `cold` defined IR function."""
    raw = _read_raw_bytes(ir_path, "profile-use IR")
    text = raw.decode("latin-1")
    cold_groups = {m.group(1) for m in _IR_ATTR_GROUP_RE.finditer(text) if "cold" in m.group(2).split()}
    cold_symbols: set[str] = set()
    for line_number, raw_line in enumerate(raw.splitlines(), start=1):
        if not raw_line.startswith(b"define "):
            continue
        try:
            linkage, name, attributes = _parse_ir_define(raw_line.decode("latin-1"))
        except PgsoError as error:
            raise OutlinerSuffixError(f"unparseable IR definition on line {line_number}: {error}") from error
        is_cold = "cold" in attributes or any(t.startswith("#") and t[1:] in cold_groups for t in attributes)
        if not is_cold or "available_externally" in linkage:
            continue
        cold_symbols.add(("l_" if "private" in linkage else "_") + name)
    return cold_symbols


def _macho_symbol_table(raw: bytes) -> tuple[int, int, int, int]:
    """Return `(symoff, nsyms, stroff, strsize)` from the object's `LC_SYMTAB`."""
    if len(raw) < MACHO_HEADER_BYTES or struct.unpack_from("<I", raw, 0)[0] != MH_MAGIC_64:
        raise OutlinerSuffixError("object is not a 64-bit little-endian Mach-O")
    offset = MACHO_HEADER_BYTES
    for _ in range(struct.unpack_from("<I", raw, MACHO_NCMDS_OFFSET)[0]):
        if offset + LOAD_COMMAND_BYTES > len(raw):
            raise OutlinerSuffixError("truncated Mach-O load command")
        cmd, cmdsize = struct.unpack_from("<II", raw, offset)
        if cmdsize < LOAD_COMMAND_BYTES or offset + cmdsize > len(raw):
            raise OutlinerSuffixError("invalid Mach-O load command size")
        if cmd == LC_SYMTAB:
            if cmdsize < SYMTAB_COMMAND_BYTES:
                raise OutlinerSuffixError("truncated Mach-O LC_SYMTAB")
            symoff, nsyms, stroff, strsize = struct.unpack_from("<IIII", raw, offset + LOAD_COMMAND_BYTES)
            if symoff + nsyms * NLIST_64_BYTES > len(raw) or stroff + strsize > len(raw):
                raise OutlinerSuffixError("Mach-O symbol or string table out of bounds")
            return symoff, nsyms, stroff, strsize
        offset += cmdsize
    raise OutlinerSuffixError("Mach-O object has no LC_SYMTAB")


def _macho_symbol_name(raw: bytes, stroff: int, strsize: int, strx: int) -> str:
    if strx >= strsize:
        raise OutlinerSuffixError("Mach-O symbol string offset out of bounds")
    nul = raw.find(b"\x00", stroff + strx, stroff + strsize)
    if nul < 0:
        raise OutlinerSuffixError("unterminated Mach-O symbol string")
    return raw[stroff + strx:nul].decode("latin-1")


def read_macho_cold_symbols(obj_path: pathlib.Path) -> set[str]:
    """Read every non-STAB symbol with `N_COLD_FUNC` from a 64-bit Mach-O `.o`."""
    raw = _read_raw_bytes(obj_path, "Mach-O object")
    symoff, nsyms, stroff, strsize = _macho_symbol_table(raw)
    cold: set[str] = set()
    for index in range(nsyms):
        strx, n_type, _n_sect, n_desc, _n_value = struct.unpack_from("<IBBHQ", raw, symoff + index * NLIST_64_BYTES)
        if n_type & N_STAB or not n_desc & N_COLD_FUNC:
            continue
        cold.add(_macho_symbol_name(raw, stroff, strsize, strx))
    return cold


def verify_macho_cold_symbols(obj_path: pathlib.Path, *, expected: set[str]) -> None:
    """Fail closed unless `obj_path`'s `N_COLD_FUNC` symbol set matches `expected` exactly."""
    actual = read_macho_cold_symbols(obj_path)
    if actual != expected:
        raise OutlinerSuffixError(
            f"Mach-O N_COLD_FUNC mismatch: expected {len(expected)}, got {len(actual)} "
            f"(missing={sorted(expected - actual)[:3]}, extra={sorted(actual - expected)[:3]})"
        )


def _split_comment(line: str, *, is_macos: bool) -> tuple[str, str, bool]:
    """Split `line` at the first unquoted comment marker (`//`, or `;` on macOS).

    Returns `(code, comment, has_unclosed_quote)`.
    """
    if '"' not in line:
        slash = line.find("//")
        if is_macos:
            semi = line.find(";")
            if slash == -1:
                if semi == -1:
                    return line.strip(), "", False
                return line[:semi].strip(), line[semi:], False
            if semi != -1 and semi < slash:
                return line[:semi].strip(), line[semi:], False
            return line[:slash].strip(), line[slash:], False
        if slash == -1:
            return line.strip(), "", False
        return line[:slash].strip(), line[slash:], False

    in_quotes = False
    index = 0
    length = len(line)
    while index < length:
        character = line[index]
        if in_quotes:
            if character == "\\":
                index += 2
                continue
            if character == '"':
                in_quotes = False
        else:
            if character == '"':
                in_quotes = True
            elif character == "/" and index + 1 < length and line[index + 1] == "/":
                return line[:index].strip(), line[index:], False
            elif is_macos and character == ";":
                return line[:index].strip(), line[index:], False
        index += 1
    return line.strip(), "", in_quotes


def _strip_comment_checked(line: str, *, is_macos: bool) -> tuple[str, bool]:
    """Return `(code, has_unclosed_quote)` without allocating the comment tail."""
    if '"' not in line:
        slash = line.find("//")
        if is_macos:
            semi = line.find(";")
            if slash == -1:
                return (line.strip() if semi == -1 else line[:semi].strip()), False
            if semi != -1 and semi < slash:
                return line[:semi].strip(), False
            return line[:slash].strip(), False
        return (line.strip() if slash == -1 else line[:slash].strip()), False
    code, _, unclosed = _split_comment(line, is_macos=is_macos)
    return code, unclosed


def _strip_comment(line: str, *, is_macos: bool) -> str:
    return _strip_comment_checked(line, is_macos=is_macos)[0]


def _contains_outside_quotes(text: str, needle: str) -> bool:
    if needle not in text:
        return False
    if '"' not in text:
        return True
    return _split_outside_quotes(text, needle) is not None


def _normalize_ws_outside_quotes(text: str) -> str:
    """Collapse whitespace runs outside quoted symbols while preserving quoted text verbatim."""
    if '"' not in text:
        return _WS_RUN_RE.sub(" ", text)
    out: list[str] = []
    in_quotes = False
    prev_space = False
    index = 0
    length = len(text)
    while index < length:
        character = text[index]
        if in_quotes:
            if character == "\\" and index + 1 < length:
                out.append(text[index : index + 2])
                index += 2
                continue
            out.append(character)
            if character == '"':
                in_quotes = False
            index += 1
            continue
        if character == '"':
            in_quotes = True
            prev_space = False
            out.append(character)
        elif character.isspace():
            if not prev_space:
                out.append(" ")
                prev_space = True
        else:
            prev_space = False
            out.append(character)
        index += 1
    return "".join(out)


def _parse_clean_helper(lines: list[str], start: int, end: int, *, is_macos: bool) -> tuple[tuple[str, ...], set[str]]:
    seq: list[str] = []
    inner_labels: set[str] = set()
    eligible = True
    for idx in range(start + 1, end):
        code, unclosed = _strip_comment_checked(lines[idx], is_macos=is_macos)
        if unclosed:
            eligible = False
            continue
        if not code:
            continue
        has_quote = '"' in code
        if has_quote:
            if (
                (not is_macos and _contains_outside_quotes(code, ";"))
                or _contains_outside_quotes(code, "/*")
                or _contains_outside_quotes(code, "*/")
            ):
                eligible = False
                continue
        elif (not is_macos and ";" in code) or "/*" in code or "*/" in code:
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
        if len(parts) > 1:
            op = parts[0]
            rest = _normalize_ws_outside_quotes(parts[1]) if has_quote else " ".join(parts[1].split())
        else:
            op, rest = parts[0], ""
        if _LOCAL_LABEL_RE.search(rest) or "@GOT" in rest or ":got:" in rest or "GOTPAGE" in rest:
            eligible = False
            continue
        if (
            (op == "ret" and not rest)
            or (op == "b" and rest and _PLAIN_ASM_SYM_RE.fullmatch(rest))
            or (op == "adrp" and rest)
            or (op in _MEM_OPS and (_contains_outside_quotes(rest, "[") if has_quote else "[" in rest))
            or op in _PURE_ALU_OPS
        ):
            seq.append(f"{op} {rest}" if rest else op)
        else:
            eligible = False
    if not eligible or len(seq) < 2 or seq[-1].split()[0] not in ("ret", "b"):
        return (), inner_labels
    return tuple(seq), inner_labels


@dataclasses.dataclass
class _Definitions:
    """What the assembly defines: each symbol's definition count, each
    `.set` or `=` alias as `(alias, target)`, and each outlined helper's
    `[start, end)` line range."""

    counts: collections.Counter[str] = dataclasses.field(default_factory=collections.Counter)
    aliases: list[tuple[str, str]] = dataclasses.field(default_factory=list)
    helper_ranges: dict[str, tuple[int, int]] = dataclasses.field(default_factory=dict)


def _split_outside_quotes(text: str, separator: str) -> tuple[str, str] | None:
    """`text` split at the first `separator` outside a quoted symbol, or None."""
    if separator not in text:
        return None
    if '"' not in text:
        left, right = text.split(separator, 1)
        return left.strip(), right.strip()
    in_quotes = False
    index = 0
    while index < len(text):
        character = text[index]
        if in_quotes and character == "\\":
            index += 2
            continue
        if character == '"':
            in_quotes = not in_quotes
        elif not in_quotes and text.startswith(separator, index):
            return text[:index].strip(), text[index + len(separator):].strip()
        index += 1
    return None


def _parse_alias(line: str) -> tuple[str, str] | None:
    """`(alias, target)` from a Mach-O `.set alias, target` or top-level
    `alias = target` line, or None."""
    if ".set" not in line and "=" not in line:
        return None
    code, _, unclosed = _split_comment(line, is_macos=True)
    if unclosed:
        return None
    if code.startswith((".set ", ".set\t")):
        operands = _split_outside_quotes(code[len(".set"):], ",")
    elif line[:1] and not line[0].isspace():
        operands = _split_outside_quotes(code, "=")
    else:
        operands = None
    if operands is None:
        return None
    return _unescape_asm_symbol(operands[0]), _unescape_asm_symbol(operands[1])


def _symbol_definition(line: str, *, is_macos: bool) -> str | None:
    """The symbol a top-level label line defines, or None for any other line,
    including an assembler-local label."""
    if not line or line[0].isspace() or line.startswith((".", "/", ";")):
        return None
    match = _LABEL_DEF_RE.match(line)
    if match is None:
        return None
    name = _unescape_asm_symbol(match.group(1))
    return None if _is_assembler_local(name, is_macos=is_macos) else name


def _index_definitions(lines: list[str], *, is_macos: bool, helper_pattern: re.Pattern[str]) -> _Definitions:
    found = _Definitions()
    current: str | None = None
    current_start = 0
    for index, line in enumerate(lines):
        symbol = _symbol_definition(line, is_macos=is_macos)
        if symbol is not None:
            found.counts[symbol] += 1
            if current is not None:
                found.helper_ranges[current] = (current_start, index)
                current = None
            if helper_pattern.fullmatch(symbol):
                current, current_start = symbol, index
            continue
        if is_macos and (alias := _parse_alias(line)) is not None:
            found.aliases.append(alias)
        if current is not None:
            stripped = line.lstrip()
            if stripped.startswith((".size", ".cfi_endproc")) or (
                "-- End function" in line and "-- End function" in _split_comment(line, is_macos=is_macos)[1]
            ):
                found.helper_ranges[current] = (current_start, index + 1)
                current = None
    if current is not None:
        found.helper_ranges[current] = (current_start, len(lines))
    return found


def _cold_symbols(ir_path: pathlib.Path, found: _Definitions) -> tuple[set[str], set[str]]:
    """Return the cold IR functions, which get a `.desc`, and every symbol
    the object must mark cold: those functions and their aliases."""
    cold_symbols = parse_ir_cold_symbols(ir_path)
    missing = sorted(sym for sym in cold_symbols if found.counts.get(sym, 0) == 0)
    ambiguous = sorted(sym for sym in cold_symbols if found.counts.get(sym, 0) > 1)
    if missing:
        raise OutlinerSuffixError(f"cold IR functions missing from assembly ({len(missing)}): {missing[:3]}")
    if ambiguous:
        raise OutlinerSuffixError(f"cold IR functions defined multiple times ({len(ambiguous)}): {ambiguous[:3]}")
    expected = set(cold_symbols)
    changed = True
    while changed:
        changed = False
        for alias, target in found.aliases:
            if target in expected and alias not in expected:
                expected.add(alias)
                changed = True
    return cold_symbols, expected


@dataclasses.dataclass
class _References:
    """Line indexes of each helper's direct `b`/`bl` callers, the helpers
    referenced any other way, and the `Lloh` labels `.loh` directives use."""

    direct_callers: dict[str, list[int]] = dataclasses.field(default_factory=lambda: collections.defaultdict(list))
    refused: set[str] = dataclasses.field(default_factory=set)
    loh_labels: set[str] = dataclasses.field(default_factory=set)


def _index_references(
    lines: list[str], *, is_macos: bool, helper_pattern: re.Pattern[str], order_symbols: Iterable[str],
) -> _References:
    found = _References(refused=set(order_symbols))
    for index, line in enumerate(lines):
        stripped = line.lstrip()
        if stripped.startswith(".loh"):
            found.loh_labels.update(_LOH_LABEL_RE.findall(stripped))
        if "OUTLINED_FUNCTION_" not in line:
            continue
        code, unclosed = _strip_comment_checked(line, is_macos=is_macos)
        if unclosed:
            found.refused.update(_OUTLINED_TOKEN_RE.findall(line))
            continue
        if not code:
            continue
        if '"' in code:
            if (
                (not is_macos and _contains_outside_quotes(code, ";"))
                or _contains_outside_quotes(code, "/*")
                or _contains_outside_quotes(code, "*/")
            ):
                found.refused.update(_OUTLINED_TOKEN_RE.findall(code))
                continue
        elif (not is_macos and ";" in code) or "/*" in code or "*/" in code:
            found.refused.update(_OUTLINED_TOKEN_RE.findall(code))
            continue
        if code.startswith(_DEF_METADATA_DIRECTIVES):
            continue
        label = _LABEL_DEF_RE.match(line)
        if label and helper_pattern.fullmatch(_unescape_asm_symbol(label.group(1))) and code == label.group(0):
            continue
        tokens = _OUTLINED_TOKEN_RE.findall(code)
        if not tokens:
            continue
        parts = code.split()
        if len(parts) == 2 and parts[0] in ("b", "bl") and helper_pattern.fullmatch(parts[1]):
            found.direct_callers[parts[1]].append(index)
        else:
            found.refused.update(tokens)
    return found


def _clean_helpers(
    lines: list[str], found: _Definitions, references: _References, *, is_macos: bool,
) -> dict[str, tuple[str, ...]]:
    """Each helper whose whole body is a known-safe straight-line sequence."""
    clean: dict[str, tuple[str, ...]] = {}
    for sym, (start, end) in found.helper_ranges.items():
        if found.counts[sym] != 1:
            references.refused.add(sym)
            continue
        seq, inner_labels = _parse_clean_helper(lines, start, end, is_macos=is_macos)
        if inner_labels & references.loh_labels:
            references.refused.add(sym)
            continue
        if seq:
            clean[sym] = seq
    return clean


def _plan_rewrites(clean: dict[str, tuple[str, ...]], references: _References) -> dict[str, tuple[str, int]]:
    """Map each redirectable helper to `(host, byte offset)`, where the host's
    tail from that offset equals the helper's whole body. Longer helpers host
    first, so every redirect is one hop and never a cycle."""
    mapping: dict[str, tuple[str, int]] = {}
    suffix_hosts: dict[tuple[str, ...], tuple[str, int]] = {}
    for sym in sorted(clean, key=lambda name: (-len(clean[name]), name)):
        seq = clean[sym]
        if sym not in references.refused and references.direct_callers.get(sym) and seq in suffix_hosts:
            host, offset = suffix_hosts[seq]
            if offset <= 0 or offset % AARCH64_INSN_BYTES != 0 or offset > MAX_MACHO_BRANCH_ADDEND:
                raise OutlinerSuffixError(f"invalid suffix offset {offset} for {sym} -> {host}")
            mapping[sym] = (host, offset)
            continue
        for start in range(1, len(seq) - 1):
            suffix_hosts.setdefault(seq[start:], (sym, start * AARCH64_INSN_BYTES))
    return mapping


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
    lines = [b.decode("latin-1") for b in _read_raw_bytes(in_asm, "candidate assembly").splitlines(keepends=True)]
    helper_pattern = re.compile(r"^_OUTLINED_FUNCTION_[0-9_]+$" if is_macos else r"^OUTLINED_FUNCTION_[0-9_]+$")
    found = _index_definitions(lines, is_macos=is_macos, helper_pattern=helper_pattern)

    cold_symbols: set[str] = set()
    expected_cold_symbols: set[str] = set()
    if is_macos and ir_path is not None:
        cold_symbols, expected_cold_symbols = _cold_symbols(ir_path, found)

    references = _index_references(
        lines, is_macos=is_macos, helper_pattern=helper_pattern, order_symbols=order_symbols,
    )
    clean = _clean_helpers(lines, found, references, is_macos=is_macos)
    mapping = _plan_rewrites(clean, references) if apply_rewrites else {}

    line_repl = {idx: (s, f"{b}+{off}") for s, (b, off) in mapping.items() for idx in references.direct_callers[s]}
    out_lines = [
        line.replace(line_repl[i][0], line_repl[i][1], 1) if i in line_repl else line
        for i, line in enumerate(lines)
    ]
    if is_macos and cold_symbols:
        desc_lines = [f"\t.desc {_format_asm_symbol(sym)}, {N_COLD_FUNC:#x}\n" for sym in sorted(cold_symbols)]
        sub_idx = next((i for i in range(len(out_lines) - 1, -1, -1) if out_lines[i].strip() == ".subsections_via_symbols"), len(out_lines))
        out_lines[sub_idx:sub_idx] = desc_lines

    _write_raw_text(out_asm, "".join(out_lines), "rewritten candidate assembly")
    return {
        "applied": bool(mapping) or (not apply_rewrites),
        "fallback": False,
        "fallback_reason": None,
        "outlined_helpers": len(found.helper_ranges),
        "eligible_helpers": len(clean),
        "refused_helpers": len(references.refused),
        "rewritten_helpers": len(mapping),
        "rewritten_call_sites": len(line_repl),
        "saved_text_bytes_estimate": sum(len(clean[s]) * AARCH64_INSN_BYTES for s in mapping),
        "cold_func_descs": len(cold_symbols),
        "expected_cold_symbols": sorted(expected_cold_symbols),
    }
