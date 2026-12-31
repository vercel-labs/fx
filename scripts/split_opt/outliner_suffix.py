"""AArch64 assembly-level size passes on PGSO assembly before `llvm-mc`.

Runs three behavior-preserving AArch64 rewrites (no-op on non-AArch64):
1. Outliner suffix sharing: redirect direct `b`/`bl` sites from small
   `OUTLINED_FUNCTION_*` helpers whose entire body equals the tail of a longer
   helper to `<big>+<offset>` so the linker dead-strips the small helper.
2. Cold 3-instruction jump-table dispatch outlining: replace repeated cold
   `ldrb/ldrh ; add ..., lsl #2 ; br` sequences (count >= 2) with `b <helper>`.
3. Cold homogeneous prologue frame fusion: replace repeated cold entry
   `bl OUTLINED_FUNCTION_PROLOG_* ; sub sp, sp, #imm` pairs (count >= 5) with
   `bl <trampoline>` saving the return address in `x16` (IP0) when `x30` is
   unused after the entry sequence and no CFI directives are present.
"""
from __future__ import annotations

import collections
import dataclasses
import pathlib
import re
import struct
from collections.abc import Iterable

from scripts.split_opt.ir_helpers import (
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
MIN_JT_COUNT = 2
PROLOG_TRAMPOLINE_INSNS = 4
MIN_PROLOG_FUSE_COUNT = PROLOG_TRAMPOLINE_INSNS + 1
_AARCH64_TRIPLE_PREFIXES = ("aarch64", "arm64")
_TERMINATOR_OPS = ("ret", "b", "br")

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
    "and.16b bic.2s bic.4h bif.16b bsl.8b bsl.16b cmeq.8b cmeq.16b cmhi cmhi.2d "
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
# Valid AArch64 branch-register target (excludes sp and w-registers).
_GPR64_RE = re.compile(r"^(?:x(?:[0-9]|[12][0-9]|30)|xzr)$")
# Single branch-target symbol: quoted symbol or unquoted non-dot, non-digit name.
_ASM_SYM_TOKEN_RE = re.compile(r'^(?:"(?:[^"\\]|\\.)+"|[A-Za-z_$][A-Za-z0-9_.$]*)$')
# Maximum estimated executable `.text` size for x16/x17-sensitive outlining
# (jump-table and prolog-fusion helpers). Kept at half of AArch64's +/-128 MiB
# direct-branch range so linkers never insert range-extension veneers that
# clobber x16/x17 before a helper reads its live registers.
MAX_X16_OUTLINING_TEXT_BYTES = 64 * 1024 * 1024

_X16_RE = re.compile(r"\b[xw]16\b", re.IGNORECASE)
_X30_RE = re.compile(r"\b(?:[xw]30|lr)\b", re.IGNORECASE)
_BARE_RET_RE = re.compile(r"^ret$", re.IGNORECASE)
_PAC_RE = re.compile(
    r"\b(?:autia\w*|autib\w*|autda\w*|autdb\w*|pacia\w*|pacib\w*|pacga|"
    r"retaa|retab|braa\w*|brab\w*|blraa\w*|blrab\w*|xpaci|xpacd|xpaclri|"
    r"hint\s+#(?:7|8|10|12|14|2[4-9]|3[01])|hint\s+#0x0*(?:7|8|a|c|e|1[89a-f]))\b",
    re.IGNORECASE,
)
_TRAP_OR_SYSCALL_RE = re.compile(r"^(?:svc|hvc|smc)\b", re.IGNORECASE)
_UNCONDITIONAL_TERM_RE = re.compile(
    r"^(?:b|br|braa\w*|brab\w*|ret\w*|eret\w*|brk|udf)(?=\s|$)",
    re.IGNORECASE,
)
_BRANCH_OR_CALL_OP_RE = re.compile(
    r"^(?:b(?:\.[a-z]{2})?|bl|blr|br|braa\w*|brab\w*|blraa\w*|blrab\w*|"
    r"cbz|cbnz|tbz|tbnz|ret\w*|eret\w*)\b",
    re.IGNORECASE,
)
# Instructions whose sole destination (first operand) is unconditionally
# overwritten without reading its prior value. (Writing w16 zero-extends into x16.)
_PURE_SINGLE_DEST_OPS = frozenset(
    "adc adcs add adds adr adrp and ands asr bic bics cinc cinv cls clz cneg "
    "csel csinc csinv csneg cset csetm eon eor extr fmov ldar ldarb ldarh "
    "ldapr ldaprb ldaprh ldaxr ldaxrb ldaxrh ldr ldrb ldrh ldrsb ldrsh ldrsw "
    "ldur ldurb ldurh ldursb ldursh ldursw ldxr ldxrb ldxrh lsl lsr madd mov "
    "movn movz mrs msub mul mvn neg negs orn orr rbit rev rev16 rev32 ror sbc "
    "sbcs sbfiz sbfx sdiv smaddl smsubl smulh smull sub subs sxtb sxth sxtw "
    "ubfiz ubfx udiv umaddl umsubl umulh umull uxtb uxth".split()
)
_PURE_PAIR_DEST_OPS = frozenset(("ldp", "ldnp", "ldpsw", "ldaxp", "ldxp"))
_DATA_DIRECTIVE_SIZES: dict[str, int] = {
    ".byte": 1,
    ".2byte": 2,
    ".short": 2,
    ".hword": 2,
    ".4byte": 4,
    ".int": 4,
    ".long": 4,
    ".word": 4,
    ".8byte": 8,
    ".quad": 8,
    ".xword": 8,
    ".octa": 16,
}
_REG_NUM = r"([0-9]|[12][0-9]|30)"
_JT_LDRB_RE = re.compile(rf"^ldrb\s+w{_REG_NUM}\s*,\s*\[\s*x{_REG_NUM}\s*,\s*x{_REG_NUM}\s*\]$")
_JT_LDRH_RE = re.compile(
    rf"^ldrh\s+w{_REG_NUM}\s*,\s*\[\s*x{_REG_NUM}\s*,\s*x{_REG_NUM}\s*,\s*lsl\s+#(?:1|0[xX]1)\s*\]$"
)
_JT_ADD_RE = re.compile(
    rf"^add\s+x{_REG_NUM}\s*,\s*x{_REG_NUM}\s*,\s*x{_REG_NUM}\s*,\s*lsl\s+#(?:2|0[xX]2)$"
)
_JT_BR_RE = re.compile(rf"^br\s+x{_REG_NUM}$")
_PROLOG_STP_RE = re.compile(r"^stp\s+x29\s*,\s*x30\s*,\s*\[\s*sp\s*,\s*#-(0[xX][0-9a-fA-F]+|[0-9]+)\s*\]!$")
_PROLOG_FP_ADD_RE = re.compile(r"^add\s+x29\s*,\s*sp\s*,\s*#(0[xX][0-9a-fA-F]+|0|[1-9][0-9]{0,3})$")
_PROLOG_FP_MOV_RE = re.compile(r"^mov\s+x29\s*,\s*sp$")
_SUB_SP_IMM_RE = re.compile(
    r"^sub\s+sp\s*,\s*sp\s*,\s*#(0[xX][0-9a-fA-F]+|[0-9]+)(?:\s*,\s*lsl\s+#(?:12|0[xX][cC]))?$"
)
_OSFX_SYM_TOKEN_RE = re.compile(r"\b_?pgso_osfx_(?:jt|prolog)_[0-9]+\b")
_SHORTHAND_SECTIONS = frozenset(
    ".text .data .rodata .bss .const .const_data .cstring .literal4 .literal8 .literal16 .tdata .tbss".split()
)
_NON_AARCH64_DIRECTIVES = (".intel_syntax", ".code64", ".code32", ".code16")
_X86_MNEMONIC_RE = re.compile(
    r"^(?:pushq|popq|movq|movl|addq|subq|retq|callq|jmpq|leaq|endbr64|endbr32)\b"
)
_GUARDED_IR_ATTRS = frozenset(("hot", "naked", "nooutline", '"nooutline"', '"nooutline"=""'))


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


def _parse_ir_functions(
    ir_path: pathlib.Path, *, is_macos: bool, stop_if_non_aarch64: bool = False,
) -> tuple[str | None, set[str], set[str], set[str]]:
    """Return `(triple, cold_symbols, guarded_symbols, defined_symbols)` from textual LLVM IR.

    `cold_symbols` contains exact `cold` defined functions. `guarded_symbols`
    contains defined functions marked `hot`, `naked`, or `nooutline`.
    `defined_symbols` contains every non-`available_externally` defined IR function.
    """
    raw = _read_raw_bytes(ir_path, "profile-use IR")
    text = raw.decode("latin-1")
    triple_match = _IR_TRIPLE_RE.search(text[:8192])
    triple = triple_match.group(1) if triple_match is not None else None
    if stop_if_non_aarch64 and triple is not None and not triple.startswith(_AARCH64_TRIPLE_PREFIXES):
        return triple, set(), set(), set()
    cold_groups: set[str] = set()
    guarded_groups: set[str] = set()
    for match in _IR_ATTR_GROUP_RE.finditer(text):
        tokens = set(match.group(2).split())
        if "cold" in tokens:
            cold_groups.add(match.group(1))
        if tokens & _GUARDED_IR_ATTRS:
            guarded_groups.add(match.group(1))
    cold_symbols: set[str] = set()
    guarded_symbols: set[str] = set()
    defined_symbols: set[str] = set()
    for line_number, raw_line in enumerate(raw.splitlines(), start=1):
        if not raw_line.startswith(b"define "):
            continue
        try:
            linkage, name, attributes = _parse_ir_define(raw_line.decode("latin-1"))
        except PgsoError as error:
            raise OutlinerSuffixError(f"unparseable IR definition on line {line_number}: {error}") from error
        if "available_externally" in linkage:
            continue
        sym = (("l_" if "private" in linkage else "_") + name) if is_macos else name
        defined_symbols.add(sym)
        if "cold" in attributes or any(t.startswith("#") and t[1:] in cold_groups for t in attributes):
            cold_symbols.add(sym)
        if any(t in _GUARDED_IR_ATTRS or (t.startswith("#") and t[1:] in guarded_groups) for t in attributes):
            guarded_symbols.add(sym)
    return triple, cold_symbols, guarded_symbols, defined_symbols


def parse_ir_cold_symbols(ir_path: pathlib.Path) -> set[str]:
    """Return exact Mach-O assembly symbol names for every `cold` defined IR function."""
    return _parse_ir_functions(ir_path, is_macos=True)[1]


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


def _is_valid_branch_symbol(rest: str, *, is_macos: bool) -> bool:
    if not rest or _ASM_SYM_TOKEN_RE.fullmatch(rest) is None:
        return False
    return not _is_assembler_local(_unescape_asm_symbol(rest), is_macos=is_macos)


def _has_unsafe_asm_syntax(code: str, *, is_macos: bool, has_quote: bool) -> bool:
    if has_quote:
        return (
            (not is_macos and _contains_outside_quotes(code, ";"))
            or _contains_outside_quotes(code, "/*")
            or _contains_outside_quotes(code, "*/")
        )
    return (not is_macos and ";" in code) or "/*" in code or "*/" in code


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
        if _has_unsafe_asm_syntax(code, is_macos=is_macos, has_quote=has_quote):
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
        if not eligible or len(seq) >= MAX_HELPER_INSNS or (seq and seq[-1].split()[0] in _TERMINATOR_OPS):
            eligible = False
            continue
        parts = code.split(None, 1)
        if len(parts) > 1:
            op = parts[0]
            rest = _normalize_ws_outside_quotes(parts[1]) if has_quote else " ".join(parts[1].split())
        else:
            op, rest = parts[0], ""
        if (
            _LOCAL_LABEL_RE.search(rest)
            or "@GOT" in rest
            or ":got:" in rest
            or "GOTPAGE" in rest
            or ("%" in rest and (not has_quote or _contains_outside_quotes(rest, "%")))
        ):
            eligible = False
            continue
        if (
            (op == "ret" and not rest)
            or (op == "b" and _is_valid_branch_symbol(rest, is_macos=is_macos))
            or (op == "br" and bool(_GPR64_RE.fullmatch(rest)))
            or (op == "adrp" and rest)
            or (op in _MEM_OPS and (_contains_outside_quotes(rest, "[") if has_quote else "[" in rest))
            or op in _PURE_ALU_OPS
        ):
            seq.append(f"{op} {rest}" if rest else op)
        else:
            eligible = False
    if not eligible or len(seq) < 2 or seq[-1].split()[0] not in _TERMINATOR_OPS:
        return (), inner_labels
    return tuple(seq), inner_labels


@dataclasses.dataclass
class _Definitions:
    """What the assembly defines: each symbol's definition count, each
    `.set` or `=` alias as `(alias, target)`, each outlined helper's
    `[start, end)` line range, and each homogeneous prologue helper's range."""

    counts: collections.Counter[str] = dataclasses.field(default_factory=collections.Counter)
    aliases: list[tuple[str, str]] = dataclasses.field(default_factory=list)
    helper_ranges: dict[str, tuple[int, int]] = dataclasses.field(default_factory=dict)
    prolog_ranges: dict[str, tuple[int, int]] = dataclasses.field(default_factory=dict)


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


def _is_end_function_comment(line: str, *, is_macos: bool) -> bool:
    return "-- End function" in line and "-- End function" in _split_comment(line, is_macos=is_macos)[1]


def _index_definitions(
    lines: list[str],
    *,
    is_macos: bool,
    helper_pattern: re.Pattern[str],
    prolog_pattern: re.Pattern[str] | None = None,
) -> _Definitions:
    found = _Definitions()
    current: str | None = None
    current_is_prolog = False
    current_start = 0

    def close_current(end_index: int) -> None:
        nonlocal current
        if current is None:
            return
        if current_is_prolog:
            found.prolog_ranges[current] = (current_start, end_index)
        else:
            found.helper_ranges[current] = (current_start, end_index)
        current = None

    for index, line in enumerate(lines):
        symbol = _symbol_definition(line, is_macos=is_macos)
        if symbol is not None:
            found.counts[symbol] += 1
            close_current(index)
            if helper_pattern.fullmatch(symbol):
                current, current_is_prolog, current_start = symbol, False, index
            elif prolog_pattern is not None and prolog_pattern.fullmatch(symbol):
                current, current_is_prolog, current_start = symbol, True, index
            continue
        if is_macos and (alias := _parse_alias(line)) is not None:
            found.aliases.append(alias)
        if current is not None:
            stripped = line.lstrip()
            if stripped.startswith((".size", ".cfi_endproc")) or _is_end_function_comment(line, is_macos=is_macos):
                close_current(index + 1)
    close_current(len(lines))
    return found


def _validate_cold_symbols(cold_symbols: set[str], found: _Definitions) -> set[str]:
    """Validate `cold_symbols` against `found` and return the symbol set
    (including aliases) that the Mach-O object must mark cold."""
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
    return expected


def _cold_symbols(ir_path: pathlib.Path, found: _Definitions) -> tuple[set[str], set[str]]:
    """Return the cold IR functions, which get a `.desc`, and every symbol
    the object must mark cold: those functions and their aliases."""
    cold_symbols = parse_ir_cold_symbols(ir_path)
    return cold_symbols, _validate_cold_symbols(cold_symbols, found)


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


def _is_safe_prolog_helper(lines: list[str], start: int, end: int, *, is_macos: bool) -> bool:
    """Return True if a homogeneous prologue helper only saves registers,
    optionally sets `x29` from `sp` via `add x29, sp, #imm` or `mov x29, sp`,
    and returns without touching `x16`/`w16`, `x30`/`lr`, labels, branches, or
    unsafe directives."""
    saw_ret = False
    insn_count = 0
    for idx in range(start + 1, end):
        code, unclosed = _strip_comment_checked(lines[idx], is_macos=is_macos)
        if unclosed:
            return False
        if not code:
            continue
        has_quote = '"' in code
        if _has_unsafe_asm_syntax(code, is_macos=is_macos, has_quote=has_quote):
            return False
        if code.endswith(":"):
            if not code.startswith((".Lfunc_end", "Lfunc_end")):
                return False
            continue
        if code.startswith("."):
            directive = code.split()[0]
            if directive in _SAFE_BODY_DIRECTIVES:
                continue
            if saw_ret and (
                directive in (".section", ".pushsection", ".popsection", ".previous", ".addrsig", ".addrsig_sym", ".subsections_via_symbols")
                or directive in _SHORTHAND_SECTIONS
            ):
                break
            return False
        if saw_ret or insn_count >= MAX_HELPER_INSNS:
            return False
        if (
            _X16_RE.search(code)
            or _X30_RE.search(code)
            or _PAC_RE.search(code)
            or _TRAP_OR_SYSCALL_RE.match(code)
        ):
            return False
        parts = code.split(None, 1)
        op = parts[0].lower()
        rest = parts[1].strip() if len(parts) > 1 else ""
        if op == "ret" and not rest:
            saw_ret = True
            insn_count += 1
        elif op in ("stp", "str") and (_contains_outside_quotes(rest, "[") if has_quote else "[" in rest):
            if _LOCAL_LABEL_RE.search(rest):
                return False
            insn_count += 1
        elif (
            (fp_add := _PROLOG_FP_ADD_RE.fullmatch(code)) is not None
            and int(fp_add.group(1), 0) <= 0xFFF
        ) or _PROLOG_FP_MOV_RE.fullmatch(code) is not None:
            insn_count += 1
        else:
            return False
    return saw_ret and insn_count >= 1


def _classify_section_args(args: str, *, is_macos: bool) -> tuple[bool, bool]:
    """Classify `.section`/`.pushsection` operands as `(is_text, is_cold_text)`."""
    first_split = _split_outside_quotes(args, ",")
    if is_macos:
        if first_split is None:
            return False, False
        seg = _unescape_asm_symbol(first_split[0])
        second_split = _split_outside_quotes(first_split[1], ",")
        sec = _unescape_asm_symbol(second_split[0] if second_split is not None else first_split[1])
        return (seg == "__TEXT" and sec == "__text"), False
    if first_split is None:
        sec_name = _unescape_asm_symbol(args.strip())
        is_exec = sec_name == ".text" or sec_name.startswith(".text.")
    else:
        sec_name = _unescape_asm_symbol(first_split[0])
        second_split = _split_outside_quotes(first_split[1], ",")
        flags = _unescape_asm_symbol(second_split[0] if second_split is not None else first_split[1])
        is_exec = "a" in flags and "x" in flags and "G" not in flags
    if not is_exec:
        return False, False
    is_cold = sec_name == ".text.unlikely" or sec_name.startswith(".text.unlikely.")
    return True, is_cold


def _is_non_aarch64_insn(code: str, *, has_quote: bool) -> bool:
    if _X86_MNEMONIC_RE.match(code) is not None:
        return True
    if "%" in code and (not has_quote or _contains_outside_quotes(code, "%")):
        return True
    return False


def _is_pure_x16_def(code: str) -> bool:
    """Return True if `code` unconditionally overwrites x16/w16 without reading
    its previous value (in AArch64, writing w16 zero-extends into all 64 bits)."""
    parts = code.split(None, 1)
    if len(parts) != 2:
        return False
    op = parts[0].lower()
    rest = parts[1]
    if op in _PURE_SINGLE_DEST_OPS:
        comma = rest.find(",")
        if comma < 0:
            return False
        dest = rest[:comma].strip()
        rhs = rest[comma + 1 :]
        return _X16_RE.fullmatch(dest) is not None and _X16_RE.search(rhs) is None
    if op in _PURE_PAIR_DEST_OPS:
        first = rest.find(",")
        if first < 0:
            return False
        second = rest.find(",", first + 1)
        if second < 0:
            return False
        d0 = rest[:first].strip()
        d1 = rest[first + 1 : second].strip()
        rhs = rest[second + 1 :]
        return (
            (_X16_RE.fullmatch(d0) is not None or _X16_RE.fullmatch(d1) is not None)
            and _X16_RE.search(rhs) is None
        )
    return False


def _estimate_directive_bytes(directive: str, rest: str) -> int:
    """Conservative upper bound on bytes emitted by an assembler directive inside
    an executable section. Non-constant or unbounded directives fail closed above
    `MAX_X16_OUTLINING_TEXT_BYTES`."""
    over = MAX_X16_OUTLINING_TEXT_BYTES + 1
    directive = directive.lower()
    elem_size = _DATA_DIRECTIVE_SIZES.get(directive)
    if elem_size is not None:
        return elem_size * (rest.count(",") + 1) if rest else 0
    if directive in (".space", ".skip", ".zero"):
        if not rest:
            return over
        try:
            count = int(rest.split(",", 1)[0].strip(), 0)
        except ValueError:
            return over
        return count if count >= 0 else over
    if directive == ".fill":
        if not rest:
            return over
        args = [part.strip() for part in rest.split(",")]
        try:
            repeat = int(args[0], 0)
            size = int(args[1], 0) if len(args) > 1 and args[1] else 1
        except ValueError:
            return over
        if repeat < 0 or size < 0:
            return over
        return repeat * min(size, 8)
    if directive in (".p2align", ".p2alignw", ".p2alignl", ".align"):
        if not rest:
            return 0
        args = [part.strip() for part in rest.split(",")]
        try:
            power = int(args[0], 0)
        except ValueError:
            return over
        if power < 0 or power > 26:
            return over
        pad = 1 << power
        if len(args) >= 3 and args[2]:
            try:
                max_pad = int(args[2], 0)
            except ValueError:
                return over
            if max_pad < 0:
                return over
            return min(pad, max_pad)
        return pad
    if directive in (".balign", ".balignw", ".balignl"):
        if not rest:
            return 0
        args = [part.strip() for part in rest.split(",")]
        try:
            align = int(args[0], 0)
        except ValueError:
            return over
        if align < 0:
            return over
        if len(args) >= 3 and args[2]:
            try:
                max_pad = int(args[2], 0)
            except ValueError:
                return over
            if max_pad < 0:
                return over
            return min(align, max_pad)
        return align
    if directive in (".ascii", ".asciz", ".string"):
        return len(rest) + 1
    if directive in (".org", ".incbin", ".rept", ".irp", ".irpc", ".macro"):
        return over
    return 0


_JtKey = tuple[str, str, str, str, str]
_PrologKey = tuple[str, int, int]


@dataclasses.dataclass
class _FnScanState:
    eligible: bool
    has_cfi: bool = False
    has_x30_after_entry: bool = False
    has_x16_read_before_write: bool = False
    in_entry_block: bool = True
    x16_clobbered_in_entry: bool = False
    x16_defined_here: bool = False
    has_unsafe_after_entry: bool = False
    entry_open: bool = True
    entry_step: int = 0
    prolog_bl_idx: int = -1
    prolog_sym: str = ""
    prolog_candidate: tuple[_PrologKey, int, int] | None = None
    jt_stage: int = 0
    jt_s0: tuple[int, str, str, str, str] | None = None
    jt_s1: tuple[int, str] | None = None
    jt_candidates: list[tuple[_JtKey, int, int, int]] = dataclasses.field(default_factory=list)
    prev_was_loh_label: bool = False
    saw_insn: bool = False
    last_was_terminator: bool = False


def _scan_cold_patterns(
    lines: list[str],
    found: _Definitions,
    *,
    is_macos: bool,
    cold_symbols: set[str],
    guarded_symbols: set[str],
    defined_symbols: set[str],
    order_symbols: set[str],
    safe_prologs: set[str],
    loh_labels: set[str],
    collect_patterns: bool,
) -> tuple[
    dict[_JtKey, list[tuple[int, int, int]]],
    dict[_PrologKey, list[tuple[int, int]]],
    set[str],
    bool,
]:
    """Scan cold functions in a single pass for jump-table dispatch and entry
    prologue+`sub sp` fusion sites, while detecting non-AArch64 assembly."""
    jt_sites: dict[_JtKey, list[tuple[int, int, int]]] = collections.defaultdict(list)
    prolog_sites: dict[_PrologKey, list[tuple[int, int]]] = collections.defaultdict(list)
    existing_osfx: set[str] = set()

    cur_sec: tuple[bool, bool] = (False, False)
    prev_sec: tuple[bool, bool] = (False, False)
    sec_stack: list[tuple[tuple[bool, bool], tuple[bool, bool]]] = []
    seen_section = False
    est_text_bytes = 0
    cur_fn: _FnScanState | None = None
    pending_noncold_label = False

    def flush_fn() -> None:
        nonlocal cur_fn
        if cur_fn is None:
            return
        if cur_fn.eligible:
            for key, i0, i1, i2 in cur_fn.jt_candidates:
                jt_sites[key].append((i0, i1, i2))
            if (
                cur_fn.prolog_candidate is not None
                and not cur_fn.has_cfi
                and not cur_fn.has_x30_after_entry
                and not cur_fn.has_x16_read_before_write
                and not cur_fn.has_unsafe_after_entry
            ):
                pkey, bl_idx, sub_idx = cur_fn.prolog_candidate
                prolog_sites[pkey].append((bl_idx, sub_idx))
        cur_fn = None

    for index, line in enumerate(lines):
        if "pgso_osfx_" in line:
            existing_osfx.update(_OSFX_SYM_TOKEN_RE.findall(line))

        symbol = _symbol_definition(line, is_macos=is_macos)
        if symbol is not None:
            prev_had_no_insn = cur_fn is not None and not cur_fn.saw_insn
            if not prev_had_no_insn:
                pending_noncold_label = False
            known_macos_boundary = (
                is_macos
                and cur_fn is not None
                and cur_fn.last_was_terminator
                and (
                    symbol in defined_symbols
                    or symbol.startswith(("_OUTLINED_FUNCTION_", "OUTLINED_FUNCTION_"))
                )
            )
            if (
                cur_fn is not None
                and cur_fn.saw_insn
                and cur_fn.prolog_candidate is not None
                and not known_macos_boundary
            ):
                cur_fn.has_unsafe_after_entry = True
            flush_fn()
            if cur_sec[0]:
                is_cold = (
                    (symbol in cold_symbols and symbol not in guarded_symbols)
                    if is_macos
                    else (cur_sec[1] and symbol not in guarded_symbols)
                )
                eligible = (
                    collect_patterns
                    and is_cold
                    and not pending_noncold_label
                    and found.counts.get(symbol, 0) == 1
                    and not symbol.startswith(("_OUTLINED_FUNCTION_", "OUTLINED_FUNCTION_"))
                    and symbol not in order_symbols
                )
                if not is_cold:
                    pending_noncold_label = True
                code, unclosed = _strip_comment_checked(line, is_macos=is_macos)
                cur_fn = _FnScanState(eligible=eligible and not unclosed)
                if unclosed or not code.endswith(":"):
                    cur_fn.entry_open = False
                    cur_fn.has_unsafe_after_entry = True
            else:
                pending_noncold_label = False
            continue

        code, unclosed = _strip_comment_checked(line, is_macos=is_macos)
        if not code and not unclosed:
            if cur_fn is not None and _is_end_function_comment(line, is_macos=is_macos):
                flush_fn()
                pending_noncold_label = False
            continue
        if unclosed:
            if cur_fn is not None:
                cur_fn.jt_stage = 0
                cur_fn.entry_open = False
                cur_fn.prev_was_loh_label = False
                if cur_fn.prolog_candidate is not None:
                    cur_fn.has_unsafe_after_entry = True
            continue

        has_quote = '"' in code
        if code[0] == "." and _LABEL_DEF_RE.match(code) is None:
            parts = code.split(None, 1)
            directive = parts[0]
            if directive in _NON_AARCH64_DIRECTIVES:
                return {}, {}, existing_osfx, True
            if directive in (".section", ".pushsection"):
                flush_fn()
                pending_noncold_label = False
                seen_section = True
                if directive == ".pushsection":
                    sec_stack.append((cur_sec, prev_sec))
                prev_sec = cur_sec
                cur_sec = _classify_section_args(parts[1], is_macos=is_macos) if len(parts) > 1 else (False, False)
            elif directive in _SHORTHAND_SECTIONS:
                flush_fn()
                pending_noncold_label = False
                seen_section = True
                prev_sec = cur_sec
                cur_sec = (directive == ".text", False)
            elif directive == ".popsection":
                flush_fn()
                pending_noncold_label = False
                seen_section = True
                if sec_stack:
                    cur_sec, prev_sec = sec_stack.pop()
                else:
                    cur_sec = (False, False)
            elif directive == ".previous":
                flush_fn()
                pending_noncold_label = False
                cur_sec, prev_sec = prev_sec, cur_sec
            else:
                if directive.lower() == ".macro":
                    est_text_bytes = MAX_X16_OUTLINING_TEXT_BYTES + 1
                elif (cur_sec[0] or not seen_section) and est_text_bytes <= MAX_X16_OUTLINING_TEXT_BYTES:
                    est_text_bytes += _estimate_directive_bytes(
                        directive, parts[1].strip() if len(parts) > 1 else ""
                    )
                if cur_fn is not None:
                    if directive.startswith(".cfi_"):
                        cur_fn.has_cfi = True
                    if directive in (".size", ".cfi_endproc"):
                        flush_fn()
                        pending_noncold_label = False
                    else:
                        cur_fn.jt_stage = 0
                        cur_fn.prev_was_loh_label = False
                        if directive not in (".loc", ".file"):
                            cur_fn.entry_open = False
            continue

        if _has_unsafe_asm_syntax(code, is_macos=is_macos, has_quote=has_quote):
            if (cur_sec[0] or not seen_section) and est_text_bytes <= MAX_X16_OUTLINING_TEXT_BYTES:
                est_text_bytes += AARCH64_INSN_BYTES
            if cur_fn is not None:
                cur_fn.jt_stage = 0
                cur_fn.entry_open = False
                cur_fn.prev_was_loh_label = False
                if cur_fn.prolog_candidate is not None:
                    cur_fn.has_unsafe_after_entry = True
            continue

        if code.endswith(":"):
            if cur_fn is not None:
                cur_fn.jt_stage = 0
                cur_fn.entry_open = False
                cur_fn.prev_was_loh_label = code[:-1] in loh_labels
                if cur_fn.prolog_candidate is not None:
                    cur_fn.in_entry_block = False
                    cur_fn.x16_defined_here = cur_fn.x16_clobbered_in_entry
            continue

        if _LABEL_DEF_RE.match(code) is not None:
            if (cur_sec[0] or not seen_section) and est_text_bytes <= MAX_X16_OUTLINING_TEXT_BYTES:
                est_text_bytes += AARCH64_INSN_BYTES
            if cur_fn is not None:
                cur_fn.jt_stage = 0
                cur_fn.entry_open = False
                cur_fn.prev_was_loh_label = False
                cur_fn.saw_insn = True
                pending_noncold_label = False
                if cur_fn.prolog_candidate is not None:
                    cur_fn.has_unsafe_after_entry = True
            continue

        if cur_sec[0] or not seen_section:
            if est_text_bytes <= MAX_X16_OUTLINING_TEXT_BYTES:
                est_text_bytes += AARCH64_INSN_BYTES
            if _is_non_aarch64_insn(code, has_quote=has_quote):
                return {}, {}, existing_osfx, True

        if cur_fn is None:
            continue
        cur_fn.saw_insn = True
        cur_fn.last_was_terminator = _UNCONDITIONAL_TERM_RE.match(code) is not None
        pending_noncold_label = False

        if not cur_fn.eligible:
            if _is_end_function_comment(line, is_macos=is_macos):
                flush_fn()
            continue

        # Entry homogeneous prologue + `sub sp` tracking.
        if cur_fn.prolog_candidate is not None:
            if _TRAP_OR_SYSCALL_RE.match(code) is not None:
                cur_fn.has_unsafe_after_entry = True
            if not cur_fn.has_x30_after_entry and (
                _X30_RE.search(code) is not None
                or _BARE_RET_RE.match(code) is not None
                or _PAC_RE.search(code) is not None
            ):
                cur_fn.has_x30_after_entry = True
            if not cur_fn.has_x16_read_before_write and not cur_fn.x16_defined_here:
                if _X16_RE.search(code) is not None:
                    if _is_pure_x16_def(code):
                        cur_fn.x16_defined_here = True
                        if cur_fn.in_entry_block:
                            cur_fn.x16_clobbered_in_entry = True
                    else:
                        cur_fn.has_x16_read_before_write = True
            if cur_fn.in_entry_block and _BRANCH_OR_CALL_OP_RE.match(code) is not None:
                cur_fn.in_entry_block = False
        elif cur_fn.entry_open:
            if cur_fn.entry_step == 0:
                stp_m = _PROLOG_STP_RE.match(code) if code.startswith("stp") else None
                if stp_m is not None:
                    save_bytes = int(stp_m.group(1), 0)
                    if 16 <= save_bytes <= 512 and save_bytes % 16 == 0:
                        cur_fn.entry_step = 1
                    else:
                        cur_fn.entry_open = False
                else:
                    cur_fn.entry_open = False
            elif cur_fn.entry_step == 1:
                parts = code.split() if code.startswith("bl") else ()
                if len(parts) == 2 and parts[0] == "bl" and parts[1] in safe_prologs:
                    cur_fn.prolog_bl_idx = index
                    cur_fn.prolog_sym = parts[1]
                    cur_fn.entry_step = 2
                else:
                    cur_fn.entry_open = False
            elif cur_fn.entry_step == 2:
                sub_m = _SUB_SP_IMM_RE.match(code) if code.startswith("sub") else None
                if sub_m is not None:
                    imm_val = int(sub_m.group(1), 0)
                    if 1 <= imm_val <= 0xFFF:
                        shift = 12 if "lsl" in code else 0
                        cur_fn.prolog_candidate = (
                            (cur_fn.prolog_sym, imm_val, shift),
                            cur_fn.prolog_bl_idx,
                            index,
                        )
                cur_fn.entry_open = False

        # 3-instruction jump-table dispatch tracking.
        prev_loh = cur_fn.prev_was_loh_label
        cur_fn.prev_was_loh_label = False
        matched_jt_continuation = False
        if cur_fn.jt_stage == 2 and cur_fn.jt_s0 is not None and cur_fn.jt_s1 is not None:
            br_m = _JT_BR_RE.match(code) if code.startswith("br") else None
            if br_m is not None and br_m.group(1) == cur_fn.jt_s1[1]:
                i0, ld_op, reg_a, reg_b, reg_c = cur_fn.jt_s0
                i1, reg_d = cur_fn.jt_s1
                cur_fn.jt_candidates.append(((ld_op, reg_a, reg_b, reg_c, reg_d), i0, i1, index))
                matched_jt_continuation = True
            cur_fn.jt_stage = 0
            cur_fn.jt_s0 = None
            cur_fn.jt_s1 = None
        elif cur_fn.jt_stage == 1 and cur_fn.jt_s0 is not None:
            add_m = _JT_ADD_RE.match(code) if code.startswith("add") else None
            if add_m is not None and add_m.group(1) == add_m.group(2) and add_m.group(3) == cur_fn.jt_s0[2]:
                cur_fn.jt_s1 = (index, add_m.group(1))
                cur_fn.jt_stage = 2
                matched_jt_continuation = True
            else:
                cur_fn.jt_stage = 0
                cur_fn.jt_s0 = None

        if not matched_jt_continuation and not prev_loh and code.startswith(("ldrb", "ldrh")):
            if code.startswith("ldrb"):
                ld_m = _JT_LDRB_RE.match(code)
                ld_op = "ldrb"
            else:
                ld_m = _JT_LDRH_RE.match(code)
                ld_op = "ldrh"
            if ld_m is not None:
                cur_fn.jt_s0 = (index, ld_op, ld_m.group(1), ld_m.group(2), ld_m.group(3))
                cur_fn.jt_stage = 1

        if _is_end_function_comment(line, is_macos=is_macos):
            flush_fn()

    flush_fn()
    if est_text_bytes > MAX_X16_OUTLINING_TEXT_BYTES:
        return {}, {}, existing_osfx, False
    return jt_sites, prolog_sites, existing_osfx, False


def _alloc_helper_name(prefix: str, taken: set[str], start_counter: int) -> tuple[str, int]:
    idx = start_counter
    while f"{prefix}{idx}" in taken:
        idx += 1
    name = f"{prefix}{idx}"
    taken.add(name)
    return name, idx + 1


def _eol(line: str) -> str:
    return "\r\n" if line.endswith("\r\n") else "\n"


def _emit_synthesized_helpers(
    jt_named: list[tuple[str, _JtKey]],
    prolog_named: list[tuple[str, _PrologKey]],
    *,
    is_macos: bool,
) -> list[str]:
    if not jt_named and not prolog_named:
        return []
    emitted: list[str] = []
    if is_macos:
        emitted.append("\t.section\t__TEXT,__text,regular,pure_instructions\n")
    for name, (ld_op, reg_a, reg_b, reg_c, reg_d) in jt_named:
        if not is_macos:
            emitted.append(f'\t.section\t.text.unlikely.{name},"ax",@progbits\n')
        emitted.append("\t.p2align\t2\n")
        if not is_macos:
            emitted.append(f"\t.type\t{name},@function\n")
        emitted.append(f"{name}:\n")
        if ld_op == "ldrb":
            emitted.append(f"\tldrb\tw{reg_a}, [x{reg_b}, x{reg_c}]\n")
        else:
            emitted.append(f"\tldrh\tw{reg_a}, [x{reg_b}, x{reg_c}, lsl #1]\n")
        emitted.append(f"\tadd\tx{reg_d}, x{reg_d}, x{reg_a}, lsl #2\n")
        emitted.append(f"\tbr\tx{reg_d}\n")
        if not is_macos:
            emitted.append(f"\t.size\t{name}, .-{name}\n")
    for name, (prolog_sym, imm_val, shift) in prolog_named:
        imm_text = f"#{imm_val}" if shift == 0 else f"#{imm_val}, lsl #{shift}"
        if not is_macos:
            emitted.append(f'\t.section\t.text.unlikely.{name},"ax",@progbits\n')
        emitted.append("\t.p2align\t2\n")
        if not is_macos:
            emitted.append(f"\t.type\t{name},@function\n")
        emitted.append(f"{name}:\n")
        emitted.append("\tmov\tx16, x30\n")
        emitted.append(f"\tbl\t{prolog_sym}\n")
        emitted.append(f"\tsub\tsp, sp, {imm_text}\n")
        emitted.append("\tret\tx16\n")
        if not is_macos:
            emitted.append(f"\t.size\t{name}, .-{name}\n")
    return emitted


def _helper_insert_index(out_lines: list[str], *, is_macos: bool) -> int:
    if is_macos:
        return next(
            (i for i in range(len(out_lines) - 1, -1, -1) if out_lines[i].strip() == ".subsections_via_symbols"),
            len(out_lines),
        )
    ins_idx = len(out_lines)
    for i in range(len(out_lines) - 1, -1, -1):
        stripped = out_lines[i].strip()
        if stripped == ".addrsig":
            ins_idx = i
        elif stripped.startswith(('.section\t".note.GNU-stack"', '.section ".note.GNU-stack"')):
            return i
    return ins_idx


def _empty_summary() -> dict[str, object]:
    return {
        "applied": False,
        "fallback": False,
        "fallback_reason": None,
        "outlined_helpers": 0,
        "eligible_helpers": 0,
        "refused_helpers": 0,
        "rewritten_helpers": 0,
        "rewritten_call_sites": 0,
        "jt_helpers": 0,
        "jt_rewritten_sites": 0,
        "jt_saved_bytes_estimate": 0,
        "prolog_helpers": 0,
        "prolog_rewritten_sites": 0,
        "prolog_saved_bytes_estimate": 0,
        "saved_text_bytes_estimate": 0,
        "cold_func_descs": 0,
        "expected_cold_symbols": [],
    }


def rewrite_assembly(
    in_asm: pathlib.Path,
    out_asm: pathlib.Path,
    *,
    is_macos: bool,
    ir_path: pathlib.Path | None = None,
    order_symbols: Iterable[str] = (),
    apply_rewrites: bool = True,
) -> dict[str, object]:
    """Rewrite safe `OUTLINED_FUNCTION_*` suffixes and cold AArch64 jump-table
    dispatch and prologue-frame patterns in `in_asm`, writing `out_asm`.
    Leaves non-AArch64 assembly completely unchanged."""
    raw_bytes = _read_raw_bytes(in_asm, "candidate assembly")

    ir_triple: str | None = None
    cold_symbols: set[str] = set()
    guarded_symbols: set[str] = set()
    defined_symbols: set[str] = set()
    if ir_path is not None:
        ir_triple, cold_symbols, guarded_symbols, defined_symbols = _parse_ir_functions(
            ir_path, is_macos=is_macos, stop_if_non_aarch64=True,
        )
        if ir_triple is not None and not ir_triple.startswith(_AARCH64_TRIPLE_PREFIXES):
            try:
                out_asm.write_bytes(raw_bytes)
            except OSError as error:
                raise OutlinerSuffixError(
                    f"could not write rewritten candidate assembly: {path_error(out_asm, error)}"
                ) from error
            return _empty_summary()

    lines = [b.decode("latin-1") for b in raw_bytes.splitlines(keepends=True)]
    helper_pattern = re.compile(r"^_OUTLINED_FUNCTION_[0-9_]+$" if is_macos else r"^OUTLINED_FUNCTION_[0-9_]+$")
    prolog_pattern = re.compile(
        r"^_OUTLINED_FUNCTION_PROLOG_[A-Za-z0-9_]+$" if is_macos else r"^OUTLINED_FUNCTION_PROLOG_[A-Za-z0-9_]+$"
    )
    found = _index_definitions(
        lines, is_macos=is_macos, helper_pattern=helper_pattern, prolog_pattern=prolog_pattern,
    )

    expected_cold_symbols: set[str] = set()
    if is_macos and ir_path is not None:
        expected_cold_symbols = _validate_cold_symbols(cold_symbols, found)
    elif not is_macos:
        cold_symbols = set()

    order_set = set(order_symbols)
    references = _index_references(
        lines, is_macos=is_macos, helper_pattern=helper_pattern, order_symbols=order_set,
    )
    safe_prologs = {
        sym
        for sym, (start, end) in found.prolog_ranges.items()
        if found.counts.get(sym, 0) == 1 and _is_safe_prolog_helper(lines, start, end, is_macos=is_macos)
    }
    jt_sites, prolog_sites, existing_osfx, is_non_aarch64 = _scan_cold_patterns(
        lines,
        found,
        is_macos=is_macos,
        cold_symbols=cold_symbols,
        guarded_symbols=guarded_symbols,
        defined_symbols=defined_symbols,
        order_symbols=order_set,
        safe_prologs=safe_prologs,
        loh_labels=references.loh_labels,
        collect_patterns=apply_rewrites,
    )
    if is_non_aarch64:
        try:
            out_asm.write_bytes(raw_bytes)
        except OSError as error:
            raise OutlinerSuffixError(
                f"could not write rewritten candidate assembly: {path_error(out_asm, error)}"
            ) from error
        return _empty_summary()

    clean = _clean_helpers(lines, found, references, is_macos=is_macos)
    mapping = _plan_rewrites(clean, references) if apply_rewrites else {}

    line_repl = {idx: (s, f"{b}+{off}") for s, (b, off) in mapping.items() for idx in references.direct_callers[s]}
    whole_line_repl: dict[int, str] = {}

    taken_names = set(found.counts) | order_set | existing_osfx
    for alias, target in found.aliases:
        taken_names.add(alias)
        taken_names.add(target)

    sym_prefix = "_" if is_macos else ""
    jt_named: list[tuple[str, _JtKey]] = []
    jt_rewritten_sites = 0
    jt_saved = 0
    jt_counter = 0
    for key in sorted(jt_sites, key=lambda k: (-len(jt_sites[k]), k)):
        valid_sites = [
            site for site in jt_sites[key]
            if site[0] not in line_repl and site[1] not in line_repl and site[2] not in line_repl
        ]
        if len(valid_sites) < MIN_JT_COUNT:
            continue
        helper_name, jt_counter = _alloc_helper_name(f"{sym_prefix}pgso_osfx_jt_", taken_names, jt_counter)
        jt_named.append((helper_name, key))
        for i0, i1, i2 in valid_sites:
            whole_line_repl[i0] = f"\tb\t{helper_name}{_eol(lines[i0])}"
            whole_line_repl[i1] = ""
            whole_line_repl[i2] = ""
        jt_rewritten_sites += len(valid_sites)
        jt_saved += (2 * len(valid_sites) - 3) * AARCH64_INSN_BYTES

    prolog_named: list[tuple[str, _PrologKey]] = []
    prolog_rewritten_sites = 0
    prolog_saved = 0
    prolog_counter = 0
    for key in sorted(prolog_sites, key=lambda k: (-len(prolog_sites[k]), k)):
        valid_sites = [
            site for site in prolog_sites[key]
            if site[0] not in line_repl and site[1] not in line_repl
            and site[0] not in whole_line_repl and site[1] not in whole_line_repl
        ]
        if len(valid_sites) < MIN_PROLOG_FUSE_COUNT:
            continue
        helper_name, prolog_counter = _alloc_helper_name(f"{sym_prefix}pgso_osfx_prolog_", taken_names, prolog_counter)
        prolog_named.append((helper_name, key))
        for bl_idx, sub_idx in valid_sites:
            whole_line_repl[bl_idx] = f"\tbl\t{helper_name}{_eol(lines[bl_idx])}"
            whole_line_repl[sub_idx] = ""
        prolog_rewritten_sites += len(valid_sites)
        prolog_saved += (len(valid_sites) - PROLOG_TRAMPOLINE_INSNS) * AARCH64_INSN_BYTES

    out_lines: list[str] = []
    for i, line in enumerate(lines):
        if i in whole_line_repl:
            replacement = whole_line_repl[i]
            if replacement:
                out_lines.append(replacement)
        elif i in line_repl:
            out_lines.append(line.replace(line_repl[i][0], line_repl[i][1], 1))
        else:
            out_lines.append(line)

    helper_lines = _emit_synthesized_helpers(jt_named, prolog_named, is_macos=is_macos)
    desc_lines = (
        [f"\t.desc {_format_asm_symbol(sym)}, {N_COLD_FUNC:#x}\n" for sym in sorted(cold_symbols)]
        if is_macos and cold_symbols
        else []
    )
    if helper_lines or desc_lines:
        ins_idx = _helper_insert_index(out_lines, is_macos=is_macos)
        if ins_idx > 0 and not out_lines[ins_idx - 1].endswith(("\n", "\r")):
            out_lines[ins_idx - 1] += "\n"
        out_lines[ins_idx:ins_idx] = helper_lines + desc_lines

    _write_raw_text(out_asm, "".join(out_lines), "rewritten candidate assembly")
    suffix_saved = sum(len(clean[s]) * AARCH64_INSN_BYTES for s in mapping)
    return {
        "applied": bool(mapping) or bool(jt_named) or bool(prolog_named) or (not apply_rewrites),
        "fallback": False,
        "fallback_reason": None,
        "outlined_helpers": len(found.helper_ranges),
        "eligible_helpers": len(clean),
        "refused_helpers": len(references.refused),
        "rewritten_helpers": len(mapping),
        "rewritten_call_sites": len(line_repl),
        "jt_helpers": len(jt_named),
        "jt_rewritten_sites": jt_rewritten_sites,
        "jt_saved_bytes_estimate": jt_saved,
        "prolog_helpers": len(prolog_named),
        "prolog_rewritten_sites": prolog_rewritten_sites,
        "prolog_saved_bytes_estimate": prolog_saved,
        "saved_text_bytes_estimate": suffix_saved + jt_saved + prolog_saved,
        "cold_func_descs": len(cold_symbols),
        "expected_cold_symbols": sorted(expected_cold_symbols),
    }
