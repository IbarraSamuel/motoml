"""High-throughput direct-buffer `toml-test` tagged JSON serialization and SIMD JSON escaping.

Credits:
- Direct-to-`String` unchecked buffer writing, speculative SIMD copy-while-escaping,
  and 256-entry escape lookup table inspired by Stephen Berry's Glaze
  (https://github.com/stephenberry/glaze, MIT) and ByteDance's sonic-rs
  (https://github.com/cloudwego/sonic-rs, Apache-2.0).
"""

from std.builtin.globals import global_constant
from std.collections import Array, Span
from std.memory import ImmPointer, MutPointer, Pointer, bitcast, unsafe_memcpy
from ..mode import Mode
from ..tape.decode import (
    _ESC_SIMPLE_TABLE,
    _encode_utf8_codepoint,
    decode_bool,
    decode_bool_unchecked,
    decode_date,
    decode_datetime,
    decode_datetime_unchecked,
    decode_float,
    decode_float_unchecked,
    decode_hex_n,
    decode_int,
    decode_int_unchecked,
    decode_time,
    decode_time_unchecked,
)
from ..tape.fmt_num import (
    MAX_FLOAT_BYTES,
    MAX_INT_BYTES,
    format_float_toml,
    format_i64,
    format_u64,
)
from ..tape.lexer import _first_match_16_nonzero
from ..tape.node import NO_NODE, Node, NodeFlags
from .store import _Store
from .tempo import (
    Date,
    DateTime,
    _DIGIT_PAIRS,
    _format_date_buf,
    _format_datetime_buf,
    _format_time_buf,
)

comptime _HEX_LOWER: StaticString = "0123456789abcdef"


def _build_json_esc_lut() -> Array[Byte, 256]:
    """256-entry JSON escape LUT: 0 = plain, 1 = \\u00XX, else 2nd escape byte.
    """
    var lut = Array[Byte, 256](fill=0)
    for i in range(32):
        lut[i] = Byte(1)
    lut[0x08] = Byte(ord("b"))
    lut[0x09] = Byte(ord("t"))
    lut[0x0A] = Byte(ord("n"))
    lut[0x0C] = Byte(ord("f"))
    lut[0x0D] = Byte(ord("r"))
    lut[ord('"')] = Byte(ord('"'))
    lut[ord("\\")] = Byte(ord("\\"))
    return lut^


comptime _JSON_ESC_LUT = _build_json_esc_lut()


struct _JsonBufWriter[W: Writer, w_origin: MutOrigin](
    Movable, not RegisterPassable, Writer
):
    """High-throughput serializer buffer.

    When `W == String`, writes directly into the destination `String`'s raw
    backing buffer (zero intermediate copy, zero flushes). For arbitrary custom
    `Writer` implementations, batches writes through a 4 KB stack buffer.
    """

    comptime CAP = 4096
    comptime _IS_STRING = Self.W == String
    comptime _STACK_CAP = 1 if Self._IS_STRING else 4096

    var w: Pointer[Self.W, Self.w_origin]
    var buf: Array[Byte, Self._STACK_CAP]
    var sptr: MutPointer[Byte, MutUntrackedOrigin]
    var pos: Int
    var cap: Int
    var start_pos: Int

    @always_inline
    def __init__(out self, ref[Self.w_origin] w: Self.W, initial_hint: Int = 0):
        self.w = Pointer(to=w)
        self.buf = Array[Byte, Self._STACK_CAP](uninitialized=True)
        comptime if Self._IS_STRING:
            ref s = Pointer(to=w).unsafe_bitcast[String]()[]
            var sp = s.byte_length()
            var init_cap = max(s.capacity_bytes(), max(sp + initial_hint, 256))
            self.sptr = s.unsafe_ptr_mut(init_cap).unsafe_origin_cast[
                MutUntrackedOrigin
            ]()
            self.pos = sp
            self.start_pos = sp
            self.cap = s.capacity_bytes()
        else:
            self.sptr = self.buf.unsafe_ptr().unsafe_origin_cast[
                MutUntrackedOrigin
            ]()
            self.pos = 0
            self.start_pos = 0
            self.cap = Self.CAP

    @always_inline
    def dst_ptr(mut self) -> MutPointer[Byte, MutUntrackedOrigin]:
        comptime if Self._IS_STRING:
            return self.sptr
        else:
            return self.buf.unsafe_ptr().unsafe_origin_cast[
                MutUntrackedOrigin
            ]()

    @always_inline
    def has_written(self) -> Bool:
        return self.pos > self.start_pos

    @inline(.never)
    def _grow_string(mut self, needed: Int):
        comptime if Self._IS_STRING:
            ref s = self.w.unsafe_bitcast[String]()[]
            s.resize(unsafe_uninit_length=self.pos)
            var new_cap = max(self.cap * 2, self.pos + needed + 256)
            self.sptr = s.unsafe_ptr_mut(new_cap).unsafe_origin_cast[
                MutUntrackedOrigin
            ]()
            self.cap = s.capacity_bytes()

    @always_inline
    def flush(mut self):
        comptime if Self._IS_STRING:
            ref s = self.w.unsafe_bitcast[String]()[]
            s.resize(unsafe_uninit_length=self.pos)
        else:
            if self.pos > 0:
                self.w[].write_string(
                    StringSpan(
                        unsafe_from_utf8=Span(
                            unsafe_ptr=self.buf.unsafe_ptr(), length=self.pos
                        )
                    )
                )
                self.pos = 0

    @always_inline
    def ensure(mut self, extra: Int):
        comptime if Self._IS_STRING:
            if self.pos + extra > self.cap:
                self._grow_string(extra)
        else:
            if self.pos + extra > Self.CAP:
                self.flush()

    @always_inline
    def put_byte(mut self, b: Byte):
        self.ensure(1)
        self.dst_ptr()[unsafe_offset=self.pos] = b
        self.pos += 1

    @always_inline
    def put_2bytes(mut self, b0: Byte, b1: Byte):
        self.ensure(2)
        var p = self.dst_ptr().unsafe_offset(self.pos)
        p[unsafe_offset=0] = b0
        p[unsafe_offset=1] = b1
        self.pos += 2

    @always_inline
    def put_bytes(mut self, src: ImmPointer[Byte, _], n: Int):
        if n <= 0:
            return
        comptime if Self._IS_STRING:
            self.ensure(n)
            unsafe_memcpy(
                dest=self.sptr.unsafe_offset(self.pos), src=src, count=n
            )
            self.pos += n
        else:
            if self.pos + n <= Self.CAP:
                unsafe_memcpy(
                    dest=self.buf.unsafe_ptr().unsafe_offset(self.pos),
                    src=src,
                    count=n,
                )
                self.pos += n
                return
            self.flush()
            if n >= 512:
                self.w[].write_string(
                    StringSpan(unsafe_from_utf8=Span(unsafe_ptr=src, length=n))
                )
            else:
                unsafe_memcpy(dest=self.buf.unsafe_ptr(), src=src, count=n)
                self.pos = n

    @always_inline
    def put_lit[s: StaticString](mut self):
        comptime N = s.byte_length()
        comptime if N == 0:
            return
        elif N == 1:
            self.put_byte(s.as_bytes()[0])
        else:
            var lit_s: StaticString = materialize[s]()
            self.put_bytes(lit_s.unsafe_ptr(), N)

    @always_inline
    def write_string(mut self, string: StringSpan):
        var sb = string.as_bytes()
        self.put_bytes(sb.unsafe_ptr(), len(sb))

    @always_inline
    def put_bool(mut self, v: Bool):
        self.ensure(5)
        var p = self.dst_ptr().unsafe_offset(self.pos)
        if v:
            p.unsafe_store[width=4](
                0, bitcast[DType.uint8, 4](UInt32(0x65757274))
            )
            self.pos += 4
        else:
            p.unsafe_store[width=4](
                0, bitcast[DType.uint8, 4](UInt32(0x736C6166))
            )
            p[unsafe_offset=4] = Byte(ord("e"))
            self.pos += 5

    @always_inline
    def put_int(mut self, val: Int):
        """Format a 64-bit signed integer directly into the buffer via division-free jeaiii/yyjson itoa.
        """
        self.ensure(MAX_INT_BYTES)
        self.pos += format_i64(
            Int64(val), self.dst_ptr().unsafe_offset(self.pos)
        )

    @always_inline
    def put_u64(mut self, val: UInt64):
        """Format an unsigned 64-bit integer directly into the buffer."""
        self.ensure(MAX_INT_BYTES)
        self.pos += format_u64(val, self.dst_ptr().unsafe_offset(self.pos))

    @always_inline
    def put_float[
        dtype: DType = DType.float64
    ](mut self, val: Scalar[dtype]) where (
        dtype == DType.float64 or dtype == DType.float32
    ):
        """Format an IEEE-754 float directly into the buffer via native UInt128 Dragonbox.
        """
        self.ensure(MAX_FLOAT_BYTES)
        self.pos += format_float_toml[dtype](
            val, self.dst_ptr().unsafe_offset(self.pos)
        )


@always_inline
def _put_json_special_byte[W: Writer](b: Byte, mut bw: _JsonBufWriter[W, _]):
    """Write the JSON escape sequence for `\"`, `\\`, or any byte `< 0x20`."""
    bw.ensure(6)
    var p = bw.dst_ptr().unsafe_offset(bw.pos)
    ref lut = global_constant[_JSON_ESC_LUT]()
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
def _put_json_codepoint[W: Writer](cp: UInt32, mut bw: _JsonBufWriter[W, _]):
    """Write a Unicode scalar value into a JSON string with necessary escaping.
    """
    if cp == UInt32(ord('"')) or cp == UInt32(ord("\\")) or cp < 0x20:
        _put_json_special_byte(Byte(cp), bw)
    else:
        bw.ensure(4)
        bw.pos = _encode_utf8_codepoint(cp, bw.dst_ptr(), bw.pos)


@always_inline
def _put_json_escaped_chunk_unchecked[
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
    ref lut = global_constant[_JSON_ESC_LUT]()
    var hex = _HEX_LOWER.unsafe_ptr()
    comptime W_SIMD = 16

    while i + W_SIMD <= end:
        var v = ptr.unsafe_load[width=W_SIMD](i)
        dst.unsafe_store[width=W_SIMD](op, v)
        var stop = (
            v.eq(Byte(ord('"'))) | v.eq(Byte(ord("\\"))) | v.lt(Byte(0x20))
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
def _put_json_escaped_bytes[
    W: Writer
](bytes: Span[Byte, _], mut bw: _JsonBufWriter[W, _]):
    """Stream UTF-8 bytes into `bw` with JSON escaping using speculative 16-byte SIMD.
    """
    var n = len(bytes)
    var ptr = bytes.unsafe_ptr()

    comptime if W == String:
        if n <= 2048:
            bw.ensure(n * 6 + 16)
            _put_json_escaped_chunk_unchecked(ptr, 0, n, bw)
            return
        var off = 0
        while off < n:
            var end = min(n, off + 2048)
            bw.ensure((end - off) * 6 + 16)
            _put_json_escaped_chunk_unchecked(ptr, off, end, bw)
            off = end
        return

    var i = 0
    comptime W_SIMD = 16
    while i < n:
        var chunk_start = i
        while i + W_SIMD <= n:
            var v = ptr.unsafe_load[width=W_SIMD](i)
            var stop = v.eq(Byte(ord('"'))) | v.eq(Byte(ord("\\"))) | v.lt(0x20)
            if not any(stop):
                i += W_SIMD
                continue
            i += _first_match_16_nonzero(stop)
            break
        if i + W_SIMD > n:
            while i < n:
                var b = ptr[unsafe_offset=i]
                if b == Byte(ord('"')) or b == Byte(ord("\\")) or b < 0x20:
                    break
                i += 1
        if i > chunk_start:
            bw.put_bytes(ptr.unsafe_offset(chunk_start), i - chunk_start)
        if i >= n:
            break
        _put_json_special_byte(ptr[unsafe_offset=i], bw)
        i += 1


def _put_toml_string_as_json_impl[
    validate: Bool, W: Writer
](
    bytes: Span[Byte, _],
    flags: UInt8,
    mut bw: _JsonBufWriter[W, _],
    mut err_msg: StaticString,
) -> Bool:
    """Decode an escaped TOML 1.1 string directly into `bw` as JSON in one pass.
    """
    var is_multiline = (flags & NodeFlags.MULTILINE) != 0
    var esc_tbl = _ESC_SIMPLE_TABLE.unsafe_ptr()
    var i = 0
    var n = len(bytes)
    var ptr = bytes.unsafe_ptr()
    comptime W_SIMD = 16

    while i < n:
        var chunk_start = i
        while i + W_SIMD <= n:
            var v = ptr.unsafe_load[width=W_SIMD](i)
            var stop = v.eq(Byte(ord('"'))) | v.eq(Byte(ord("\\"))) | v.lt(0x20)
            if not any(stop):
                i += W_SIMD
                continue
            i += _first_match_16_nonzero(stop)
            break
        if i + W_SIMD > n:
            while i < n:
                var b = ptr[unsafe_offset=i]
                if b == Byte(ord('"')) or b == Byte(ord("\\")) or b < 0x20:
                    break
                i += 1
        if i > chunk_start:
            bw.put_bytes(ptr.unsafe_offset(chunk_start), i - chunk_start)
        if i >= n:
            break

        var b = ptr[unsafe_offset=i]
        if b != Byte(ord("\\")):
            _put_json_special_byte(b, bw)
            i += 1
            continue

        i += 1
        comptime if validate:
            if i >= n:
                err_msg = "Incomplete escape sequence."
                return False

        var esc = ptr[unsafe_offset=i]
        var simple = esc_tbl[unsafe_offset=Int(esc)]
        if simple != 0:
            _put_json_special_byte(simple, bw)
            i += 1
        elif esc == Byte(ord("x")):
            comptime if validate:
                if i + 2 >= n:
                    err_msg = "Hex escape has too few digits."
                    return False
            var cp = decode_hex_n[validate](ptr, i + 1, 2)
            comptime if validate:
                if cp < 0:
                    err_msg = "Invalid hex digit in hex escape."
                    return False
            i += 3
            _put_json_codepoint(UInt32(cp), bw)
        elif esc == Byte(ord("u")) or esc == Byte(ord("U")):
            var hex_len = 4 if esc == Byte(ord("u")) else 8
            comptime if validate:
                if i + hex_len >= n:
                    err_msg = "Unicode escape has too few hex digits."
                    return False
            var cp = decode_hex_n[validate](ptr, i + 1, hex_len)
            comptime if validate:
                if cp < 0:
                    err_msg = "Invalid hex digit in unicode escape."
                    return False
                if (cp >= 0xD800 and cp <= 0xDFFF) or cp > 0x10FFFF:
                    err_msg = (
                        "Unicode escape is not a valid Unicode scalar value."
                    )
                    return False
            i += 1 + hex_len
            _put_json_codepoint(UInt32(cp), bw)
        elif is_multiline and (
            esc == Byte(ord("\n"))
            or esc == Byte(ord("\r"))
            or esc == Byte(ord(" "))
            or esc == Byte(ord("\t"))
        ):
            var has_nl = esc == Byte(ord("\n")) or esc == Byte(ord("\r"))
            comptime if validate:
                if esc == Byte(ord("\r")):
                    if i + 1 >= n or ptr[unsafe_offset=i + 1] != Byte(
                        ord("\n")
                    ):
                        err_msg = "Bare CR in line-trimming backslash."
                        return False
            while i < n:
                var wb = ptr[unsafe_offset=i]
                if wb == Byte(ord(" ")) or wb == Byte(ord("\t")):
                    i += 1
                elif wb == Byte(ord("\r")):
                    comptime if validate:
                        if i + 1 >= n or ptr[unsafe_offset=i + 1] != Byte(
                            ord("\n")
                        ):
                            err_msg = "Bare CR in line-trimming backslash."
                            return False
                    has_nl = True
                    i += 2
                elif wb == Byte(ord("\n")):
                    has_nl = True
                    i += 1
                else:
                    break
            comptime if validate:
                if not has_nl:
                    err_msg = (
                        "Line-trimming backslash must be followed by a newline."
                    )
                    return False
        else:
            comptime if validate:
                err_msg = "Unknown escape sequence in string."
                return False

    return True


@always_inline
def _put_toml_string_bytes[
    mode: Mode, W: Writer
](bytes: Span[Byte, _], flags: UInt8, mut bw: _JsonBufWriter[W, _]) raises:
    comptime if case .Eager = mode:
        _put_json_escaped_bytes(bytes, bw)
    else:
        if (flags & NodeFlags.LITERAL) != 0 or (
            flags & NodeFlags.HAS_ESCAPE
        ) == 0:
            _put_json_escaped_bytes(bytes, bw)
        else:
            var err_msg: StaticString = ""
            comptime if case .Strict = mode:
                _ = _put_toml_string_as_json_impl[False](
                    bytes, flags, bw, err_msg
                )
            else:
                if not _put_toml_string_as_json_impl[True](
                    bytes, flags, bw, err_msg
                ):
                    raise Error(err_msg)


@always_inline
def _is_exact_canonical_float_repr(
    ptr: ImmPointer[Byte, _], n: Int, flags: UInt8, mut trim_plus: Int
) -> Bool:
    """Return True iff `ptr[trim_plus..n]` is guaranteed byte-for-byte identical to `Float64.write_to`.
    """
    if (flags & NodeFlags.CANONICAL) == 0:
        return False
    var first = ptr[unsafe_offset=0]
    trim_plus = 1 if first == Byte(ord("+")) else 0
    var lead_idx = 1 if (
        first == Byte(ord("+")) or first == Byte(ord("-"))
    ) else 0
    var mag_len = n - lead_idx
    if mag_len > 16:
        return False
    var last = ptr[unsafe_offset=n - 1]
    if last == Byte(ord("0")) and ptr[unsafe_offset=n - 2] != Byte(ord(".")):
        return False
    var d0 = ptr[unsafe_offset=lead_idx]
    if Byte(ord("1")) <= d0 <= Byte(ord("9")):
        return True
    # d0 == '0' (so ptr[lead_idx + 1] == '.'): exact fixed-point iff `0.0` or first frac digit != '0'
    var f0 = ptr[unsafe_offset=lead_idx + 2]
    return (mag_len == 3 and f0 == Byte(ord("0"))) or (
        Byte(ord("1")) <= f0 <= Byte(ord("9"))
    )


@always_inline
def _eager_int(ref node: Node) -> Int:
    var u = (UInt64(node.len) << 32) | UInt64(node.start)
    return Int(bitcast[DType.int64, 1](u))


@always_inline
def _eager_float(ref node: Node) -> Float64:
    var u = (UInt64(node.len) << 32) | UInt64(node.start)
    return bitcast[DType.float64, 1](u)


@always_inline
def _eager_date(ref node: Node) -> Date:
    return Date(
        year=Int(node.start >> 16),
        month=Int((node.start >> 8) & 0xFF),
        day=Int(node.start & 0xFF),
    )


def _write_node_as_json_buf[
    mode: Mode, origin: ImmOrigin, W: Writer, w_origin: MutOrigin
](
    doc_ptr: Pointer[Byte, origin],
    nodes_ptr: Pointer[Node, origin],
    store_ptr: Pointer[_Store, origin],
    node_idx: UInt32,
    mut bw: _JsonBufWriter[W, w_origin],
) raises:
    """Stream a tape node and its subtree into `bw` as `toml-test` tagged JSON.
    """
    if node_idx == NO_NODE:
        raise Error("Cannot serialize Missing TOML value to JSON.")
    ref node = nodes_ptr[unsafe_offset=Int(node_idx)]

    match node.kind:
        case .String:
            var raw = Span[Byte, origin](
                unsafe_ptr=doc_ptr.unsafe_offset(Int(node.start)),
                length=Int(node.len),
            )
            bw.put_lit['{"type": "string", "value": "']()
            _put_toml_string_bytes[mode](raw, node.flags, bw)
            bw.put_lit['"}']()
        case .Integer:
            bw.put_lit['{"type": "integer", "value": "']()
            comptime if case .Eager = mode:
                bw.put_int(_eager_int(node))
            else:
                var r_ptr = doc_ptr.unsafe_offset(Int(node.start))
                var r_len = Int(node.len)
                comptime if case .Strict = mode:
                    if (node.flags & NodeFlags.CANONICAL) != 0:
                        var first = r_ptr[unsafe_offset=0]
                        if first == Byte(ord("+")):
                            bw.put_bytes(r_ptr.unsafe_offset(1), r_len - 1)
                            bw.put_lit['"}']()
                            return
                        if not (
                            r_len == 2
                            and first == Byte(ord("-"))
                            and r_ptr[unsafe_offset=1] == Byte(ord("0"))
                        ):
                            bw.put_bytes(r_ptr, r_len)
                            bw.put_lit['"}']()
                            return
                    bw.put_int(
                        decode_int_unchecked(
                            Span[Byte, origin](unsafe_ptr=r_ptr, length=r_len),
                            node.flags,
                        )
                    )
                else:
                    bw.put_int(
                        decode_int(
                            Span[Byte, origin](unsafe_ptr=r_ptr, length=r_len)
                        ).take()
                    )
            bw.put_lit['"}']()
        case .Float:
            bw.put_lit['{"type": "float", "value": "']()
            comptime if case .Eager = mode:
                bw.put_float(_eager_float(node))
            else:
                var r_ptr = doc_ptr.unsafe_offset(Int(node.start))
                var r_len = Int(node.len)
                var raw = Span[Byte, origin](unsafe_ptr=r_ptr, length=r_len)
                comptime if case .Strict = mode:
                    var trim_plus = 0
                    if _is_exact_canonical_float_repr(
                        r_ptr, r_len, node.flags, trim_plus
                    ):
                        bw.put_bytes(
                            r_ptr.unsafe_offset(trim_plus), r_len - trim_plus
                        )
                    else:
                        bw.put_float(decode_float_unchecked(raw, node.flags))
                else:
                    bw.put_float(decode_float(raw).take())
            bw.put_lit['"}']()
        case .NaN:
            bw.put_lit['{"type": "float", "value": "nan"}']()
        case .Inf:
            comptime if case .Eager = mode:
                if _eager_float(node) < 0.0:
                    bw.put_lit['{"type": "float", "value": "-inf"}']()
                else:
                    bw.put_lit['{"type": "float", "value": "inf"}']()
            else:
                if node.len > 0 and doc_ptr[
                    unsafe_offset=Int(node.start)
                ] == Byte(ord("-")):
                    bw.put_lit['{"type": "float", "value": "-inf"}']()
                else:
                    bw.put_lit['{"type": "float", "value": "inf"}']()
        case .Boolean:
            var bval: Bool
            comptime match mode:
                case .Eager:
                    bval = node.start != 0
                case .Strict:
                    bval = doc_ptr[unsafe_offset=Int(node.start)] == Byte(
                        ord("t")
                    )
                case .Trusted:
                    bval = decode_bool(
                        Span[Byte, origin](
                            unsafe_ptr=doc_ptr.unsafe_offset(Int(node.start)),
                            length=Int(node.len),
                        )
                    ).take()
            if bval:
                bw.put_lit['{"type": "bool", "value": "true"}']()
            else:
                bw.put_lit['{"type": "bool", "value": "false"}']()
        case .Date:
            bw.put_lit['{"type": "date-local", "value": "']()
            comptime if case .Eager = mode:
                bw.ensure(10)
                bw.pos = _format_date_buf(
                    _eager_date(node), bw.dst_ptr(), bw.pos
                )
            else:
                var r_ptr = doc_ptr.unsafe_offset(Int(node.start))
                var r_len = Int(node.len)
                comptime if case .Trusted = mode:
                    _ = decode_date(
                        Span[Byte, origin](unsafe_ptr=r_ptr, length=r_len)
                    ).take()
                bw.put_bytes(r_ptr, r_len)
            bw.put_lit['"}']()
        case .Time:
            bw.put_lit['{"type": "time-local", "value": "']()
            comptime if case .Eager = mode:
                bw.ensure(24)
                bw.pos = _format_time_buf(
                    store_ptr[].temporals[Int(node.start)].time,
                    bw.dst_ptr(),
                    bw.pos,
                )
            else:
                var r_ptr = doc_ptr.unsafe_offset(Int(node.start))
                var r_len = Int(node.len)
                var raw = Span[Byte, origin](unsafe_ptr=r_ptr, length=r_len)
                comptime if case .Strict = mode:
                    if r_len == 8 and r_ptr[unsafe_offset=5] == Byte(ord(":")):
                        bw.put_bytes(r_ptr, 8)
                    else:
                        bw.ensure(24)
                        bw.pos = _format_time_buf(
                            decode_time_unchecked(raw),
                            bw.dst_ptr(),
                            bw.pos,
                        )
                else:
                    bw.ensure(24)
                    bw.pos = _format_time_buf(
                        decode_time(raw).take(), bw.dst_ptr(), bw.pos
                    )
            bw.put_lit['"}']()
        case .DateTime:
            comptime if case .Strict = mode:
                var r_ptr = doc_ptr.unsafe_offset(Int(node.start))
                var r_len = Int(node.len)
                if (
                    r_len == 20
                    and r_ptr[unsafe_offset=10] == Byte(ord("T"))
                    and r_ptr[unsafe_offset=16] == Byte(ord(":"))
                    and r_ptr[unsafe_offset=19] == Byte(ord("Z"))
                ):
                    bw.put_lit['{"type": "datetime", "value": "']()
                    bw.put_bytes(r_ptr, 20)
                    bw.put_lit['"}']()
                    return

            var dt: DateTime
            comptime match mode:
                case .Eager:
                    dt = store_ptr[].temporals[Int(node.start)]
                case .Strict:
                    dt = decode_datetime_unchecked(
                        Span[Byte, origin](
                            unsafe_ptr=doc_ptr.unsafe_offset(Int(node.start)),
                            length=Int(node.len),
                        )
                    )
                case .Trusted:
                    dt = decode_datetime(
                        Span[Byte, origin](
                            unsafe_ptr=doc_ptr.unsafe_offset(Int(node.start)),
                            length=Int(node.len),
                        )
                    ).take()
            if dt.is_local:
                bw.put_lit['{"type": "datetime-local", "value": "']()
            else:
                bw.put_lit['{"type": "datetime", "value": "']()
            bw.ensure(40)
            bw.pos = _format_datetime_buf(dt, bw.dst_ptr(), bw.pos)
            bw.put_lit['"}']()
        case .Array:
            bw.put_byte(Byte(ord("[")))
            var curr = node.first_child
            var first = True
            while curr != NO_NODE:
                if not first:
                    bw.put_2bytes(Byte(ord(",")), Byte(ord(" ")))
                first = False
                _write_node_as_json_buf[mode](
                    doc_ptr, nodes_ptr, store_ptr, curr, bw
                )
                curr = nodes_ptr[unsafe_offset=Int(curr)].next_sibling
            bw.put_byte(Byte(ord("]")))
        case .Table:
            bw.put_byte(Byte(ord("{")))
            var curr = node.first_child
            var first = True
            while curr != NO_NODE:
                if not first:
                    bw.put_2bytes(Byte(ord(",")), Byte(ord(" ")))
                first = False
                ref child_node = nodes_ptr[unsafe_offset=Int(curr)]
                bw.put_byte(Byte(ord('"')))
                var k_span = Span[Byte, origin](
                    unsafe_ptr=doc_ptr.unsafe_offset(Int(child_node.key_start)),
                    length=Int(child_node.key_len),
                )
                _put_toml_string_bytes[mode](k_span, child_node.key_flags, bw)
                bw.put_lit['": ']()
                _write_node_as_json_buf[mode](
                    doc_ptr, nodes_ptr, store_ptr, curr, bw
                )
                curr = child_node.next_sibling
            bw.put_byte(Byte(ord("}")))
        case .Empty:
            pass


def _write_node_as_json[
    mode: Mode, origin: ImmOrigin, W: Writer
](
    doc_ptr: Pointer[Byte, origin],
    nodes_ptr: Pointer[Node, origin],
    store_ptr: Pointer[_Store, origin],
    node_idx: UInt32,
    mut w: W,
) raises:
    """Stream a tape node and its subtree as `toml-test` tagged JSON via a 4 KB stack buffer.
    """
    var bw = _JsonBufWriter[W, origin_of(w)](w)
    _write_node_as_json_buf[mode](doc_ptr, nodes_ptr, store_ptr, node_idx, bw)
    bw.flush()
