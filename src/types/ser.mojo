"""High-throughput compile-time reflection TOML 1.1 serializer (`to_toml`, `write_toml`).

Credits:
- Direct-to-`String` unchecked buffer writing and compile-time pre-formatted
  key tokens inspired by Stephen Berry's Glaze
  (https://github.com/stephenberry/glaze, MIT).
- Speculative 16-byte SIMD copy-while-escaping with a 256-entry escape LUT
  inspired by ByteDance's sonic-rs (https://github.com/cloudwego/sonic-rs,
  Apache-2.0).
"""

from std.builtin._enum import __Union
from std.builtin._enum import EnumLike
from std.builtin.globals import global_constant
from std.builtin.rebind import downcast
from std.builtin.tuple import __TupleLike
from std.builtin.variadics import TypeList
from std.collections import Array, Dict, List, Optional, Set, Span
from std.collections.string.string_span import get_static_string
from std.memory import ImmPointer, Pointer
from std.utils import Variant
from ..result import Result
from ..tape.lexer import CC_BARE, _CC_TABLE, _first_match_16_nonzero
from .attr import (
    _effective_case_name,
    _effective_field_name,
    _field_is_flattened,
    _field_is_skipped,
    _field_skip_if_empty,
    _union_content,
    _union_tag,
)
from .json import _HEX_LOWER, _JsonBufWriter
from .reflection import (
    _DictKeyType,
    _DictValType,
    _IsFieldlessEnum,
    _IsValidTomlUnion,
    _VariantConstructible,
    _static_len,
)
from .tempo import (
    Date,
    DateTime,
    Time,
    _DIGIT_PAIRS,
    _format_date_buf,
    _format_datetime_buf,
    _format_time_buf,
)


# --- Low-level TOML string, key, and scalar writers ---


def _build_toml_esc_lut() -> Array[Byte, 256]:
    """256-entry TOML 1.1 escape LUT: 0 = plain, 1 = \\u00XX, else 2nd escape byte.
    """
    var lut = Array[Byte, 256](fill=0)
    for i in range(32):
        lut[i] = Byte(1)
    lut[0x7F] = Byte(1)
    lut[0x08] = Byte(ord("b"))
    lut[0x09] = Byte(ord("t"))
    lut[0x0A] = Byte(ord("n"))
    lut[0x0C] = Byte(ord("f"))
    lut[0x0D] = Byte(ord("r"))
    lut[ord('"')] = Byte(ord('"'))
    lut[ord("\\")] = Byte(ord("\\"))
    return lut^


comptime _TOML_ESC_LUT = _build_toml_esc_lut()


def _format_toml_key_str(name: StaticString) -> String:
    """Format a TOML key at compile time (bare if `[A-Za-z0-9_-]+`, else quoted).
    """
    var bytes = name.as_bytes()
    var n = len(bytes)
    var bare = n > 0
    for i in range(n):
        var b = bytes[i]
        var ok = (
            (b >= Byte(ord("a")) and b <= Byte(ord("z")))
            or (b >= Byte(ord("A")) and b <= Byte(ord("Z")))
            or (b >= Byte(ord("0")) and b <= Byte(ord("9")))
            or b == Byte(ord("_"))
            or b == Byte(ord("-"))
        )
        if not ok:
            bare = False
            break
    if bare:
        return String(name)
    var hex = _HEX_LOWER.unsafe_ptr()
    var out = String('"')
    for i in range(n):
        var b = bytes[i]
        if b == Byte(ord('"')):
            out += '\\"'
        elif b == Byte(ord("\\")):
            out += "\\\\"
        elif b == Byte(ord("\n")):
            out += "\\n"
        elif b == Byte(ord("\r")):
            out += "\\r"
        elif b == Byte(ord("\t")):
            out += "\\t"
        elif b == Byte(0x08):
            out += "\\b"
        elif b == Byte(0x0C):
            out += "\\f"
        elif b < Byte(0x20) or b == Byte(0x7F):
            var esc: Array[Byte, 6] = [
                Byte(ord("\\")),
                Byte(ord("u")),
                Byte(ord("0")),
                Byte(ord("0")),
                hex[unsafe_offset=Int(b >> 4)],
                hex[unsafe_offset=Int(b & 0x0F)],
            ]
            out += StringSpan(unsafe_from_utf8=Span(esc))
        else:
            var ch = b
            out += StringSpan(
                unsafe_from_utf8=Span(unsafe_ptr=Pointer(to=ch), length=1)
            )
    out += '"'
    return out^


def _toml_key_eq_static[name: StaticString]() -> StaticString:
    return get_static_string[_format_toml_key_str(name) + " = "]()


def _toml_key_empty_arr_static[name: StaticString]() -> StaticString:
    return get_static_string[_format_toml_key_str(name) + " = []\n"]()


@always_inline
def _put_toml_special_byte[W: Writer](b: Byte, mut bw: _JsonBufWriter[W, _]):
    """Write the TOML 1.1 escape sequence for `\"`, `\\`, `< 0x20`, or `0x7F`.
    """
    bw.ensure(6)
    var p = bw.dst_ptr().unsafe_offset(bw.pos)
    ref lut = global_constant[_TOML_ESC_LUT]()
    var esc = lut[Int(b)]
    if esc > 1:
        p[unsafe_offset=0] = Byte(ord("\\"))
        p[unsafe_offset=1] = esc
        bw.pos += 2
    else:
        var hex = _HEX_LOWER.unsafe_ptr()
        p[unsafe_offset=0] = Byte(ord("\\"))
        p[unsafe_offset=1] = Byte(ord("u"))
        p[unsafe_offset=2] = Byte(ord("0"))
        p[unsafe_offset=3] = Byte(ord("0"))
        p[unsafe_offset=4] = hex[unsafe_offset=Int(b >> 4)]
        p[unsafe_offset=5] = hex[unsafe_offset=Int(b & 0x0F)]
        bw.pos += 6


@always_inline
def _put_toml_quoted_chunk_unchecked[
    W: Writer
](
    ptr: ImmPointer[Byte, _],
    start: Int,
    end: Int,
    mut bw: _JsonBufWriter[W, _],
):
    """Speculative 16-byte SIMD copy-while-escaping into pre-ensured direct buffer.
    """
    var dst = bw.dst_ptr()
    var op = bw.pos
    var i = start
    ref lut = global_constant[_TOML_ESC_LUT]()
    var hex = _HEX_LOWER.unsafe_ptr()
    comptime W_SIMD = 16

    while i + W_SIMD <= end:
        var v = ptr.unsafe_load[width=W_SIMD](i)
        dst.unsafe_store[width=W_SIMD](op, v)
        var stop = (
            v.eq(Byte(ord('"')))
            | v.eq(Byte(ord("\\")))
            | v.lt(Byte(0x20))
            | v.eq(Byte(0x7F))
        )
        if not any(stop):
            i += W_SIMD
            op += W_SIMD
            continue
        var idx = _first_match_16_nonzero(stop)
        i += idx
        op += idx
        var b = ptr[unsafe_offset=i]
        var esc = lut[Int(b)]
        if esc > 1:
            dst[unsafe_offset=op] = Byte(ord("\\"))
            dst[unsafe_offset=op + 1] = esc
            op += 2
        else:
            dst[unsafe_offset=op] = Byte(ord("\\"))
            dst[unsafe_offset=op + 1] = Byte(ord("u"))
            dst[unsafe_offset=op + 2] = Byte(ord("0"))
            dst[unsafe_offset=op + 3] = Byte(ord("0"))
            dst[unsafe_offset=op + 4] = hex[unsafe_offset=Int(b >> 4)]
            dst[unsafe_offset=op + 5] = hex[unsafe_offset=Int(b & 0x0F)]
            op += 6
        i += 1

    while i < end:
        var b = ptr[unsafe_offset=i]
        var esc = lut[Int(b)]
        if esc == 0:
            dst[unsafe_offset=op] = b
            op += 1
        elif esc > 1:
            dst[unsafe_offset=op] = Byte(ord("\\"))
            dst[unsafe_offset=op + 1] = esc
            op += 2
        else:
            dst[unsafe_offset=op] = Byte(ord("\\"))
            dst[unsafe_offset=op + 1] = Byte(ord("u"))
            dst[unsafe_offset=op + 2] = Byte(ord("0"))
            dst[unsafe_offset=op + 3] = Byte(ord("0"))
            dst[unsafe_offset=op + 4] = hex[unsafe_offset=Int(b >> 4)]
            dst[unsafe_offset=op + 5] = hex[unsafe_offset=Int(b & 0x0F)]
            op += 6
        i += 1

    bw.pos = op


@always_inline
def _put_toml_quoted_bytes[
    W: Writer
](bytes: Span[Byte, _], mut bw: _JsonBufWriter[W, _]):
    """Write `"..."` with speculative 16-byte SIMD TOML 1.1 basic string escaping.
    """
    var n = len(bytes)
    var ptr = bytes.unsafe_ptr()

    comptime if W == String:
        if n <= 2048:
            bw.ensure(n * 6 + 18)
            bw.sptr[unsafe_offset=bw.pos] = Byte(ord('"'))
            bw.pos += 1
            _put_toml_quoted_chunk_unchecked(ptr, 0, n, bw)
            bw.sptr[unsafe_offset=bw.pos] = Byte(ord('"'))
            bw.pos += 1
            return
        bw.put_byte(Byte(ord('"')))
        var off = 0
        while off < n:
            var end = min(n, off + 2048)
            bw.ensure((end - off) * 6 + 16)
            _put_toml_quoted_chunk_unchecked(ptr, off, end, bw)
            off = end
        bw.put_byte(Byte(ord('"')))
        return

    bw.put_byte(Byte(ord('"')))
    var i = 0
    comptime W_SIMD = 16
    while i < n:
        var chunk_start = i
        while i + W_SIMD <= n:
            var v = ptr.unsafe_load[width=W_SIMD](i)
            var stop = (
                v.eq(Byte(ord('"')))
                | v.eq(Byte(ord("\\")))
                | v.lt(0x20)
                | v.eq(0x7F)
            )
            if not any(stop):
                i += W_SIMD
                continue
            i += _first_match_16_nonzero(stop)
            break
        if i + W_SIMD > n:
            while i < n:
                var b = ptr[unsafe_offset=i]
                if (
                    b == Byte(ord('"'))
                    or b == Byte(ord("\\"))
                    or b < 0x20
                    or b == 0x7F
                ):
                    break
                i += 1
        if i > chunk_start:
            bw.put_bytes(ptr.unsafe_offset(chunk_start), i - chunk_start)
        if i >= n:
            break
        _put_toml_special_byte(ptr[unsafe_offset=i], bw)
        i += 1

    bw.put_byte(Byte(ord('"')))


@always_inline
def _is_bare_toml_key(bytes: Span[Byte, _]) -> Bool:
    var n = len(bytes)
    if n == 0:
        return False
    var cc_ptr = _CC_TABLE.unsafe_ptr()
    var ptr = bytes.unsafe_ptr()
    for i in range(n):
        if (cc_ptr[unsafe_offset=Int(ptr[unsafe_offset=i])] & CC_BARE) == 0:
            return False
    return True


@always_inline
def _put_toml_key[W: Writer](key: StringSpan, mut bw: _JsonBufWriter[W, _]):
    """Write `key` as a bare TOML key if `[A-Za-z0-9_-]+`, otherwise quoted."""
    var kb = key.as_bytes()
    if _is_bare_toml_key(kb):
        bw.put_bytes(kb.unsafe_ptr(), len(kb))
    else:
        _put_toml_quoted_bytes(kb, bw)


def _put_section_header[
    W: Writer
](
    path: List[String],
    leaf: StringSpan,
    is_aot: Bool,
    mut bw: _JsonBufWriter[W, _],
    mut need_blank_line: Bool,
):
    if need_blank_line:
        bw.put_byte(Byte(ord("\n")))
    need_blank_line = True
    if is_aot:
        bw.put_lit["[["]()
    else:
        bw.put_byte(Byte(ord("[")))
    for i in range(len(path)):
        if i > 0:
            bw.put_byte(Byte(ord(".")))
        _put_toml_key(StringSpan(path[i]), bw)
    if len(path) > 0:
        bw.put_byte(Byte(ord(".")))
    _put_toml_key(leaf, bw)
    if is_aot:
        bw.put_lit["]]\n"]()
    else:
        bw.put_lit["]\n"]()


@always_inline
def _put_toml_float[W: Writer](val: Float64, mut bw: _JsonBufWriter[W, _]):
    bw.put_float(val)


# --- Compile-time type classification for TOML layout ---


def _is_scalar_or_inline_type[T: AnyType]() -> Bool:
    """Return True if `T` serializes inline (`key = val`) rather than as a `[section]`.
    """
    comptime Tr = reflect[T]
    comptime if (
        T == String
        or T == StaticString
        or Tr.base_name() == "StringSpan"
        or T == Int
        or T == Int64
        or T == Int32
        or T == Int16
        or T == Int8
        or T == UInt
        or T == UInt64
        or T == UInt32
        or T == UInt16
        or T == UInt8
        or T == Float64
        or T == Float32
        or T == Bool
        or T == Date
        or T == Time
        or T == DateTime
        or _IsFieldlessEnum[T]
        or conforms_to(T, __Union)
        or conforms_to(T, _VariantConstructible)
        or conforms_to(T, __TupleLike)
        or Tr.base_name() == "Array"
        or Tr.base_name() == "Set"
    ):
        return True
    elif Tr.base_name() == "Optional":
        comptime assert conforms_to(T, Iterable)
        comptime Inner = T.IteratorType[origin_of()].Element
        return _is_scalar_or_inline_type[Inner]()
    elif Tr.base_name() == "List":
        comptime assert conforms_to(T, Iterable)
        comptime Elem = T.IteratorType[origin_of()].Element
        return not _is_table_section_type[Elem]()
    return False


def _is_table_section_type[T: AnyType]() -> Bool:
    """Return True if `T` is a struct table or `Dict` emitted as `[section]` / `[[aot]]`.
    """
    comptime Tr = reflect[T]
    comptime if Tr.base_name() == "Dict":
        return True
    comptime if _is_scalar_or_inline_type[T]():
        return False
    comptime if Tr.base_name() == "Optional" or Tr.base_name() == "List":
        return False
    return Tr.is_struct()


def _is_empty_for_skip[T: AnyType](val: T) -> Bool:
    comptime Tr = reflect[T]
    comptime if Tr.base_name() == "Optional":
        comptime assert conforms_to(T, Boolable)
        return not Bool(val)
    elif (
        T == String
        or T == StaticString
        or Tr.base_name() == "StringSpan"
        or Tr.base_name() == "List"
        or Tr.base_name() == "Dict"
        or Tr.base_name() == "Set"
    ):
        comptime if T == String:
            return rebind[String](val).byte_length() == 0
        elif T == StaticString:
            return rebind[StaticString](val).byte_length() == 0
        elif Tr.base_name() == "StringSpan":
            comptime assert conforms_to(T, Writable)
            var counter = _ByteCounter()
            val.write_to(counter)
            return counter.n == 0
        else:
            comptime assert conforms_to(T, Sized)
            return len(val) == 0
    return False


struct _ByteCounter(Writer):
    var n: Int

    def __init__(out self):
        self.n = 0

    def write_string(mut self, s: StringSpan):
        self.n += s.byte_length()


# --- Inline value writer (`val` on RHS of `=` or inside `[...]`, `{ ... }`) ---


def _write_inline_struct_fields[
    T: AnyType, W: Writer
](val: T, mut bw: _JsonBufWriter[W, _], mut first: Bool,) raises:
    comptime r = reflect[T]
    comptime types = r.field_types()
    comptime count = r.field_count()

    comptime for fi in range(count):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = types[fi]
            ref fval = r.field_ref[fi](val)
            comptime if _field_skip_if_empty[T, fi]():
                if _is_empty_for_skip(fval):
                    continue
            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() == "Dict":
                    _write_inline_dict_entries(fval, bw, first)
                else:
                    _write_inline_struct_fields(fval, bw, first)
            elif reflect[FT].base_name() == "Optional":
                _write_optional_inline_kv[_effective_field_name[T, fi]()](
                    fval, bw, first
                )
            else:
                if not first:
                    bw.put_lit[", "]()
                first = False
                comptime KEY = _effective_field_name[T, fi]()
                bw.put_lit[_toml_key_eq_static[KEY]()]()
                _write_inline_value(fval, bw)


def _write_optional_inline_kv[
    key: StaticString, OptT: AnyType, W: Writer
](opt_val: OptT, mut bw: _JsonBufWriter[W, _], mut first: Bool,) raises:
    comptime assert conforms_to(OptT, Boolable & EnumLike)
    if not Bool(opt_val):
        return
    if not first:
        bw.put_lit[", "]()
    first = False
    bw.put_lit[_toml_key_eq_static[key]()]()
    ref payload_tup = opt_val._unsafe_get_enum_payload[1]()
    comptime assert conforms_to(type_of(payload_tup), __TupleLike)
    _write_inline_value(payload_tup[0], bw)


def _format_dict_key_to_string[K: AnyType](k: K) raises -> String:
    comptime if K == String:
        return rebind[String](k).copy()
    elif K == StaticString:
        return String(rebind[StaticString](k))
    elif reflect[K].base_name() == "StringSpan":
        comptime assert conforms_to(K, Writable)
        return String(k)
    elif _IsFieldlessEnum[K]:
        comptime E = downcast[K, EnumLike]
        var disc = rebind[E](k)._get_enum_discriminant()
        comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
        comptime for ci in range(cases.length):
            if disc == ci:
                comptime CNAME = _effective_case_name[E, ci]()
                return String(materialize[CNAME]())
        raise Error("Invalid enum discriminant in Dict key.")
    else:
        raise Error(
            t"Unsupported Dict key type {reflect[K].name()} for TOML"
            t" serialization."
        )


def _write_inline_dict_entries[
    DictT: AnyType, W: Writer
](d: DictT, mut bw: _JsonBufWriter[W, _], mut first: Bool,) raises:
    comptime assert conforms_to(DictT, Iterable)
    comptime K = _DictKeyType[DictT]
    comptime VT = _DictValType[DictT]
    comptime assert conforms_to(K, KeyElement & Deinitable)
    comptime assert conforms_to(VT, Movable & Deinitable)
    ref typed_d = rebind[Dict[K, VT]](d)
    for entry in typed_d.items():
        ref k = entry.key
        ref v = entry.value
        comptime if reflect[VT].base_name() == "Optional":
            comptime assert conforms_to(VT, Boolable & EnumLike)
            if not Bool(v):
                continue
            var ks = _format_dict_key_to_string(k)
            if not first:
                bw.put_lit[", "]()
            first = False
            _put_toml_key(StringSpan(ks), bw)
            bw.put_lit[" = "]()
            ref pt = v._unsafe_get_enum_payload[1]()
            comptime assert conforms_to(type_of(pt), __TupleLike)
            _write_inline_value(pt[0], bw)
        else:
            var ks = _format_dict_key_to_string(k)
            if not first:
                bw.put_lit[", "]()
            first = False
            _put_toml_key(StringSpan(ks), bw)
            bw.put_lit[" = "]()
            _write_inline_value(v, bw)


def _write_inline_union[
    E: __Union, W: Writer
](val: E, mut bw: _JsonBufWriter[W, _]) raises:
    comptime assert _IsValidTomlUnion[E], "Invalid union type for TOML."
    comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
    comptime tag_opt = _union_tag[E]()
    comptime content_opt = _union_content[E]()
    var disc = val._get_enum_discriminant()

    comptime for i in range(cases.length):
        if disc == i:
            comptime CaseTuple = cases[i]
            comptime assert conforms_to(CaseTuple, __TupleLike)
            comptime elts = TypeList[Trait=AnyType, CaseTuple.__element_types]()
            comptime CNAME = _effective_case_name[E, i]()
            var cname_s: StaticString = materialize[CNAME]()
            ref ptup = val.__get_enum_storage().payload_ptr[i]()[]

            comptime if case .some(tag_key) = tag_opt:
                var tag_s: StaticString = materialize[tag_key]()
                comptime if case .some(content_key) = content_opt:
                    # Adjacently tagged: `{ type = "case", value = ... }`
                    bw.put_lit["{ "]()
                    _put_toml_key(StringSpan(tag_s), bw)
                    bw.put_lit[" = "]()
                    _put_toml_quoted_bytes(cname_s.as_bytes(), bw)
                    comptime if elts.length == 1:
                        bw.put_lit[", "]()
                        var cont_s: StaticString = materialize[content_key]()
                        _put_toml_key(StringSpan(cont_s), bw)
                        bw.put_lit[" = "]()
                        _write_inline_value(ptup[0], bw)
                    elif elts.length > 1:
                        bw.put_lit[", "]()
                        var cont_s: StaticString = materialize[content_key]()
                        _put_toml_key(StringSpan(cont_s), bw)
                        bw.put_lit[" = "]()
                        _write_inline_value(ptup, bw)
                    bw.put_lit[" }"]()
                else:
                    # Internally tagged: `{ type = "case", ...fields }`
                    bw.put_lit["{ "]()
                    _put_toml_key(StringSpan(tag_s), bw)
                    bw.put_lit[" = "]()
                    _put_toml_quoted_bytes(cname_s.as_bytes(), bw)
                    var first = False
                    comptime if elts.length == 1:
                        comptime P0 = elts[0]
                        comptime assert (
                            reflect[P0].is_struct()
                            and not _is_scalar_or_inline_type[P0]()
                        ), (
                            "Internally tagged union case payload must be a"
                            " struct or empty; add toml_attr.content(...) for"
                            " scalar/tuple payloads."
                        )
                        _write_inline_struct_fields(ptup[0], bw, first)
                    elif elts.length > 1:
                        comptime assert False, (
                            "Internally tagged union cannot have multi-element"
                            " tuple payloads without toml_attr.content(...)."
                        )
                    bw.put_lit[" }"]()
            else:
                # Default union representation:
                # 0 payloads -> `"case"`
                # 1 payload  -> direct untagged value
                # >=2 payloads -> tuple array `[e0, e1, ...]`
                comptime if elts.length == 0:
                    _put_toml_quoted_bytes(cname_s.as_bytes(), bw)
                elif elts.length == 1:
                    _write_inline_value(ptup[0], bw)
                else:
                    _write_inline_value(ptup, bw)
            return

    raise Error("Invalid union discriminant during TOML serialization.")


def _write_inline_one_of[
    V: _VariantConstructible, W: Writer
](val: V, mut bw: _JsonBufWriter[W, _]) raises:
    comptime r = reflect[V]
    comptime assert r.field_count() == 1
    ref inner_var = r.field_ref[0](val)
    comptime ts = TypeList[Trait=AnyType, V._variant_types]()
    comptime VarT = Variant[*ts]
    ref v_typed = rebind[VarT](inner_var)
    comptime for i in range(ts.length):
        comptime ArmT = ts[i]
        if v_typed.isa[ArmT]():
            _write_inline_value(v_typed[ArmT], bw)
            return
    raise Error("Active OneOf variant arm not found.")


def _write_inline_value[
    T: AnyType, W: Writer
](val: T, mut bw: _JsonBufWriter[W, _]) raises:
    comptime Tr = reflect[T]

    comptime if T == String:
        _put_toml_quoted_bytes(rebind[String](val).as_bytes(), bw)
    elif T == StaticString:
        _put_toml_quoted_bytes(rebind[StaticString](val).as_bytes(), bw)
    elif Tr.base_name() == "StringSpan":
        comptime assert conforms_to(T, Writable)
        var s = String(val)
        _put_toml_quoted_bytes(s.as_bytes(), bw)
    elif T == Int:
        bw.put_int(rebind[Int](val))
    elif T == Int64:
        bw.put_int(Int(rebind[Int64](val)))
    elif T == Int32:
        bw.put_int(Int(rebind[Int32](val)))
    elif T == Int16:
        bw.put_int(Int(rebind[Int16](val)))
    elif T == Int8:
        bw.put_int(Int(rebind[Int8](val)))
    elif T == UInt:
        var u = UInt64(rebind[UInt](val))
        if u > 9223372036854775807:
            raise Error("UInt value exceeds TOML signed 64-bit integer range.")
        bw.put_int(Int(u))
    elif T == UInt64:
        var u = rebind[UInt64](val)
        if u > 9223372036854775807:
            raise Error(
                "UInt64 value exceeds TOML signed 64-bit integer range."
            )
        bw.put_int(Int(u))
    elif T == UInt32:
        bw.put_int(Int(rebind[UInt32](val)))
    elif T == UInt16:
        bw.put_int(Int(rebind[UInt16](val)))
    elif T == UInt8:
        bw.put_int(Int(rebind[UInt8](val)))
    elif T == Float64:
        bw.put_float(rebind[Float64](val))
    elif T == Float32:
        bw.put_float(Float64(rebind[Float32](val)))
    elif T == Bool:
        bw.put_bool(rebind[Bool](val))
    elif T == Date:
        bw.ensure(10)
        bw.pos = _format_date_buf(rebind[Date](val), bw.dst_ptr(), bw.pos)
    elif T == Time:
        bw.ensure(24)
        bw.pos = _format_time_buf(rebind[Time](val), bw.dst_ptr(), bw.pos)
    elif T == DateTime:
        bw.ensure(40)
        bw.pos = _format_datetime_buf(
            rebind[DateTime](val), bw.dst_ptr(), bw.pos
        )
    elif _IsFieldlessEnum[T]:
        comptime E = downcast[T, EnumLike]
        var disc = rebind[E](val)._get_enum_discriminant()
        comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
        comptime for i in range(cases.length):
            if disc == i:
                comptime CNAME = _effective_case_name[E, i]()
                var cs: StaticString = materialize[CNAME]()
                _put_toml_quoted_bytes(cs.as_bytes(), bw)
                return
        raise Error("Invalid enum discriminant during TOML serialization.")
    elif conforms_to(T, _VariantConstructible):
        _write_inline_one_of(val, bw)
    elif conforms_to(T, __Union):
        _write_inline_union(val, bw)
    elif conforms_to(T, __TupleLike):
        comptime Tup = downcast[T, __TupleLike]
        comptime elts = TypeList[Trait=AnyType, Tup.__element_types]()
        ref t_val = rebind[Tup](val)
        bw.put_byte(Byte(ord("[")))
        comptime for i in range(elts.length):
            comptime if i > 0:
                bw.put_lit[", "]()
            _write_inline_value(t_val[i], bw)
        bw.put_byte(Byte(ord("]")))
    elif Tr.base_name() == "Array":
        comptime assert conforms_to(T, Iterable & Movable & Deinitable)
        comptime Elem = T.IteratorType[origin_of()].Element
        comptime N = _static_len[T]()
        var ptr = Pointer(to=val).unsafe_bitcast[Elem]()
        bw.put_byte(Byte(ord("[")))
        for i in range(N):
            if i > 0:
                bw.put_lit[", "]()
            _write_inline_value(ptr[unsafe_offset=i], bw)
        bw.put_byte(Byte(ord("]")))
    elif Tr.base_name() == "List" or Tr.base_name() == "Set":
        comptime assert conforms_to(T, Iterable)
        bw.put_byte(Byte(ord("[")))
        var first = True
        for item in val:
            comptime assert conforms_to(type_of(item), Deinitable)
            if not first:
                bw.put_lit[", "]()
            first = False
            _write_inline_value(item, bw)
        bw.put_byte(Byte(ord("]")))
    elif Tr.base_name() == "Optional":
        comptime assert conforms_to(T, Boolable & EnumLike)
        if not Bool(val):
            raise Error(
                "Cannot serialize None Optional inside a TOML array or bare"
                " value (TOML has no null literal)."
            )
        ref pt = val._unsafe_get_enum_payload[1]()
        comptime assert conforms_to(type_of(pt), __TupleLike)
        _write_inline_value(pt[0], bw)
    elif Tr.base_name() == "Dict":
        bw.put_byte(Byte(ord("{")))
        var first = True
        _write_inline_dict_entries(val, bw, first)
        if not first:
            bw.put_byte(Byte(ord(" ")))
        bw.put_byte(Byte(ord("}")))
    elif Tr.is_struct():
        bw.put_byte(Byte(ord("{")))
        var first = True
        var start_pos = bw.pos
        _write_inline_struct_fields(val, bw, first)
        if not first:
            # Pad `{ k = v }` cleanly; insert leading space? Keep compact `{k = v}` or `{ k = v }`
            _ = start_pos
        bw.put_byte(Byte(ord("}")))
    else:
        raise Error(t"Unsupported type {Tr.name()} for TOML serialization.")


# --- Multi-line two-pass section writer (`[table]` & `[[array_of_tables]]`) ---


def _write_kv_line_static[
    key: StaticString, ValT: AnyType, W: Writer
](val: ValT, mut bw: _JsonBufWriter[W, _]) raises:
    bw.put_lit[_toml_key_eq_static[key]()]()
    _write_inline_value(val, bw)
    bw.put_byte(Byte(ord("\n")))


def _write_kv_line[
    ValT: AnyType, W: Writer
](key: StringSpan, val: ValT, mut bw: _JsonBufWriter[W, _]) raises:
    _put_toml_key(key, bw)
    bw.put_lit[" = "]()
    _write_inline_value(val, bw)
    bw.put_byte(Byte(ord("\n")))


def _emit_struct_pass1[
    T: AnyType, W: Writer
](
    val: T,
    mut bw: _JsonBufWriter[W, _],
    mut emitted_header: Bool,
    is_root: Bool,
    path: List[String],
    leaf: Optional[String],
    mut need_blank_line: Bool,
) raises:
    """Pass 1: emit inline scalar/array key-value lines before any `[subtable]` sections.
    """
    comptime r = reflect[T]
    comptime types = r.field_types()
    comptime count = r.field_count()

    comptime for fi in range(count):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = types[fi]
            ref fval = r.field_ref[fi](val)
            comptime if _field_skip_if_empty[T, fi]():
                if _is_empty_for_skip(fval):
                    continue

            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() == "Dict":
                    _emit_dict_pass1(
                        fval,
                        bw,
                        emitted_header,
                        is_root,
                        path,
                        leaf,
                        need_blank_line,
                    )
                else:
                    _emit_struct_pass1(
                        fval,
                        bw,
                        emitted_header,
                        is_root,
                        path,
                        leaf,
                        need_blank_line,
                    )
            else:
                comptime KEY = _effective_field_name[T, fi]()

                comptime if reflect[FT].base_name() == "Optional":
                    comptime assert conforms_to(
                        FT, Boolable & EnumLike & Iterable
                    )
                    comptime Inner = FT.IteratorType[origin_of()].Element
                    if Bool(fval):
                        ref pt = fval._unsafe_get_enum_payload[1]()
                        comptime assert conforms_to(type_of(pt), __TupleLike)
                        comptime if _is_scalar_or_inline_type[Inner]():
                            _ensure_table_header(
                                is_root,
                                emitted_header,
                                path,
                                leaf,
                                bw,
                                need_blank_line,
                            )
                            _write_kv_line_static[KEY](pt[0], bw)
                        elif reflect[Inner].base_name() == "List":
                            comptime assert conforms_to(type_of(pt[0]), Sized)
                            if len(pt[0]) == 0:
                                _ensure_table_header(
                                    is_root,
                                    emitted_header,
                                    path,
                                    leaf,
                                    bw,
                                    need_blank_line,
                                )
                                bw.put_lit[_toml_key_empty_arr_static[KEY]()]()
                elif _is_scalar_or_inline_type[FT]():
                    _ensure_table_header(
                        is_root,
                        emitted_header,
                        path,
                        leaf,
                        bw,
                        need_blank_line,
                    )
                    _write_kv_line_static[KEY](fval, bw)
                elif reflect[FT].base_name() == "List":
                    # `List[TableStruct | Dict]`: empty list must be emitted inline as `key = []`!
                    comptime assert conforms_to(FT, Sized)
                    if len(fval) == 0:
                        _ensure_table_header(
                            is_root,
                            emitted_header,
                            path,
                            leaf,
                            bw,
                            need_blank_line,
                        )
                        bw.put_lit[_toml_key_empty_arr_static[KEY]()]()


@always_inline
def _ensure_table_header[
    W: Writer
](
    is_root: Bool,
    mut emitted_header: Bool,
    path: List[String],
    leaf: Optional[String],
    mut bw: _JsonBufWriter[W, _],
    mut need_blank_line: Bool,
):
    if not is_root and not emitted_header:
        emitted_header = True
        if case .some(lf) = leaf:
            _put_section_header(
                path, StringSpan(lf), False, bw, need_blank_line
            )


def _emit_dict_pass1[
    DictT: AnyType, W: Writer
](
    d: DictT,
    mut bw: _JsonBufWriter[W, _],
    mut emitted_header: Bool,
    is_root: Bool,
    path: List[String],
    leaf: Optional[String],
    mut need_blank_line: Bool,
) raises:
    comptime assert conforms_to(DictT, Iterable)
    comptime K = _DictKeyType[DictT]
    comptime VT = _DictValType[DictT]
    comptime assert conforms_to(K, KeyElement & Deinitable)
    comptime assert conforms_to(VT, Movable & Deinitable)
    ref typed_d = rebind[Dict[K, VT]](d)
    for entry in typed_d.items():
        ref k = entry.key
        ref v = entry.value

        comptime if reflect[VT].base_name() == "Optional":
            comptime assert conforms_to(VT, Boolable & EnumLike & Iterable)
            comptime Inner = VT.IteratorType[origin_of()].Element
            if Bool(v):
                ref pt = v._unsafe_get_enum_payload[1]()
                comptime assert conforms_to(type_of(pt), __TupleLike)
                comptime if _is_scalar_or_inline_type[Inner]():
                    _ensure_table_header(
                        is_root, emitted_header, path, leaf, bw, need_blank_line
                    )
                    var ks = _format_dict_key_to_string(k)
                    _write_kv_line(StringSpan(ks), pt[0], bw)
                elif reflect[Inner].base_name() == "List":
                    comptime assert conforms_to(type_of(pt[0]), Sized)
                    if len(pt[0]) == 0:
                        _ensure_table_header(
                            is_root,
                            emitted_header,
                            path,
                            leaf,
                            bw,
                            need_blank_line,
                        )
                        var ks = _format_dict_key_to_string(k)
                        _put_toml_key(StringSpan(ks), bw)
                        bw.put_lit[" = []\n"]()
        elif _is_scalar_or_inline_type[VT]():
            _ensure_table_header(
                is_root, emitted_header, path, leaf, bw, need_blank_line
            )
            var ks = _format_dict_key_to_string(k)
            _write_kv_line(StringSpan(ks), v, bw)
        elif reflect[VT].base_name() == "List":
            comptime assert conforms_to(VT, Sized)
            if len(v) == 0:
                _ensure_table_header(
                    is_root, emitted_header, path, leaf, bw, need_blank_line
                )
                var ks = _format_dict_key_to_string(k)
                _put_toml_key(StringSpan(ks), bw)
                bw.put_lit[" = []\n"]()


def _emit_subtable_or_aot_field[
    FT: AnyType, W: Writer
](
    fval: FT,
    child_path: List[String],
    field_key: String,
    mut bw: _JsonBufWriter[W, _],
    mut emitted_any_sub: Bool,
    mut need_blank_line: Bool,
) raises:
    comptime if _is_table_section_type[FT]():
        emitted_any_sub = True
        _write_table_section(
            fval,
            False,
            child_path,
            Optional(field_key.copy()),
            bw,
            need_blank_line,
        )
    elif reflect[FT].base_name() == "List" and not _is_scalar_or_inline_type[
        FT
    ]():
        comptime assert conforms_to(FT, Iterable & Sized)
        if len(fval) > 0:
            emitted_any_sub = True
            var next_path = child_path.copy()
            next_path.append(field_key.copy())
            for elem in fval:
                comptime assert conforms_to(type_of(elem), Deinitable)
                _put_section_header(
                    child_path, StringSpan(field_key), True, bw, need_blank_line
                )
                _write_aot_element_body(elem, next_path, bw, need_blank_line)


def _emit_struct_pass2[
    T: AnyType, W: Writer
](
    val: T,
    child_path: List[String],
    mut bw: _JsonBufWriter[W, _],
    mut emitted_any_sub: Bool,
    mut need_blank_line: Bool,
) raises:
    """Pass 2: emit `[subtable]` and non-empty `[[array_of_tables]]` sections.
    """
    comptime r = reflect[T]
    comptime types = r.field_types()
    comptime count = r.field_count()

    comptime for fi in range(count):
        comptime if not _field_is_skipped[T, fi]():
            comptime FT = types[fi]
            ref fval = r.field_ref[fi](val)
            comptime if _field_skip_if_empty[T, fi]():
                if _is_empty_for_skip(fval):
                    continue

            comptime if _field_is_flattened[T, fi]():
                comptime if reflect[FT].base_name() == "Dict":
                    _emit_dict_pass2(
                        fval,
                        child_path,
                        bw,
                        emitted_any_sub,
                        need_blank_line,
                    )
                else:
                    _emit_struct_pass2(
                        fval,
                        child_path,
                        bw,
                        emitted_any_sub,
                        need_blank_line,
                    )
            else:
                comptime KEY = _effective_field_name[T, fi]()
                var key_str = String(materialize[KEY]())

                comptime if reflect[FT].base_name() == "Optional":
                    comptime assert conforms_to(
                        FT, Boolable & EnumLike & Iterable
                    )
                    comptime Inner = FT.IteratorType[origin_of()].Element
                    if Bool(fval):
                        ref pt = fval._unsafe_get_enum_payload[1]()
                        comptime assert conforms_to(type_of(pt), __TupleLike)
                        _emit_subtable_or_aot_field(
                            pt[0],
                            child_path,
                            key_str,
                            bw,
                            emitted_any_sub,
                            need_blank_line,
                        )
                else:
                    _emit_subtable_or_aot_field(
                        fval,
                        child_path,
                        key_str,
                        bw,
                        emitted_any_sub,
                        need_blank_line,
                    )


def _emit_dict_pass2[
    DictT: AnyType, W: Writer
](
    d: DictT,
    child_path: List[String],
    mut bw: _JsonBufWriter[W, _],
    mut emitted_any_sub: Bool,
    mut need_blank_line: Bool,
) raises:
    comptime assert conforms_to(DictT, Iterable)
    comptime K = _DictKeyType[DictT]
    comptime VT = _DictValType[DictT]
    comptime assert conforms_to(K, KeyElement & Deinitable)
    comptime assert conforms_to(VT, Movable & Deinitable)
    ref typed_d = rebind[Dict[K, VT]](d)
    for entry in typed_d.items():
        ref k = entry.key
        ref v = entry.value

        comptime if reflect[VT].base_name() == "Optional":
            comptime assert conforms_to(VT, Boolable & EnumLike)
            if Bool(v):
                ref pt = v._unsafe_get_enum_payload[1]()
                comptime assert conforms_to(type_of(pt), __TupleLike)
                var ks = _format_dict_key_to_string(k)
                _emit_subtable_or_aot_field(
                    pt[0],
                    child_path,
                    ks,
                    bw,
                    emitted_any_sub,
                    need_blank_line,
                )
        elif not _is_scalar_or_inline_type[VT]():
            var ks = _format_dict_key_to_string(k)
            _emit_subtable_or_aot_field(
                v,
                child_path,
                ks,
                bw,
                emitted_any_sub,
                need_blank_line,
            )


def _write_aot_element_body[
    ElemT: AnyType, W: Writer
](
    elem: ElemT,
    elem_path: List[String],
    mut bw: _JsonBufWriter[W, _],
    mut need_blank_line: Bool,
) raises:
    var emitted_header = True
    var no_leaf = Optional[String](None)
    comptime if reflect[ElemT].base_name() == "Dict":
        _emit_dict_pass1(
            elem, bw, emitted_header, True, elem_path, no_leaf, need_blank_line
        )
        if bw.has_written():
            need_blank_line = True
        var any_sub = False
        _emit_dict_pass2(elem, elem_path, bw, any_sub, need_blank_line)
    else:
        _emit_struct_pass1(
            elem, bw, emitted_header, True, elem_path, no_leaf, need_blank_line
        )
        if bw.has_written():
            need_blank_line = True
        var any_sub = False
        _emit_struct_pass2(elem, elem_path, bw, any_sub, need_blank_line)


def _write_table_section[
    T: AnyType, W: Writer
](
    val: T,
    is_root: Bool,
    parent_path: List[String],
    leaf: Optional[String],
    mut bw: _JsonBufWriter[W, _],
    mut need_blank_line: Bool,
) raises:
    var emitted_header = False
    comptime if reflect[T].base_name() == "Dict":
        _emit_dict_pass1(
            val,
            bw,
            emitted_header,
            is_root,
            parent_path,
            leaf,
            need_blank_line,
        )
    else:
        _emit_struct_pass1(
            val,
            bw,
            emitted_header,
            is_root,
            parent_path,
            leaf,
            need_blank_line,
        )

    if is_root and bw.has_written():
        need_blank_line = True

    var child_path = parent_path.copy()
    if case .some(lf) = leaf:
        child_path.append(lf.copy())

    var emitted_any_sub = False
    comptime if reflect[T].base_name() == "Dict":
        _emit_dict_pass2(val, child_path, bw, emitted_any_sub, need_blank_line)
    else:
        _emit_struct_pass2(
            val, child_path, bw, emitted_any_sub, need_blank_line
        )

    # An empty nested struct or empty Dict `{}` must still emit `[section]` so it exists!
    if not is_root and not emitted_header and not emitted_any_sub:
        if case .some(lf) = leaf:
            _put_section_header(
                parent_path, StringSpan(lf), False, bw, need_blank_line
            )


def _write_root_union[
    E: __Union, W: Writer
](val: E, mut bw: _JsonBufWriter[W, _]) raises:
    comptime assert _IsValidTomlUnion[E], "Invalid union type for TOML."
    comptime cases = TypeList[Trait=AnyType, E._enum_case_types]()
    comptime tag_opt = _union_tag[E]()
    comptime content_opt = _union_content[E]()
    var disc = val._get_enum_discriminant()
    var root_path = List[String]()
    var need_blank = False

    comptime for i in range(cases.length):
        if disc == i:
            comptime CaseTuple = cases[i]
            comptime assert conforms_to(CaseTuple, __TupleLike)
            comptime elts = TypeList[Trait=AnyType, CaseTuple.__element_types]()
            comptime CNAME = _effective_case_name[E, i]()
            var cname_s: StaticString = materialize[CNAME]()
            ref ptup = val.__get_enum_storage().payload_ptr[i]()[]

            comptime if case .some(tag_key) = tag_opt:
                var tag_s: StaticString = materialize[tag_key]()
                _put_toml_key(StringSpan(tag_s), bw)
                bw.put_lit[" = "]()
                _put_toml_quoted_bytes(cname_s.as_bytes(), bw)
                bw.put_byte(Byte(ord("\n")))
                need_blank = True
                comptime if case .some(content_key) = content_opt:
                    var cont_str = String(materialize[content_key]())
                    comptime if elts.length == 1:
                        comptime P0 = elts[0]
                        comptime if _is_table_section_type[P0]():
                            _write_table_section(
                                ptup[0],
                                False,
                                root_path,
                                Optional(cont_str^),
                                bw,
                                need_blank,
                            )
                        else:
                            _write_kv_line(StringSpan(cont_str), ptup[0], bw)
                    elif elts.length > 1:
                        _write_kv_line(StringSpan(cont_str), ptup, bw)
                else:
                    comptime if elts.length == 1:
                        comptime P0 = elts[0]
                        comptime assert _is_table_section_type[P0](), (
                            "Internally tagged root union case payload must be"
                            " a struct or Dict."
                        )
                        _write_table_section(
                            ptup[0], True, root_path, None, bw, need_blank
                        )
                    elif elts.length > 1:
                        comptime assert False, (
                            "Internally tagged union requires"
                            " toml_attr.content(...) for tuple payloads."
                        )
            else:
                comptime if elts.length == 1 and _is_table_section_type[
                    elts[0]
                ]():
                    _write_table_section(
                        ptup[0], True, root_path, None, bw, need_blank
                    )
                else:
                    raise Error(
                        "TOML root document must serialize to a table (struct,"
                        " Dict, or table-valued union)."
                    )
            return

    raise Error("Invalid union discriminant during TOML serialization.")


# --- Public entry points ---


def write_toml[T: AnyType, W: Writer, //](value: T, mut writer: W) raises:
    """Serialize a Mojo struct, `Dict`, or tagged/table `union` to TOML 1.1 into `writer`.
    """
    var bw = _JsonBufWriter[W, origin_of(writer)](writer)
    var root_path = List[String]()
    var need_blank = False

    comptime if conforms_to(T, __Union):
        _write_root_union(value, bw)
    elif _is_table_section_type[T]():
        _write_table_section(value, True, root_path, None, bw, need_blank)
    else:
        raise Error(
            t"TOML root value must be a struct, Dict, or table-valued union;"
            t" got {reflect[T].name()}."
        )
    bw.flush()


def to_toml[T: AnyType, //](value: T) raises -> String:
    """Serialize a Mojo struct, `Dict`, or tagged/table `union` to a TOML 1.1 `String`.
    """
    var out = String()
    write_toml(value, out)
    return out^


def try_to_toml[T: AnyType, //](value: T) -> Result[String]:
    """Non-raising TOML 1.1 serializer returning `Result[String]` (usable at `comptime`).
    """
    try:
        return .Ok(to_toml(value))
    except e:
        return .Err(String(e))
