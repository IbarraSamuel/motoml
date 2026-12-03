"""Low-level SIMD scanner and lexical classification helpers for TOML 1.1.

Credits:
- Vectorized UTF-8 validation implements the Keiser-Lemire lookup algorithm:
  John Keiser & Daniel Lemire (2020), "Validating UTF-8 In Less Than One
  Instruction Per Byte" (simdjson / simdutf, Apache-2.0).
- Mojo `_dynamic_shuffle` + `llvm.usub.sat` + comptime-interpreter guard pattern
  adapted from Brian Grenier's EmberJson (https://github.com/bgreni/EmberJson,
  Apache-2.0).
"""

from std.bit import count_trailing_zeros
from std.collections import Array, Span
from std.memory import ImmPointer, Pointer, bitcast, pack_bits, unsafe_memcpy
from std.sys.info import CompilationTarget
from std.sys.intrinsics import llvm_intrinsic
from .fast_float import _parse_4_digits
from .node import NodeKind

comptime _SIMD_W: Int = 16
comptime _U8x16 = SIMD[DType.uint8, 16]
comptime _HAS_BYTE_SHUFFLE = (
    CompilationTarget.has_neon() or CompilationTarget.has_avx2()
)


@inline(.always)
def _simd16_to_u64x2(mask: SIMD[DType.bool, 16]) -> SIMD[DType.uint64, 2]:
    """Reinterpret a 16-lane boolean mask as two `UInt64`s (0xFF per matching byte).

    On ARM64 NEON this avoids `pack_bits`'s multi-instruction horizontal reduction
    and `any()`'s `umaxv`, lowering to direct `fmov` + `orr` + `ctz >> 3`.
    """
    return bitcast[DType.uint64, 2](mask.select(_U8x16(0xFF), _U8x16(0)))


@inline(.always)
def _first_match_16_nonzero(mask: SIMD[DType.bool, 16]) -> Int:
    """Return index `[0..15]` of first True lane when caller already verified `any(mask)`.
    """
    comptime if CompilationTarget.has_neon():
        var m = _simd16_to_u64x2(mask)
        var lo = m[0]
        if lo != 0:
            return Int(count_trailing_zeros(lo) >> 3)
        return 8 + Int(count_trailing_zeros(m[1]) >> 3)
    else:
        return Int(count_trailing_zeros(pack_bits(mask)))


@inline(.always)
def _first_match_16(mask: SIMD[DType.bool, 16]) -> Int:
    """Return index `[0..15]` of first True lane, or `16` if none match."""
    comptime if CompilationTarget.has_neon():
        var m = _simd16_to_u64x2(mask)
        var lo = m[0]
        var hi = m[1]
        if (lo | hi) == 0:
            return 16
        if lo != 0:
            return Int(count_trailing_zeros(lo) >> 3)
        return 8 + Int(count_trailing_zeros(hi) >> 3)
    else:
        if not any(mask):
            return 16
        return Int(count_trailing_zeros(pack_bits(mask)))


comptime SquareBracketOpen = Byte(ord("["))
comptime SquareBracketClose = Byte(ord("]"))
comptime CurlyBracketOpen = Byte(ord("{"))
comptime CurlyBracketClose = Byte(ord("}"))
comptime NewLine = Byte(ord("\n"))
comptime Enter = Byte(ord("\r"))
comptime Space = Byte(ord(" "))
comptime Tab = Byte(ord("\t"))
comptime Comment = Byte(ord("#"))
comptime Comma = Byte(ord(","))
comptime Equal = Byte(ord("="))
comptime Period = Byte(ord("."))
comptime DoubleQuote = Byte(ord('"'))
comptime SingleQuote = Byte(ord("'"))
comptime Escape = Byte(ord("\\"))

comptime CC_BARE: UInt8 = 1
comptime CC_HWS: UInt8 = 2
comptime CC_CTRL_NO_TAB: UInt8 = 4

# 256-entry byte classification table in .rodata (values < 0x80 so 1 UTF-8 byte per entry).
comptime _CC_TABLE: StaticString = (
    "\x04\x04\x04\x04\x04\x04\x04\x04\x04\x02\x04\x04\x04\x04\x04\x04"
    "\x04\x04\x04\x04\x04\x04\x04\x04\x04\x04\x04\x04\x04\x04\x04\x04"
    "\x02\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x01\x00\x00"
    "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x00\x00\x00\x00\x00\x00"
    "\x00\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01"
    "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x00\x00\x00\x00\x01"
    "\x00\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01"
    "\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x01\x00\x00\x00\x00\x04"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00"
)

# 256-entry scalar action table:
#   0 = fast scalar body ('0'..'9', '+', '_', 'T', 't', 'Z', 'z')
#   1 = stop byte ('\t', '\n', '\r', ',', ']', '}', '#')
#   2 = '.'
#   3 = '-'
#   4 = ':'
#   5 = 'e' or 'E'
#   6 = ' ' (stops scalar unless at date-time offset 10 followed by digit)
#   7 = other byte (triggers fallback for true/false/inf/nan/hex/bin/oct or invalid)
comptime _SCALAR_TABLE: StaticString = (
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x01\x01\x07\x07\x01\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x06\x07\x07\x01\x07\x07\x07\x07\x07\x07\x07\x00\x01\x03\x02\x07"
    "\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x04\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x05\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x00\x07\x07\x07\x07\x07\x00\x07\x07\x01\x07\x00"
    "\x07\x07\x07\x07\x07\x05\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x00\x07\x07\x07\x07\x07\x00\x07\x07\x01\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
    "\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07\x07"
)


# --- Keiser-Lemire Vectorized UTF-8 Validator ---

comptime _UTF8_TOO_SHORT: UInt8 = 1 << 0
comptime _UTF8_TOO_LONG: UInt8 = 1 << 1
comptime _UTF8_OVERLONG_3: UInt8 = 1 << 2
comptime _UTF8_TOO_LARGE: UInt8 = 1 << 3
comptime _UTF8_SURROGATE: UInt8 = 1 << 4
comptime _UTF8_OVERLONG_2: UInt8 = 1 << 5
comptime _UTF8_TOO_LARGE_1000: UInt8 = 1 << 6
comptime _UTF8_OVERLONG_4: UInt8 = 1 << 6
comptime _UTF8_TWO_CONTS: UInt8 = 1 << 7
comptime _UTF8_CARRY: UInt8 = _UTF8_TOO_SHORT | _UTF8_TOO_LONG | _UTF8_TWO_CONTS

comptime _UTF8_B1_HI = _U8x16(
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TOO_LONG,
    _UTF8_TWO_CONTS,
    _UTF8_TWO_CONTS,
    _UTF8_TWO_CONTS,
    _UTF8_TWO_CONTS,
    _UTF8_TOO_SHORT | _UTF8_OVERLONG_2,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT | _UTF8_OVERLONG_3 | _UTF8_SURROGATE,
    _UTF8_TOO_SHORT | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000 | _UTF8_OVERLONG_4,
)

comptime _UTF8_B1_LO = _U8x16(
    _UTF8_CARRY | _UTF8_OVERLONG_3 | _UTF8_OVERLONG_2 | _UTF8_OVERLONG_4,
    _UTF8_CARRY | _UTF8_OVERLONG_2,
    _UTF8_CARRY,
    _UTF8_CARRY,
    _UTF8_CARRY | _UTF8_TOO_LARGE,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000 | _UTF8_SURROGATE,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
    _UTF8_CARRY | _UTF8_TOO_LARGE | _UTF8_TOO_LARGE_1000,
)

comptime _UTF8_B2_HI = _U8x16(
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_OVERLONG_3
    | _UTF8_TOO_LARGE_1000
    | _UTF8_OVERLONG_4,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_OVERLONG_3
    | _UTF8_TOO_LARGE,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_SURROGATE
    | _UTF8_TOO_LARGE,
    _UTF8_TOO_LONG
    | _UTF8_OVERLONG_2
    | _UTF8_TWO_CONTS
    | _UTF8_SURROGATE
    | _UTF8_TOO_LARGE,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
    _UTF8_TOO_SHORT,
)

comptime _UTF8_MAX_VALUE = _U8x16(
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    255,
    0xEF,
    0xDF,
    0xBF,
)


@inline(.always)
def _satsub16(a: _U8x16, b: _U8x16) -> _U8x16:
    return llvm_intrinsic["llvm.usub.sat.v16i8", _U8x16](a, b)


@inline(.always)
def _prev16[n: Int](prev: _U8x16, cur: _U8x16) -> _U8x16:
    return prev.join(cur).slice[16, offset=16 - n]()


@inline(.always)
def _utf8_check_chunk16(cur: _U8x16, prev: _U8x16, mut err: _U8x16):
    var prev1 = _prev16[1](prev, cur)
    var sc = (
        _UTF8_B1_HI._dynamic_shuffle(prev1 >> 4)
        & _UTF8_B1_LO._dynamic_shuffle(prev1 & _U8x16(0x0F))
        & _UTF8_B2_HI._dynamic_shuffle(cur >> 4)
    )
    var prev2 = _prev16[2](prev, cur)
    var prev3 = _prev16[3](prev, cur)
    var must23 = _satsub16(prev2, _U8x16(0xE0 - 0x80)) | _satsub16(
        prev3, _U8x16(0xF0 - 0x80)
    )
    err |= (must23 & _U8x16(0x80)) ^ sc


@inline(.always)
def _utf8_step16(
    cur: _U8x16,
    mut prev: _U8x16,
    mut prev_incomplete: _U8x16,
    mut err: _U8x16,
):
    if (cur & _U8x16(0x80)).reduce_or() == 0:
        err |= prev_incomplete
    else:
        _utf8_check_chunk16(cur, prev, err)
    prev_incomplete = _satsub16(cur, _UTF8_MAX_VALUE)
    prev = cur


def _is_valid_utf8_simd16(ptr: ImmPointer[Byte, _], n: Int) -> Bool:
    var err = _U8x16(0)
    var prev = _U8x16(0)
    var prev_incomplete = _U8x16(0)
    var i = 0

    # 64-byte unrolled ASCII fast path (4x 16-byte vectors).
    while i + 64 <= n:
        var c0 = ptr.unsafe_load[width=16](i)
        var c1 = ptr.unsafe_load[width=16](i + 16)
        var c2 = ptr.unsafe_load[width=16](i + 32)
        var c3 = ptr.unsafe_load[width=16](i + 48)
        if ((c0 | c1 | c2 | c3) & _U8x16(0x80)).reduce_or() == 0:
            err |= prev_incomplete
            prev_incomplete = _U8x16(0)
            prev = c3
        else:
            _utf8_step16(c0, prev, prev_incomplete, err)
            _utf8_step16(c1, prev, prev_incomplete, err)
            _utf8_step16(c2, prev, prev_incomplete, err)
            _utf8_step16(c3, prev, prev_incomplete, err)
        i += 64

    while i + 16 <= n:
        var cur = ptr.unsafe_load[width=16](i)
        _utf8_step16(cur, prev, prev_incomplete, err)
        i += 16

    if i < n:
        var tail = Array[Byte, 16](fill=0)
        unsafe_memcpy(
            dest=tail.unsafe_ptr(), src=ptr.unsafe_offset(i), count=n - i
        )
        var cur = tail.unsafe_ptr().unsafe_load[width=16](0)
        _utf8_check_chunk16(cur, prev, err)
    else:
        err |= prev_incomplete

    return err.reduce_or() == 0


def _is_valid_utf8_scalar(ptr: ImmPointer[Byte, _], n: Int) -> Bool:
    """Scalar / ASCII-fast RFC 3629 UTF-8 validator (comptime-safe)."""
    var i = 0
    while i < n:
        while i + _SIMD_W <= n:
            var v = ptr.unsafe_load[width=_SIMD_W](i)
            if not any(v.ge(Byte(0x80))):
                i += _SIMD_W
                continue
            break

        if i >= n:
            break

        var b0 = ptr[unsafe_offset=i]
        if b0 < 0x80:
            i += 1
        elif b0 >= 0xC2 and b0 <= 0xDF:
            if i + 1 >= n:
                return False
            var b1 = ptr[unsafe_offset=i + 1]
            if (b1 & 0xC0) != 0x80:
                return False
            i += 2
        elif b0 >= 0xE0 and b0 <= 0xEF:
            if i + 2 >= n:
                return False
            var b1 = ptr[unsafe_offset=i + 1]
            var b2 = ptr[unsafe_offset=i + 2]
            if (b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80:
                return False
            if b0 == 0xE0 and b1 < 0xA0:
                return False
            if b0 == 0xED and b1 >= 0xA0:
                return False
            i += 3
        elif b0 >= 0xF0 and b0 <= 0xF4:
            if i + 3 >= n:
                return False
            var b1 = ptr[unsafe_offset=i + 1]
            var b2 = ptr[unsafe_offset=i + 2]
            var b3 = ptr[unsafe_offset=i + 3]
            if (
                (b1 & 0xC0) != 0x80
                or (b2 & 0xC0) != 0x80
                or (b3 & 0xC0) != 0x80
            ):
                return False
            if b0 == 0xF0 and b1 < 0x90:
                return False
            if b0 == 0xF4 and b1 >= 0x90:
                return False
            i += 4
        else:
            return False

    return True


@always_inline
def is_valid_utf8_fast(data: Span[Byte, _]) -> Bool:
    """Validate RFC 3629 UTF-8 using Keiser-Lemire SIMD LUTs (scalar at comptime).
    """
    var ptr = data.unsafe_ptr()
    var n = len(data)
    comptime if _HAS_BYTE_SHUFFLE:
        if not __is_run_in_comptime_interpreter:
            return _is_valid_utf8_simd16(ptr, n)
    return _is_valid_utf8_scalar(ptr, n)


@always_inline
def is_bare_key_byte(b: Byte) -> Bool:
    """Return True if `b` is allowed in an unquoted TOML bare key."""
    return (_CC_TABLE.unsafe_ptr()[unsafe_offset=Int(b)] & CC_BARE) != 0


@always_inline
def skip_spaces_and_tabs(data: Span[Byte, _], mut idx: Int):
    """Advance `idx` past ASCII spaces and tabs."""
    var ptr = data.unsafe_ptr()
    var n = len(data)
    while idx < n:
        var b = ptr[unsafe_offset=idx]
        if b == Space or b == Tab:
            idx += 1
        else:
            return


@always_inline
def skip_to_newline(data: Span[Byte, _], mut idx: Int):
    """Advance `idx` until reaching `\\n` or EOF."""
    var ptr = data.unsafe_ptr()
    var n = len(data)
    comptime W = 16
    while idx + W <= n:
        var v = ptr.unsafe_load[width=W](idx)
        var off = _first_match_16(v.eq(NewLine))
        if off == W:
            idx += W
            continue
        idx += off
        return
    while idx < n and ptr[unsafe_offset=idx] != NewLine:
        idx += 1


@always_inline
def skip_comment(data: Span[Byte, _], mut idx: Int) -> Bool:
    """Advance `idx` to end of comment line, rejecting illegal control chars and bare CR.
    """
    var ptr = data.unsafe_ptr()
    var n = len(data)
    comptime W = 16
    while idx + W <= n:
        var v = ptr.unsafe_load[width=W](idx)
        var stop = v.lt(0x20) | v.eq(0x7F)
        var off = _first_match_16(stop)
        if off == W:
            idx += W
            continue
        idx += off
        var b = ptr[unsafe_offset=idx]
        if b == NewLine:
            return True
        if b == Enter:
            if idx + 1 < n and ptr[unsafe_offset=idx + 1] == NewLine:
                idx += 1
                return True
            return False
        if b == Tab:
            idx += 1
            continue
        return False

    var cc_ptr = _CC_TABLE.unsafe_ptr()
    while idx < n:
        var b = ptr[unsafe_offset=idx]
        if (cc_ptr[unsafe_offset=Int(b)] & CC_CTRL_NO_TAB) == 0:
            idx += 1
            continue
        if b == NewLine:
            return True
        elif b == Enter:
            if idx + 1 < n and ptr[unsafe_offset=idx + 1] == NewLine:
                idx += 1
                return True
            return False
        return False
    return True


@always_inline
def skip_whitespace_and_comments[
    strict: Bool = True
](data: Span[Byte, _], mut idx: Int) -> Bool:
    """Advance `idx` through whitespace, newlines, and comments."""
    var ptr = data.unsafe_ptr()
    var n = len(data)
    if idx < n:
        var first = ptr[unsafe_offset=idx]
        if first > 0x20 and first != Comment:
            return True
    while idx < n:
        var b = ptr[unsafe_offset=idx]
        if b == Space or b == Tab or b == NewLine:
            idx += 1
        elif b == Enter:
            comptime if strict:
                if idx + 1 >= n or ptr[unsafe_offset=idx + 1] != NewLine:
                    return False
                idx += 2
            else:
                idx += 1
        elif b == Comment:
            comptime if strict:
                if not skip_comment(data, idx):
                    return False
            else:
                skip_to_newline(data, idx)
        else:
            return True
    return True


@always_inline
def _dec_2digits(ptr: Pointer[Byte, _], offset: Int) -> Int:
    var d0 = ptr[unsafe_offset=offset] - Byte(ord("0"))
    var d1 = ptr[unsafe_offset=offset + 1] - Byte(ord("0"))
    if d0 > 9 or d1 > 9:
        return -1
    return Int(d0) * 10 + Int(d1)


@always_inline
def _is_scalar_delim(
    ptr: Pointer[Byte, _], sp_ptr: Pointer[Byte, _], n: Int, pos: Int
) -> Bool:
    if pos == n:
        return True
    var b = ptr[unsafe_offset=pos]
    return sp_ptr[unsafe_offset=Int(b)] == 1 or b == Space


@always_inline
def _scan_exponent_end(
    ptr: Pointer[Byte, _], sp_ptr: Pointer[Byte, _], n: Int, e_pos: Int
) -> Int:
    """Scan `[+-]?[0-9]+` after `e`/`E` at `e_pos`; returns end index or `-1`.
    """
    var ep = e_pos + 1
    if ep < n and (
        ptr[unsafe_offset=ep] == Byte(ord("+"))
        or ptr[unsafe_offset=ep] == Byte(ord("-"))
    ):
        ep += 1
    var exp_start = ep
    while ep < n:
        var ec = ptr[unsafe_offset=ep]
        if Byte(ord("0")) <= ec <= Byte(ord("9")):
            ep += 1
        else:
            break
    if ep > exp_start and _is_scalar_delim(ptr, sp_ptr, n, ep):
        return ep
    return -1


def _scan_time_from(ptr: Pointer[Byte, _], n: Int, mut pos: Int) -> Bool:
    """Validate and advance `pos` across `HH:MM[:SS[.fraction]]`."""
    if pos + 5 > n or ptr[unsafe_offset=pos + 2] != Byte(ord(":")):
        return False
    var hour = _dec_2digits(ptr, pos)
    var minute = _dec_2digits(ptr, pos + 3)
    if hour < 0 or hour > 23 or minute < 0 or minute > 59:
        return False
    pos += 5
    if pos < n and ptr[unsafe_offset=pos] == Byte(ord(":")):
        if pos + 3 > n:
            return False
        var sec = _dec_2digits(ptr, pos + 1)
        if sec < 0 or sec > 60:
            return False
        pos += 3
        if pos < n and ptr[unsafe_offset=pos] == Byte(ord(".")):
            pos += 1
            if pos >= n:
                return False
            var fd = ptr[unsafe_offset=pos]
            if not (Byte(ord("0")) <= fd <= Byte(ord("9"))):
                return False
            var sec60 = sec == 60
            if sec60 and fd != Byte(ord("0")):
                return False
            pos += 1
            while pos < n:
                var fb = ptr[unsafe_offset=pos]
                if not (Byte(ord("0")) <= fb <= Byte(ord("9"))):
                    break
                if sec60 and fb != Byte(ord("0")):
                    return False
                pos += 1
    return True


comptime _DAYS_IN_MONTH: StaticString = (
    "\x00\x1f\x1c\x1f\x1e\x1f\x1e\x1f\x1f\x1e\x1f\x1e\x1f"
)


def _scan_date_or_datetime(
    ptr: Pointer[Byte, _],
    sp_ptr: Pointer[Byte, _],
    n: Int,
    start: Int,
    mut idx: Int,
) -> Tuple[Int, NodeKind, UInt8]:
    """Single-pass scan and validation for RFC 3339 dates and date-times."""
    if start + 10 > n or ptr[unsafe_offset=start + 7] != Byte(ord("-")):
        return (0, NodeKind.Empty, 0)
    var month = _dec_2digits(ptr, start + 5)
    var day = _dec_2digits(ptr, start + 8)
    if month < 1 or month > 12 or day < 1:
        return (0, NodeKind.Empty, 0)
    var days_in_month = Int(_DAYS_IN_MONTH.unsafe_ptr()[unsafe_offset=month])
    if month == 2:
        var year = Int(
            _parse_4_digits(
                bitcast[DType.uint32, 1](ptr.unsafe_load[width=4](start))
            )
        )
        if (year & 3) == 0 and (year % 100 != 0 or year % 400 == 0):
            days_in_month = 29
    if day > days_in_month:
        return (0, NodeKind.Empty, 0)

    var p = start + 10
    if p == n or sp_ptr[unsafe_offset=Int(ptr[unsafe_offset=p])] == 1:
        idx = p
        return (10, NodeKind.Date, 1)

    var sep = ptr[unsafe_offset=p]
    if sep == Space:
        if p + 1 >= n or not (
            Byte(ord("0")) <= ptr[unsafe_offset=p + 1] <= Byte(ord("9"))
        ):
            idx = p
            return (10, NodeKind.Date, 1)
    elif sep != Byte(ord("T")) and sep != Byte(ord("t")):
        return (0, NodeKind.Empty, 0)

    var cur = p + 1
    if not _scan_time_from(ptr, n, cur):
        return (0, NodeKind.Empty, 0)

    if cur < n:
        var tz = ptr[unsafe_offset=cur]
        if tz == Byte(ord("Z")) or tz == Byte(ord("z")):
            cur += 1
        elif tz == Byte(ord("+")) or tz == Byte(ord("-")):
            if cur + 6 > n or ptr[unsafe_offset=cur + 3] != Byte(ord(":")):
                return (0, NodeKind.Empty, 0)
            var off_h = _dec_2digits(ptr, cur + 1)
            var off_m = _dec_2digits(ptr, cur + 4)
            if off_h < 0 or off_h > 23 or off_m < 0 or off_m > 59:
                return (0, NodeKind.Empty, 0)
            cur += 6

    if not _is_scalar_delim(ptr, sp_ptr, n, cur):
        return (0, NodeKind.Empty, 0)
    idx = cur
    return (cur - start, NodeKind.DateTime, 1)


@always_inline
def scan_and_classify_scalar(
    data: Span[Byte, _], mut idx: Int
) -> Tuple[Int, NodeKind, UInt8]:
    """Scan an unquoted scalar, classify its `NodeKind`, and fast-validate common forms.

    Returns `(scalar_len, kind, prevalidated_level)`:
    - `0`: requires `validate_scalar` in `Strict` mode
    - `1`: lexically pre-validated (`flags = 0`)
    - `2`: lexically pre-validated canonical plain decimal (`flags = NodeFlags.CANONICAL`)
    """
    var start = idx
    var n = len(data)
    var ptr = data.unsafe_ptr()
    var sp_ptr = _SCALAR_TABLE.unsafe_ptr()

    if idx < n:
        var b0 = ptr[unsafe_offset=idx]
        if b0 == Byte(ord("t")):
            if (
                idx + 4 <= n
                and bitcast[DType.uint32, 1](ptr.unsafe_load[width=4](idx))
                == UInt32(0x65757274)
                and _is_scalar_delim(ptr, sp_ptr, n, idx + 4)
            ):
                idx += 4
                return (4, NodeKind.Boolean, 1)
        elif b0 == Byte(ord("f")):
            if (
                idx + 5 <= n
                and bitcast[DType.uint32, 1](ptr.unsafe_load[width=4](idx))
                == UInt32(0x736C6166)
                and ptr[unsafe_offset=idx + 4] == Byte(ord("e"))
                and _is_scalar_delim(ptr, sp_ptr, n, idx + 5)
            ):
                idx += 5
                return (5, NodeKind.Boolean, 1)

        var dig_start = idx
        if b0 == Byte(ord("-")) or b0 == Byte(ord("+")):
            dig_start += 1
        if dig_start < n:
            var d0 = ptr[unsafe_offset=dig_start]
            if (d0 - Byte(ord("0"))) <= 9:
                var p = dig_start + 1
                while p < n and (ptr[unsafe_offset=p] - Byte(ord("0"))) <= 9:
                    p += 1
                var int_digits = p - dig_start
                var no_leading_zero = (int_digits == 1) or (
                    d0 != Byte(ord("0"))
                )
                if p == n:
                    idx = p
                    var pv: UInt8 = 2 if (
                        no_leading_zero and int_digits <= 18
                    ) else 0
                    return (p - start, NodeKind.Integer, pv)
                var next_b = ptr[unsafe_offset=p]
                var next_sp = sp_ptr[unsafe_offset=Int(next_b)]
                if next_sp == 1 or (next_sp == 6 and (p - start != 10)):
                    idx = p
                    var pv: UInt8 = 2 if (
                        no_leading_zero and int_digits <= 18
                    ) else 0
                    return (p - start, NodeKind.Integer, pv)
                if dig_start == start:
                    if int_digits == 4 and next_b == Byte(ord("-")):
                        var dt = _scan_date_or_datetime(
                            ptr, sp_ptr, n, start, idx
                        )
                        if dt[0] > 0:
                            return dt
                    elif int_digits == 2 and next_b == Byte(ord(":")):
                        var cur = start
                        if _scan_time_from(ptr, n, cur) and _is_scalar_delim(
                            ptr, sp_ptr, n, cur
                        ):
                            idx = cur
                            return (cur - start, NodeKind.Time, 1)
                if next_b == Byte(ord("_")) and d0 != Byte(ord("0")):
                    var up = p
                    var total_digits = int_digits
                    while (
                        up + 1 < n
                        and ptr[unsafe_offset=up] == Byte(ord("_"))
                        and (ptr[unsafe_offset=up + 1] - Byte(ord("0"))) <= 9
                    ):
                        up += 1
                        var seg_s = up
                        while (
                            up < n
                            and (ptr[unsafe_offset=up] - Byte(ord("0"))) <= 9
                        ):
                            up += 1
                        total_digits += up - seg_s
                    if up > p and _is_scalar_delim(ptr, sp_ptr, n, up):
                        idx = up
                        var pv: UInt8 = 1 if total_digits <= 18 else 0
                        return (up - start, NodeKind.Integer, pv)
                if next_b == Byte(ord(".")) and no_leading_zero:
                    var fp = p + 1
                    while (
                        fp < n and (ptr[unsafe_offset=fp] - Byte(ord("0"))) <= 9
                    ):
                        fp += 1
                    if fp > p + 1:
                        if _is_scalar_delim(ptr, sp_ptr, n, fp):
                            idx = fp
                            return (fp - start, NodeKind.Float, 2)
                        var fnext = ptr[unsafe_offset=fp]
                        if fnext == Byte(ord("e")) or fnext == Byte(ord("E")):
                            var ep = _scan_exponent_end(ptr, sp_ptr, n, fp)
                            if ep > 0:
                                idx = ep
                                return (ep - start, NodeKind.Float, 1)
                elif (
                    next_b == Byte(ord("e")) or next_b == Byte(ord("E"))
                ) and no_leading_zero:
                    var ep = _scan_exponent_end(ptr, sp_ptr, n, p)
                    if ep > 0:
                        idx = ep
                        return (ep - start, NodeKind.Float, 1)
                idx = p

    var dashes = 0
    var colons = 0
    var dots = 0
    var exponent = False
    var has_other = False

    while idx < n:
        var sb = ptr[unsafe_offset=idx]
        var sp = sp_ptr[unsafe_offset=Int(sb)]
        if sp == 0:
            idx += 1
            continue
        if sp == 1:
            break
        if sp == 2:
            dots += 1
            idx += 1
            continue
        if sp == 3:
            if idx > start:
                dashes += 1
            idx += 1
            continue
        if sp == 4:
            colons += 1
            idx += 1
            continue
        if sp == 5:
            exponent = True
            idx += 1
            continue
        if sp == 6:
            if (
                (idx - start == 10)
                and idx + 1 < n
                and (
                    Byte(ord("0"))
                    <= ptr[unsafe_offset=idx + 1]
                    <= Byte(ord("9"))
                )
            ):
                idx += 1
                continue
            break
        has_other = True
        idx += 1

    var s_len = idx - start
    if s_len <= 0:
        return (0, NodeKind.Empty, 0)

    if not has_other:
        var first = ptr[unsafe_offset=start]
        if not (
            (Byte(ord("0")) <= first <= Byte(ord("9")))
            or first == Byte(ord("+"))
            or first == Byte(ord("-"))
        ):
            return (s_len, NodeKind.Empty, 0)
        if dashes >= 2:
            if colons > 0:
                return (s_len, NodeKind.DateTime, 0)
            if dashes == 2 and s_len == 10:
                return (s_len, NodeKind.Date, 0)
        if colons > 0 and dashes == 0:
            return (s_len, NodeKind.Time, 0)
        if dots > 0 or exponent:
            return (s_len, NodeKind.Float, 0)
        return (s_len, NodeKind.Integer, 0)

    var k = classify_scalar(data, start, idx)
    return (s_len, k, 1 if k == NodeKind.Boolean else 0)


def classify_scalar(data: Span[Byte, _], start: Int, end: Int) -> NodeKind:
    """Classify an unquoted scalar literal from its raw byte slice."""
    var n = end - start
    if n <= 0:
        return NodeKind.Empty
    var ptr = data.unsafe_ptr().unsafe_offset(start)

    var first = ptr[unsafe_offset=0]
    if first == Byte(ord("t")) and n == 4:
        if bitcast[DType.uint32, 1](ptr.unsafe_load[width=4](0)) == UInt32(
            0x65757274
        ):
            return NodeKind.Boolean
    elif first == Byte(ord("f")) and n == 5:
        if bitcast[DType.uint32, 1](ptr.unsafe_load[width=4](0)) == UInt32(
            0x736C6166
        ) and ptr[unsafe_offset=4] == Byte(ord("e")):
            return NodeKind.Boolean
    elif (first == Byte(ord("n")) and n == 3) or (
        (first == Byte(ord("+")) or first == Byte(ord("-")))
        and n == 4
        and ptr[unsafe_offset=1] == Byte(ord("n"))
    ):
        return NodeKind.NaN
    elif (first == Byte(ord("i")) and n == 3) or (
        (first == Byte(ord("+")) or first == Byte(ord("-")))
        and n == 4
        and ptr[unsafe_offset=1] == Byte(ord("i"))
    ):
        return NodeKind.Inf

    if (
        first != Byte(ord("+"))
        and first != Byte(ord("-"))
        and not (Byte(ord("0")) <= first <= Byte(ord("9")))
    ):
        return NodeKind.Empty

    if (
        (first == Byte(ord("+")) or first == Byte(ord("-")))
        and n > 2
        and ptr[unsafe_offset=1] == Byte(ord("0"))
    ):
        var p = ptr[unsafe_offset=2]
        if (
            p == Byte(ord("x"))
            or p == Byte(ord("X"))
            or p == Byte(ord("b"))
            or p == Byte(ord("B"))
            or p == Byte(ord("o"))
            or p == Byte(ord("O"))
        ):
            return NodeKind.Empty

    if first == Byte(ord("0")) and n > 1:
        var p = ptr[unsafe_offset=1]
        if p == Byte(ord("X")) or p == Byte(ord("B")) or p == Byte(ord("O")):
            return NodeKind.Empty

    if n > 2 and first == Byte(ord("0")):
        var p = ptr[unsafe_offset=1]
        if p == Byte(ord("x")) or p == Byte(ord("b")) or p == Byte(ord("o")):
            return NodeKind.Integer

    var dashes = 0
    var colons = 0
    var dots = 0
    var exponent = False

    for i in range(n):
        var b = ptr[unsafe_offset=i]
        if b < 0x20 or b == 0x7F:
            return NodeKind.Empty
        if b == Byte(ord("-")):
            if i > 0:
                dashes += 1
        elif b == Byte(ord(":")):
            colons += 1
        elif b == Byte(ord(".")):
            dots += 1
        elif b == Byte(ord("e")) or b == Byte(ord("E")):
            exponent = True
        elif not (
            (Byte(ord("0")) <= b <= Byte(ord("9")))
            or b == Byte(ord("+"))
            or b == Byte(ord("_"))
            or b == Byte(ord("T"))
            or b == Byte(ord("t"))
            or b == Byte(ord("Z"))
            or b == Byte(ord("z"))
            or b == Byte(ord(" "))
        ):
            return NodeKind.Empty

    if dashes >= 2:
        if colons > 0:
            return NodeKind.DateTime
        if dashes == 2 and n == 10:
            return NodeKind.Date
    if colons > 0 and dashes == 0:
        return NodeKind.Time
    if dots > 0 or exponent:
        return NodeKind.Float
    return NodeKind.Integer
