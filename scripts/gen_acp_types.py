"""Writes the ACP v1 types of src/protocol/acp/ from the pinned ACP schema.

`python3 -m scripts.gen_acp_types` reads src/protocol/spec/acp/v1/schema.json
and writes two files:

* src/protocol/acp/types.zig: one Zig type for each schema type that a
  message (a `$defs` entry with `x-method`) reaches, the `shape.Type` table
  that `codec.zig` walks for each, and `messages`, one row per message.
* src/protocol/acp/round_trip_samples.txt: lines `<message> <json>`, JSON
  that this generator builds from its own reading of the schema, in the
  member order `codec.encode` writes. The round-trip test in acp.zig decodes
  each and must encode the same bytes, so a hand edit to types.zig that names
  a member, a tag or a variant unlike the samples fails. The samples share
  the generator's reading, so they cannot catch a mistake in it;
  ci/arch-v2/test_acp_messages.py compares each object's member names with
  the schema itself. They are
  not all valid against the schema: an `other` variant's sample holds only an
  unknown tag and one more member, and a member decoded as any JSON value
  (`_meta`, `rawInput`, `ElicitationContentValue`) gets an object.

`--check` writes nothing and exits 1 when either file differs from what the
schema gives. Every property of a type becomes a field. A keyword outside
the ones this file names (KNOWN_DEF_KEYS, KNOWN_PROPERTY_KEYS,
KNOWN_VARIANT_KEYS) stops it, and so does a property or variant shape it
cannot map to a Zig type. The validation keywords in IGNORED_KEYS, such as
`minLength`, are read past: the codec does not enforce them.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import pathlib
import re
import subprocess
import sys

from scripts import child_process
from scripts.zig_imports import display

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
SCHEMA = "src/protocol/spec/acp/v1/schema.json"
TYPES = "src/protocol/acp/types.zig"
SAMPLES = "src/protocol/acp/round_trip_samples.txt"
# How long `zig fmt` may take to format the generated types.
ZIG_FMT_SECONDS = 120

ZIG_KEYWORDS = frozenset(
    "addrspace align allowzero and anyframe anytype asm break callconv catch comptime const continue defer else enum "
    "errdefer error export extern fn for if inline linksection noalias noinline nosuspend opaque or orelse packed pub "
    "resume return struct suspend switch test threadlocal try union unreachable var volatile while".split()
)
# Members every generated object struct has, which no field may reuse.
RESERVED_MEMBERS = frozenset({"zero", "table", "variant"})
INTEGER_FORMATS = {"uint16": "uint16", "uint32": "uint32", "uint64": "uint64", "int64": "int64"}
# Annotations that change neither the Zig type nor the JSON.
IGNORED_KEYS = frozenset({"description", "title", "format", "minimum", "maximum", "minLength", "x-docs-ignore"})
DECODE_RULE_KEYS = frozenset({"x-deserialize-default-on-error", "x-deserialize-skip-invalid-items", "x-deserialize-default-on-null"})
# Every keyword this file reads, for a $defs entry, a property, and a variant
# of a choice other than `other` (whose members are kept as JSON).
KNOWN_DEF_KEYS = IGNORED_KEYS | {"type", "properties", "required", "anyOf", "oneOf", "discriminator", "x-side", "x-method"}
KNOWN_PROPERTY_KEYS = IGNORED_KEYS | DECODE_RULE_KEYS | {"type", "items", "additionalProperties", "$ref", "allOf", "anyOf", "const", "default"}
KNOWN_VARIANT_KEYS = IGNORED_KEYS | {"type", "properties", "required", "allOf", "items", "const"}


def check_keys(where: str, schema: dict, known: frozenset[str]) -> None:
    unknown = sorted(set(schema) - known)
    if unknown:
        raise SchemaError(f"{where}: unknown schema keywords {unknown}")


class SchemaError(Exception):
    pass


@dataclasses.dataclass
class Scalar:
    kind: str  # string, boolean, uint16, uint32, uint64, int64, float64, json, request_id
    zig: str  # the Zig type a field of this scalar has, such as SessionId


@dataclasses.dataclass
class Enum:
    name: str
    values: list[str]
    doc: str = ""


@dataclasses.dataclass
class Field:
    json_name: str
    zig_name: str
    node: object
    optional: bool
    required: bool
    lenient: bool
    skip_bad_items: bool
    null_is_zero: bool
    doc: str = ""


@dataclasses.dataclass
class Obj:
    name: str
    fields: list[Field] = dataclasses.field(default_factory=list)
    flatten: Choice | None = None
    doc: str = ""
    nested: list[object] = dataclasses.field(default_factory=list)


@dataclasses.dataclass
class Variant:
    name: str
    tag: str | None
    payload: object  # Obj, ListOf, or EMPTY


@dataclasses.dataclass
class Choice:
    name: str
    discriminator: str | None
    variants: list[Variant]
    has_other: bool
    doc: str = ""
    nested: list[object] = dataclasses.field(default_factory=list)


@dataclasses.dataclass
class ListOf:
    item: object


@dataclasses.dataclass
class MapOf:
    entry: Obj
    value: object


EMPTY = "empty"


def snake(name: str) -> str:
    text = re.sub(r"[^0-9A-Za-z]+", "_", name.lstrip("_"))
    text = re.sub(r"([a-z0-9])([A-Z])", r"\1_\2", text)
    text = re.sub(r"([A-Z]+)([A-Z][a-z])", r"\1_\2", text)
    return text.strip("_").lower()


def pascal(name: str) -> str:
    return "".join(part[:1].upper() + part[1:] for part in snake(name).split("_"))


def ident(name: str) -> str:
    return f'@"{name}"' if name in ZIG_KEYWORDS or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", name) else name


def const_prefix(zig_path: str) -> str:
    return "_".join(snake(part) for part in zig_path.split("."))


def first_sentence(text: str | None) -> str:
    if not text:
        return ""
    paragraph = text.strip().split("\n\n")[0].replace("\n", " ")
    paragraph = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", paragraph)
    match = re.match(r"(.+?[.!?])(\s|$)", paragraph)
    return (match.group(1) if match else paragraph).strip()


def is_zero_object(value: object) -> bool:
    """`value` holds only false, empty lists and objects like it: the zero
    value of a struct whose fields with defaults are all such."""
    if isinstance(value, dict):
        return all(is_zero_object(member) for member in value.values())
    return value is False or value == []


def ref_name(schema: dict) -> str | None:
    if "$ref" in schema:
        return schema["$ref"].removeprefix("#/$defs/")
    all_of = schema.get("allOf")
    if isinstance(all_of, list) and len(all_of) == 1 and "$ref" in all_of[0]:
        return all_of[0]["$ref"].removeprefix("#/$defs/")
    return None


class Model:
    def __init__(self, schema: dict):
        self.defs: dict = schema["$defs"]
        self.nodes: dict[str, object] = {}
        self.top: list[object] = []  # named top-level types, in schema order
        self.aliases: dict[str, tuple[str, str]] = {}  # name -> (zig type, doc)
        self.messages = [name for name, body in self.defs.items() if "x-method" in body]
        for name in self.messages:
            self.resolve_def(name)

    # A schema type reached by name.
    def resolve_def(self, name: str) -> object:
        if name in self.nodes:
            return self.nodes[name]
        if name not in self.defs:
            raise SchemaError(f"{name}: no such $defs entry")
        body = self.defs[name]
        check_keys(name, body, KNOWN_DEF_KEYS)
        doc = first_sentence(body.get("description"))
        if name == "RequestId":
            node: object = Scalar("request_id", "RequestId")
            self.nodes[name] = node
            return node
        unions = body.get("anyOf") or body.get("oneOf")
        kind = body.get("type")
        if kind == "string" and not unions:
            self.aliases[name] = ("[]const u8", doc)
            node = Scalar("string", name)
        elif kind == "integer" and not unions:
            fmt = INTEGER_FORMATS.get(body.get("format", ""))
            if fmt != "uint16":
                raise SchemaError(f"{name}: integer alias of format {body.get('format')!r}")
            self.aliases[name] = ("u16", doc)
            node = Scalar("uint16", name)
        elif kind == "object" or "properties" in body:
            obj = Obj(name, doc=doc)
            self.nodes[name] = obj
            self.top.append(obj)
            self.fill_object(obj, body)
            if unions:
                obj.flatten = self.choice(f"{name}.Variant", unions, name, obj.nested, body.get("discriminator"))
                obj.nested.insert(0, obj.flatten)
            return obj
        elif unions and all(self.is_string_const(alt) or self.is_other_string(alt) for alt in unions):
            values = [alt["const"] for alt in unions if self.is_string_const(alt)]
            if any(self.is_other_string(alt) for alt in unions):
                known = ", ".join(f"`{value}`" for value in values)
                self.aliases[name] = ("[]const u8", f"{doc} Known values: {known}; any other string is kept.".strip())
                node = Scalar("string", name)
            else:
                node = Enum(name, values, doc)
                self.top.append(node)
        elif unions and all(self.is_scalar_alt(alt) for alt in unions):
            node = Scalar("json", "?std.json.Value")
        elif unions:
            choice = Choice(name, None, [], False, doc)
            self.nodes[name] = choice
            self.top.append(choice)
            built = self.choice(name, unions, name, choice.nested, body.get("discriminator"))
            choice.discriminator, choice.variants, choice.has_other = built.discriminator, built.variants, built.has_other
            return choice
        else:
            raise SchemaError(f"{name}: unknown schema shape {sorted(body)}")
        self.nodes[name] = node
        return node

    @staticmethod
    def is_string_const(alt: dict) -> bool:
        return alt.get("type") == "string" and "const" in alt and not (set(alt) - IGNORED_KEYS - {"type", "const"})

    @staticmethod
    def is_other_string(alt: dict) -> bool:
        return alt.get("type") == "string" and alt.get("title") == "other" and not (set(alt) - IGNORED_KEYS - {"type"})

    @staticmethod
    def is_scalar_alt(alt: dict) -> bool:
        kind = alt.get("type")
        if kind in ("string", "integer", "number", "boolean"):
            return True
        return kind == "array" and alt.get("items", {}).get("type") == "string"

    def fill_object(self, obj: Obj, body: dict) -> None:
        required = set(body.get("required", []))
        properties = body.get("properties", {})
        missing = required - set(properties)
        if missing:
            raise SchemaError(f"{obj.name}: required {sorted(missing)} without a property")
        names: set[str] = set()
        for json_name, prop in properties.items():
            zig_name = snake(json_name) or json_name
            if zig_name in RESERVED_MEMBERS or zig_name in names:
                raise SchemaError(f"{obj.name}.{json_name}: field name {zig_name} is taken")
            names.add(zig_name)
            node, nullable = self.resolve_property(obj, json_name, prop)
            is_required = json_name in required
            optional = not is_required and "default" not in prop
            if "default" in prop and nullable:
                raise SchemaError(f"{obj.name}.{json_name}: a nullable member with a default")
            if is_required and nullable:
                raise SchemaError(f"{obj.name}.{json_name}: a required nullable member")
            obj.fields.append(
                Field(
                    json_name=json_name,
                    zig_name=zig_name,
                    node=node,
                    optional=optional,
                    required=is_required,
                    lenient=bool(prop.get("x-deserialize-default-on-error")),
                    skip_bad_items=bool(prop.get("x-deserialize-skip-invalid-items")),
                    null_is_zero=bool(prop.get("x-deserialize-default-on-null")),
                    doc=first_sentence(prop.get("description")),
                )
            )
            if "default" in prop:
                self.check_default_is_zero(obj, json_name, node, prop["default"])

    def check_default_is_zero(self, obj: Obj, json_name: str, node: object, default: object) -> None:
        """A schema default must be the Zig zero value, which decode starts from."""
        zero = sample(node, 0, json_name, minimal=True)
        if isinstance(node, Enum):
            zero = node.values[0]
        if isinstance(node, Obj):
            if not is_zero_object(default):
                raise SchemaError(f"{obj.name}.{json_name}: default {default!r} is not the zero value")
            return
        if default != zero:
            raise SchemaError(f"{obj.name}.{json_name}: default {default!r} is not the zero value {zero!r}")

    def resolve_property(self, owner: Obj, json_name: str, prop: dict) -> tuple[object, bool]:
        check_keys(f"{owner.name}.{json_name}", prop, KNOWN_PROPERTY_KEYS)
        keys = set(prop) - IGNORED_KEYS - DECODE_RULE_KEYS - {"default"}
        if not keys:
            return Scalar("json", "?std.json.Value"), False
        named = ref_name(prop)
        if named and keys <= {"$ref", "allOf"}:
            return self.resolve_def(named), False
        any_of = prop.get("anyOf")
        if keys == {"anyOf"} and len(any_of) == 2 and any_of[1] == {"type": "null"} and "$ref" in any_of[0]:
            return self.resolve_def(ref_name(any_of[0])), True
        kinds = prop.get("type")
        kinds = [kinds] if isinstance(kinds, str) else list(kinds or [])
        nullable = "null" in kinds
        kinds = [kind for kind in kinds if kind != "null"]
        if len(kinds) != 1 or "anyOf" in prop or "oneOf" in prop:
            raise SchemaError(f"{owner.name}.{json_name}: unknown property shape {prop}")
        kind = kinds[0]
        if kind == "string":
            if "const" in prop:
                raise SchemaError(f"{owner.name}.{json_name}: a const member outside a choice")
            return Scalar("string", "[]const u8"), nullable
        if kind == "boolean":
            return Scalar("boolean", "bool"), nullable
        if kind == "integer":
            fmt = INTEGER_FORMATS.get(prop.get("format", ""))
            if fmt is None:
                raise SchemaError(f"{owner.name}.{json_name}: integer format {prop.get('format')!r}")
            return Scalar(fmt, {"uint16": "u16", "uint32": "u32", "uint64": "u64", "int64": "i64"}[fmt]), nullable
        if kind == "number":
            return Scalar("float64", "f64"), nullable
        if kind == "array":
            items = prop.get("items", {})
            if items == {"type": "string"}:
                return ListOf(Scalar("string", "[]const u8")), nullable
            if "$ref" in items and len(items) == 1:
                return ListOf(self.resolve_def(ref_name(items))), nullable
            raise SchemaError(f"{owner.name}.{json_name}: unknown array items {items}")
        if kind == "object":
            extra = prop.get("additionalProperties")
            if extra is True:
                return Scalar("json", "?std.json.Value"), nullable
            if isinstance(extra, dict):
                if extra == {"type": "string"}:
                    value: object = Scalar("string", "[]const u8")
                elif "$ref" in extra and len(extra) == 1:
                    value = self.resolve_def(ref_name(extra))
                else:
                    raise SchemaError(f"{owner.name}.{json_name}: unknown map values {extra}")
                entry = Obj(f"{owner.name}.{pascal(json_name)}Entry", doc=f"One member of `{json_name}`.")
                entry.fields = [
                    Field("key", "key", Scalar("string", "[]const u8"), False, True, False, False, False),
                    Field("value", "value", value, False, True, False, False, False),
                ]
                owner.nested.append(entry)
                return MapOf(entry, value), nullable
        raise SchemaError(f"{owner.name}.{json_name}: unknown property shape {prop}")

    def choice(self, name: str, alts: list[dict], owner: str, nested: list[object], discriminator: dict | None) -> Choice:
        """The choice `name` among `alts`. Variant objects the schema writes
        inline become types nested in `owner`, listed in `nested`."""
        tag_name = discriminator.get("propertyName") if discriminator else None
        for alt in alts:
            for prop_name, prop in alt.get("properties", {}).items():
                if "const" in prop:
                    if tag_name not in (None, prop_name):
                        raise SchemaError(f"{name}: two discriminators {tag_name} and {prop_name}")
                    tag_name = prop_name
        variants: list[Variant] = []
        has_other = False
        for alt in alts:
            properties = dict(alt.get("properties", {}))
            tag = None
            if tag_name and tag_name in properties:
                tag_prop = properties.pop(tag_name)
                if "const" not in tag_prop:
                    if alt.get("title") != "other":
                        raise SchemaError(f"{name}: a variant names {tag_name} without a const")
                    has_other = True
                    continue
                tag = tag_prop["const"]
            check_keys(f"{name} variant", alt, KNOWN_VARIANT_KEYS)
            for prop_name, prop in properties.items():
                check_keys(f"{name}.{prop_name}", prop, KNOWN_PROPERTY_KEYS)
            named = ref_name(alt)
            variant_name = snake(tag or alt.get("title") or named or "")
            if not variant_name:
                raise SchemaError(f"{name}: a variant without a name")
            if alt.get("type") == "array":
                items = alt.get("items", {})
                if "$ref" not in items:
                    raise SchemaError(f"{name}.{variant_name}: unknown array variant")
                payload: object = ListOf(self.resolve_def(ref_name(items)))
            elif properties:
                if named:
                    raise SchemaError(f"{name}.{variant_name}: a variant with both members and a $ref")
                payload = Obj(f"{owner}.{pascal(variant_name)}", doc=f"The members of the `{variant_name}` variant.")
                self.fill_object(payload, {"properties": properties, "required": [r for r in alt.get("required", []) if r != tag_name]})
                nested.append(payload)
            elif named:
                payload = self.resolve_def(named)
                if not isinstance(payload, Obj):
                    raise SchemaError(f"{name}.{variant_name}: variant {named} is not an object")
            elif tag is not None:
                payload = EMPTY
            else:
                raise SchemaError(f"{name}.{variant_name}: unknown variant shape {sorted(alt)}")
            if any(v.name == variant_name for v in variants) or variant_name == "other":
                raise SchemaError(f"{name}: variant name {variant_name} is taken")
            variants.append(Variant(ident(variant_name), tag, payload))
        if not variants:
            raise SchemaError(f"{name}: a choice without variants")
        if tag_name is None and has_other:
            raise SchemaError(f"{name}: `other` without a discriminator")
        return Choice(name, tag_name, variants, has_other)


# The JSON `codec.encode` writes for one value: every member of each object in
# schema order, a flattened choice after its object's members, and the tag
# before a variant's own members. `j` picks the variant of each choice, the
# member of each enum and the values, so each sample differs; `minimal` leaves
# out every optional member and empties every list.
def sample(node: object, j: int, label: str, minimal: bool = False) -> object:
    if isinstance(node, Scalar):
        if node.kind == "string":
            return f"{label}-{j}"
        if node.kind == "boolean":
            return j % 2 == 1
        if node.kind == "uint16":
            return 1 + j
        if node.kind == "uint32":
            return 70000 + j
        if node.kind == "uint64":
            # Past i64, so std.json keeps it as a number string.
            return 2**63 + j
        if node.kind == "int64":
            return -5 - j
        if node.kind == "float64":
            return 0.5 + j
        if node.kind == "json":
            return {"note": f"{label}-{j}", "items": [j, "x", None, True]}
        if node.kind == "request_id":
            return [7 + j, f"{label}-{j}", None][j % 3]
    if isinstance(node, Enum):
        return node.values[j % len(node.values)]
    if isinstance(node, ListOf):
        return [] if minimal else [sample(node.item, j, label)]
    if isinstance(node, MapOf):
        return {} if minimal else {f"{label}-key-{j}": sample(node.value, j, label)}
    if isinstance(node, Obj):
        out: dict = {}
        add_members(out, node, j, minimal)
        return out
    if isinstance(node, Choice):
        return choice_sample(node, j, minimal, own=None)
    raise SchemaError(f"no sample for {node!r}")


def add_members(out: dict, obj: Obj, j: int, minimal: bool) -> None:
    for field in obj.fields:
        if minimal and field.optional:
            continue
        out[field.json_name] = sample(field.node, j, field.json_name, minimal)
    if obj.flatten is not None:
        choice_sample(obj.flatten, j, minimal, own=out)


def choice_sample(choice: Choice, j: int, minimal: bool, own: dict | None) -> object:
    count = len(choice.variants) + (1 if choice.has_other else 0)
    index = 0 if minimal else j % count
    out = own if own is not None else {}
    if index == len(choice.variants):
        out[choice.discriminator] = "x-unknown-tag"
        out["x-extra"] = j
        return out
    variant = choice.variants[index]
    if isinstance(variant.payload, ListOf):
        if own is not None:
            raise SchemaError(f"{choice.name}: a list variant in a flattened choice")
        return sample(variant.payload, j, variant.name, minimal)
    if variant.tag is not None:
        out[choice.discriminator] = variant.tag
    if isinstance(variant.payload, Obj):
        add_members(out, variant.payload, j, minimal)
    return out


def reachable_counts(node: object, seen: set[int]) -> int:
    """The most variants or enum members of any choice or enum `node` reaches."""
    if id(node) in seen:
        return 1
    seen.add(id(node))
    if isinstance(node, Enum):
        return len(node.values)
    if isinstance(node, (ListOf,)):
        return reachable_counts(node.item, seen)
    if isinstance(node, MapOf):
        return reachable_counts(node.value, seen)
    if isinstance(node, Obj):
        most = 1
        for field in node.fields:
            most = max(most, reachable_counts(field.node, seen))
        if node.flatten is not None:
            most = max(most, reachable_counts(node.flatten, seen))
        return most
    if isinstance(node, Choice):
        most = len(node.variants) + (1 if node.has_other else 0)
        for variant in node.variants:
            if variant.payload is not EMPTY:
                most = max(most, reachable_counts(variant.payload, seen))
        return most
    return 1


SCALAR_TABLES = {
    ("string", False): "string",
    ("string", True): "opt_string",
    ("boolean", False): "boolean",
    ("boolean", True): "opt_boolean",
    ("uint16", False): "uint16",
    ("uint32", False): "uint32",
    ("uint32", True): "opt_uint32",
    ("uint64", False): "uint64",
    ("uint64", True): "opt_uint64",
    ("int64", True): "opt_int64",
    ("float64", False): "float64",
    ("float64", True): "opt_float64",
    ("json", False): "json",
    ("json", True): "json",
    ("request_id", False): "request_id",
}
SCALAR_ZERO = {"string": '""', "boolean": "false", "uint16": "0", "uint32": "0", "uint64": "0", "float64": "0"}


class ZigWriter:
    """Writes types.zig: the types, then their tables."""

    def __init__(self, model: Model):
        self.model = model
        self.tables: dict[str, str] = {}  # const name -> declaration, in first-use order

    def table(self, name: str, text: str) -> str:
        self.tables.setdefault(name, text)
        return f"&{name}"

    @staticmethod
    def item_key(node: object) -> str:
        if isinstance(node, Scalar) and node.kind == "string":
            return "string"
        if isinstance(node, (Obj, Choice, Enum)):
            return const_prefix(node.name)
        raise SchemaError(f"no list of {node!r}")

    def item_type_text(self, node: object) -> str:
        if isinstance(node, Scalar):
            return node.zig
        if isinstance(node, (Obj, Choice, Enum)):
            return node.name
        raise SchemaError(f"no item type for {node!r}")

    def field_type(self, node: object, optional: bool) -> tuple[str, str]:
        """The Zig type of a field holding `node`, and its zero value."""
        if isinstance(node, Scalar):
            if node.kind == "json":
                return "?std.json.Value", "null"
            if node.kind == "request_id":
                return "RequestId", ".null"
            return (f"?{node.zig}", "null") if optional else (node.zig, SCALAR_ZERO[node.kind])
        if isinstance(node, Enum):
            return (f"?{node.name}", "null") if optional else (node.name, f".{self.member(node.values[0])}")
        if isinstance(node, (Obj, Choice)):
            return (f"?*const {node.name}", "null") if optional else (node.name, ".{}")
        if isinstance(node, ListOf):
            item = self.item_type_text(node.item)
            return (f"?[]const {item}", "null") if optional else (f"[]const {item}", "&.{}")
        if isinstance(node, MapOf):
            return (f"?[]const {node.entry.name}", "null") if optional else (f"[]const {node.entry.name}", "&.{}")
        raise SchemaError(f"no field type for {node!r}")

    def type_ref(self, node: object, optional: bool) -> str:
        """`&name` of the shape.Type table for a field holding `node`."""
        if isinstance(node, Scalar):
            name = SCALAR_TABLES.get((node.kind, optional))
            if name is None:
                raise SchemaError(f"no table for an {'optional ' if optional else ''}{node.kind}")
            return f"&shape.{name}"
        prefix = const_prefix(node.name) if isinstance(node, (Obj, Choice, Enum)) else None
        if isinstance(node, Enum):
            if not optional:
                return f"&{prefix}_type"
            return self.table(
                f"{prefix}_opt_type",
                f"const {prefix}_opt_type: shape.Type = .{{ .kind = .opt_enumeration, .size = @sizeOf(?{node.name}), "
                f".alignment = @alignOf(?{node.name}), .zero = shape.zero_opt_enumeration, .names = &{prefix}_names }};",
            )
        if isinstance(node, (Obj, Choice)):
            if not optional:
                return f"&{prefix}_type"
            return self.table(
                f"{prefix}_optional_type",
                f"const {prefix}_optional_type: shape.Type = .{{ .kind = .optional, .size = @sizeOf(?*const {node.name}), "
                f".alignment = @alignOf(?*const {node.name}), .zero = shape.zero_optional, .item = &{prefix}_type }};",
            )
        if isinstance(node, ListOf):
            key = self.item_key(node.item)
            item = self.item_type_text(node.item)
            item_ref = self.type_ref(node.item, False)
            if optional:
                return self.table(
                    f"{key}_opt_list_type",
                    f"const {key}_opt_list_type: shape.Type = .{{ .kind = .opt_list, .size = @sizeOf(?[]const {item}), "
                    f".alignment = @alignOf(?[]const {item}), .zero = shape.zero_opt_slice, .item = {item_ref} }};",
                )
            return self.table(
                f"{key}_list_type",
                f"const {key}_list_type: shape.Type = .{{ .kind = .list, .size = @sizeOf([]const {item}), "
                f".alignment = @alignOf([]const {item}), .zero = shape.zero_slice, .item = {item_ref} }};",
            )
        if isinstance(node, MapOf):
            key = const_prefix(node.entry.name)
            entry = node.entry.name
            kind, zero, suffix = ("opt_map", "zero_opt_slice", "opt_map") if optional else ("map", "zero_slice", "map")
            wrapper = f"?[]const {entry}" if optional else f"[]const {entry}"
            return self.table(
                f"{key}_{suffix}_type",
                f"const {key}_{suffix}_type: shape.Type = .{{ .kind = .{kind}, .size = @sizeOf({wrapper}), "
                f".alignment = @alignOf({wrapper}), .zero = shape.{zero}, .item = &{key}_type }};",
            )
        raise SchemaError(f"no table for {node!r}")

    @staticmethod
    def member(value: str) -> str:
        return ident(snake(value))

    def write(self) -> str:
        model = self.model
        lines = [
            "//! The ACP v1 types that a message in `spec/acp/v1/schema.json` reaches, each with the `shape.Type` table that `codec.zig` walks.",
            "//!",
            "//! Written by `scripts/gen_acp_types.py` from the schema; do not edit by hand.",
            "",
            'const std = @import("std");',
            'const shape = @import("shape.zig");',
            'const jsonrpc_codec = @import("../jsonrpc_codec.zig");',
            "",
            "pub const RequestId = jsonrpc_codec.RequestId;",
            "",
        ]
        for name in sorted(model.aliases):
            zig, doc = model.aliases[name]
            if doc:
                lines.append(f"/// {doc}")
            lines.append(f"pub const {name} = {zig};")
        lines.append("")
        for node in sorted(model.top, key=lambda n: n.name):
            lines.extend(self.declaration(node))
            lines.append("")
        lines.append("/// Every message in the schema: a type with `x-method`, in schema order.")
        lines.append("pub const messages = [_]shape.Message{")
        for name in model.messages:
            body = model.defs[name]
            direction = next(d for d in ("request", "response", "notification") if name.lower().endswith(d))
            node = model.nodes[name]
            lines.append(
                f'    .{{ .name = "{name}", .method = "{body["x-method"]}", .side = .{body["x-side"]}, '
                f".direction = .{direction}, .type = &{const_prefix(node.name)}_type }},"
            )
        lines.append("};")
        lines.append("")
        for node in sorted(model.top, key=lambda n: n.name):
            self.node_tables(node)
        lines.extend(self.tables.values())
        return "\n".join(lines) + "\n"

    def declaration(self, node: object) -> list[str]:
        doc = [f"/// {node.doc}"] if getattr(node, "doc", "") else []
        short = node.name.split(".")[-1]
        if isinstance(node, Enum):
            members = ", ".join(self.member(value) for value in node.values)
            first = self.member(node.values[0])
            return doc + [f"pub const {short} = enum(u8) {{", f"    {members},", "", f"    pub const zero: {short} = .{first};", "};"]
        if isinstance(node, Obj):
            body = []
            for field in node.fields:
                zig_type, zero = self.field_type(field.node, field.optional)
                # Every `_meta` has the same description; `_meta` in the
                # schema says it once.
                if field.doc and field.json_name != "_meta":
                    body.append(f"    /// {field.doc}")
                body.append(f"    {ident(field.zig_name)}: {zig_type} = {zero},")
            if node.flatten is not None:
                body.append(f"    variant: {node.flatten.name} = .{{}},")
            body.append("")
            body.append(f"    pub const zero: {node.name} = .{{}};")
            body.append(f"    pub const table: *const shape.Type = &{const_prefix(node.name)}_type;")
            for inner in node.nested:
                body.append("")
                body.extend("    " + line if line else "" for line in self.declaration(inner))
            return doc + [f"pub const {short} = struct {{"] + body + ["};"]
        if isinstance(node, Choice):
            first = node.variants[0]
            members = [variant.name for variant in node.variants] + (["other"] if node.has_other else [])
            body = [
                f"    kind: Kind = .{first.name},",
                f"    value: Value = .{{ .{first.name} = {self.payload_zero(first.payload)} }},",
                "",
                f"    pub const Kind = enum(u8) {{ {', '.join(members)} }};",
                "    pub const Value = extern union {",
            ]
            for variant in node.variants:
                body.append(f"        {variant.name}: *const {self.payload_type(variant.payload)},")
            if node.has_other:
                body.append("        /// The members of an unknown variant, beside its object's own fields.")
                body.append("        other: *const std.json.Value,")
            body.append("    };")
            body.append(f"    pub const zero: {node.name} = .{{}};")
            body.append(f"    pub const table: *const shape.Type = &{const_prefix(node.name)}_type;")
            for inner in node.nested:
                body.append("")
                body.extend("    " + line if line else "" for line in self.declaration(inner))
            return doc + [f"pub const {short} = struct {{"] + body + ["};"]
        raise SchemaError(f"no declaration for {node!r}")

    def payload_type(self, payload: object) -> str:
        if payload is EMPTY:
            return "shape.Empty"
        if isinstance(payload, ListOf):
            return f"[]const {self.item_type_text(payload.item)}"
        return payload.name

    def payload_zero(self, payload: object) -> str:
        if payload is EMPTY:
            return "&shape.Empty.zero"
        if isinstance(payload, ListOf):
            key = self.item_key(payload.item)
            item = self.item_type_text(payload.item)
            return self.table(f"{key}_list_zero", f"const {key}_list_zero: []const {item} = &.{{}};")
        return f"&{payload.name}.zero"

    def payload_ref(self, payload: object) -> str:
        if payload is EMPTY:
            return "&shape.empty"
        return self.type_ref(payload, False)

    def node_tables(self, node: object) -> None:
        prefix = const_prefix(node.name)
        if isinstance(node, Enum):
            names = ", ".join(json.dumps(value) for value in node.values)
            self.table(f"{prefix}_names", f"const {prefix}_names = [_][]const u8{{ {names} }};")
            self.table(
                f"{prefix}_type",
                f"const {prefix}_type: shape.Type = .{{ .kind = .enumeration, .size = @sizeOf({node.name}), "
                f".alignment = @alignOf({node.name}), .zero = &{node.name}.zero, .names = &{prefix}_names }};",
            )
            return
        if isinstance(node, Obj):
            rows = []
            for field in node.fields:
                flags = "".join(
                    f", .{flag} = true"
                    for flag, on in (
                        ("required", field.required),
                        ("lenient", field.lenient),
                        ("skip_bad_items", field.skip_bad_items),
                        ("null_is_zero", field.null_is_zero),
                    )
                    if on
                )
                rows.append(
                    f'    .{{ .name = "{field.json_name}", .offset = @offsetOf({node.name}, "{field.zig_name}"), '
                    f".type = {self.type_ref(field.node, field.optional)}{flags} }},"
                )
            flatten = ""
            if node.flatten is not None:
                flatten = f" .flatten = .{{ .offset = @offsetOf({node.name}, \"variant\"), .choice = &{const_prefix(node.flatten.name)}_choice }},"
            fields = "&.{\n" + "\n".join(rows) + "\n}" if rows else "&.{}"
            self.table(f"{prefix}_object", f"const {prefix}_object: shape.Object = .{{ .fields = {fields},{flatten} }};")
            self.table(
                f"{prefix}_type",
                f"const {prefix}_type: shape.Type = .{{ .kind = .object, .size = @sizeOf({node.name}), "
                f".alignment = @alignOf({node.name}), .zero = &{node.name}.zero, .object = &{prefix}_object }};",
            )
            for inner in node.nested:
                self.node_tables(inner)
            return
        if isinstance(node, Choice):
            rows = []
            for variant in node.variants:
                tag = f'.tag = "{variant.tag}", ' if variant.tag is not None else ""
                rows.append(f"    .{{ {tag}.type = {self.payload_ref(variant.payload)} }},")
            discriminator = f' .discriminator = "{node.discriminator}",' if node.discriminator else ""
            other = " .has_other = true," if node.has_other else ""
            self.table(
                f"{prefix}_choice",
                f"const {prefix}_choice: shape.Choice = .{{{discriminator}{other} .variants = &.{{\n"
                + "\n".join(rows)
                + f'\n}}, .kind_offset = @offsetOf({node.name}, "kind"), .value_offset = @offsetOf({node.name}, "value") }};',
            )
            self.table(
                f"{prefix}_type",
                f"const {prefix}_type: shape.Type = .{{ .kind = .choice, .size = @sizeOf({node.name}), "
                f".alignment = @alignOf({node.name}), .zero = &{node.name}.zero, .choice = &{prefix}_choice }};",
            )
            for inner in node.nested:
                self.node_tables(inner)
            return
        raise SchemaError(f"no tables for {node!r}")


def write_samples(model: Model) -> str:
    lines: list[str] = []
    for name in model.messages:
        node = model.nodes[name]
        texts = [json.dumps(sample(node, 0, name, minimal=True), separators=(",", ":"))]
        for j in range(reachable_counts(node, set())):
            texts.append(json.dumps(sample(node, j, name), separators=(",", ":")))
        for text in dict.fromkeys(texts):
            lines.append(f"{name} {text}")
    return "\n".join(lines) + "\n"


def zig_fmt(text: str) -> str:
    try:
        done = child_process.run(["zig", "fmt", "--stdin"], timeout_s=ZIG_FMT_SECONDS, input=text, text=True)
    except (OSError, subprocess.TimeoutExpired) as error:
        raise SchemaError(f"zig fmt did not run: {error}") from None
    if done.returncode != 0:
        raise SchemaError(f"zig fmt refused the generated types:\n{done.stderr}")
    return done.stdout


def generate(root: pathlib.Path) -> dict[str, str]:
    schema = json.loads((root / SCHEMA).read_text())
    model = Model(schema)
    return {TYPES: zig_fmt(ZigWriter(model).write()), SAMPLES: write_samples(model)}


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--check", action="store_true", help="write nothing; exit 1 when a file differs")
    parser.add_argument("--root", type=pathlib.Path, default=REPO_ROOT, help="the checkout to read and write")
    args = parser.parse_args(argv)
    try:
        files = generate(args.root)
    except SchemaError as error:
        print(f"gen_acp_types: {display(str(error))}", file=sys.stderr)
        return 1
    stale = []
    for path, text in files.items():
        target = args.root / path
        current = target.read_text() if target.is_file() else None
        if current == text:
            continue
        stale.append(path)
        if not args.check:
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text(text)
    if args.check and stale:
        for path in stale:
            print(f"{display(path)}: differs from what {SCHEMA} gives; run python3 -m scripts.gen_acp_types", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
