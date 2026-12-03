"""High-throughput zero-allocation integer (`itoa`) and IEEE-754 float formatters.

Credits:
- Two-digit lookup table (`00..99`) integer formatting technique popularized by
  Andrei Alexandrescu ("Three Optimization Tips for C++") and `itoa` / `yyjson`.
- Multiply-shift 8-digit division-free splitting adapted from `yyjson`
  (YaoYuan, MIT) / James Anhalt's `jeaiii` algorithm.
- Shortest round-trip binary-to-decimal float conversion uses the Dragonbox
  algorithm by Junekey Jeon (https://github.com/jk-jeon/dragonbox, Apache-2.0 /
  BSL-1.0) via Mojo stdlib's `std.builtin._format_float._to_decimal` / `cache_f64`.
"""

from std.builtin._format_float import _to_decimal, cache_f64
from std.builtin.globals import global_constant
from std.collections import Array
from std.math import isinf, isnan
from std.memory import ImmPointer, MutPointer
from std.utils.numerics import FPUtils

comptime _DIGIT_PAIRS: StaticString = (
    "00010203040506070809"
    "10111213141516171819"
    "20212223242526272829"
    "30313233343536373839"
    "40414243444546474849"
    "50515253545556575859"
    "60616263646566676869"
    "70717273747576777879"
    "80818283848586878889"
    "90919293949596979899"
)

comptime MAX_INT_BYTES: Int = 24
comptime MAX_FLOAT_BYTES: Int = 40


@inline(.always)
def _store_2(
    dst: MutPointer[Byte, _], off: Int, lut: ImmPointer[Byte, _], idx: Int
):
    dst.unsafe_store[width=2](off, lut.unsafe_load[width=2](idx))


@inline(.always)
def _write_u32_digits_rev(
    val: UInt32, dst_end: MutPointer[Byte, _], lut: ImmPointer[Byte, _]
) -> Int:
    """Write `val` (> 0) digits backward ending at `dst_end`; return digit count.
    """
    var pos = 0
    var v = val
    while v >= 100:
        var q = v // 100
        var r = Int(v - q * 100) * 2
        v = q
        pos -= 2
        _store_2(dst_end, pos, lut, r)
    if v >= 10:
        pos -= 2
        _store_2(dst_end, pos, lut, Int(v) * 2)
    else:
        pos -= 1
        dst_end[unsafe_offset=pos] = Byte(ord("0")) + Byte(v)
    return -pos


@inline(.always)
def _write_8_digits(
    val: UInt32, dst: MutPointer[Byte, _], lut: ImmPointer[Byte, _]
):
    """Write exactly 8 zero-padded decimal digits of `val` (< 10^8) to `dst[0..8]`.
    """
    var aa = (UInt64(val) * UInt64(3518437209)) >> 45
    var bb = UInt64(val) - aa * 10000
    var a1 = (aa * 5243) >> 19
    var a2 = aa - a1 * 100
    var b1 = (bb * 5243) >> 19
    var b2 = bb - b1 * 100
    _store_2(dst, 0, lut, Int(a1) * 2)
    _store_2(dst, 2, lut, Int(a2) * 2)
    _store_2(dst, 4, lut, Int(b1) * 2)
    _store_2(dst, 6, lut, Int(b2) * 2)


@inline(.always)
def _format_u64_to_tmp(
    val: UInt64, tptr: MutPointer[Byte, _], lut: ImmPointer[Byte, _]
) -> Int:
    """Format `val` backward into `tptr[..24]` and return start offset in `[0..24)`.
    """
    if val < 100_000_000:
        var n = _write_u32_digits_rev(UInt32(val), tptr.unsafe_offset(24), lut)
        return 24 - n
    var hi = val // 100_000_000
    var lo = UInt32(val - hi * 100_000_000)
    _write_8_digits(lo, tptr.unsafe_offset(16), lut)
    if hi < 100_000_000:
        var n = _write_u32_digits_rev(UInt32(hi), tptr.unsafe_offset(16), lut)
        return 16 - n
    var hi2 = hi // 100_000_000
    var mid = UInt32(hi - hi2 * 100_000_000)
    _write_8_digits(mid, tptr.unsafe_offset(8), lut)
    var n = _write_u32_digits_rev(UInt32(hi2), tptr.unsafe_offset(8), lut)
    return 8 - n


@inline(.always)
def format_u64(val: UInt64, dst: MutPointer[Byte, _]) -> Int:
    """Format `val` as ASCII decimal into `dst` (capacity >= 24) and return byte count.
    """
    if val < 10:
        dst[unsafe_offset=0] = Byte(ord("0")) + Byte(val)
        return 1
    var lut = _DIGIT_PAIRS.unsafe_ptr()
    if val < 100:
        _store_2(dst, 0, lut, Int(val) * 2)
        return 2

    # 40-byte stack buffer gives 16 bytes of safe tail slack for fixed-width SIMD copy.
    var tmp = Array[Byte, 40](uninitialized=True)
    var tptr = tmp.unsafe_ptr()
    var pos = _format_u64_to_tmp(val, tptr, lut)
    var n = 24 - pos
    var src = tptr.unsafe_offset(pos)
    if n <= 8:
        dst.unsafe_store[width=8](0, src.unsafe_load[width=8](0))
    elif n <= 16:
        dst.unsafe_store[width=16](0, src.unsafe_load[width=16](0))
    else:
        dst.unsafe_store[width=16](0, src.unsafe_load[width=16](0))
        dst.unsafe_store[width=4](16, src.unsafe_load[width=4](16))
    return n


@inline(.always)
def format_i64(val: Int64, dst: MutPointer[Byte, _]) -> Int:
    """Format signed `val` as ASCII decimal into `dst` (capacity >= 24) and return byte count.
    """
    if val < 0:
        dst[unsafe_offset=0] = Byte(ord("-"))
        var mag = UInt64(0) - UInt64(val)
        return 1 + format_u64(mag, dst.unsafe_offset(1))
    return format_u64(UInt64(val), dst)


@inline(.always)
def _rotr64(n: UInt64, r: UInt64) -> UInt64:
    var m = r & 63
    return (n >> m) | (n << ((64 - m) & 63))


@inline(.always)
def _remove_trailing_zeros_u64(mut sig: UInt64, mut exp: Int):
    """Branchless trailing-zero removal by Junekey Jeon (Dragonbox)."""
    var r = _rotr64(sig * UInt64(28999941890838049), 8)
    var b = r < UInt64(184467440738)
    var s = Int(b)
    if b:
        sig = r

    r = _rotr64(sig * UInt64(182622766329724561), 4)
    b = r < UInt64(1844674407370956)
    s = s * 2 + Int(b)
    if b:
        sig = r

    r = _rotr64(sig * UInt64(10330176681277348905), 2)
    b = r < UInt64(184467440737095517)
    s = s * 2 + Int(b)
    if b:
        sig = r

    r = _rotr64(sig * UInt64(14757395258967641293), 1)
    b = r < UInt64(1844674407370955162)
    s = s * 2 + Int(b)
    if b:
        sig = r

    exp += s


@inline(.always)
def _umul128_hi(x: UInt64, y: UInt64) -> UInt64:
    return UInt64((UInt128(x) * UInt128(y)) >> 64)


@inline(.always)
def _compute_mul_parity_f64(
    two_f: UInt64, cache: UInt128, beta: Int
) -> Tuple[Bool, Bool]:
    var c_hi = UInt64(cache >> 64)
    var c_lo = UInt64(cache)
    var hl = UInt128(two_f) * UInt128(c_lo)
    var r_hi = two_f * c_hi + UInt64(hl >> 64)
    var r_lo = UInt64(hl)
    var b = UInt64(beta)
    var parity = ((r_hi >> (64 - b)) & 1) != 0
    var is_int = ((r_hi << b) | (r_lo >> (64 - b))) == 0
    return (parity, is_int)


@inline(.always)
def _to_decimal_f64_fast(mut sig: UInt64, mut exp: Int):
    """Native UInt128 Dragonbox binary64-to-decimal (Junekey Jeon, Apache-2.0).

    Uses hardware 64x64->128 multiply (`mul` + `umulh`) against Mojo stdlib's
    `global_constant[cache_f64]()` table, avoiding 32-bit emulation overhead.
    """
    var two_fc = sig << 1
    var binary_exp = exp
    ref table = global_constant[cache_f64]()

    if binary_exp != 0:
        binary_exp += -1023 - 52
        if two_fc == 0:
            # Shorter-interval boundary case (exact power of 2).
            var minus_k = (binary_exp * 631305 - 261663) >> 21
            var beta = binary_exp + ((minus_k * -1741647) >> 19)
            var cache_index = -minus_k - (-292)
            var c_hi = UInt64(table[cache_index] >> 64)
            var shift = UInt64(64 - 52 - 1 - beta)
            var xi = (c_hi - (c_hi >> 54)) >> shift
            var zi = (c_hi + (c_hi >> 53)) >> shift
            if not (binary_exp >= -54 and binary_exp <= 2):
                xi += 1
            sig = _umul128_hi(zi, UInt64(1844674407370955162))
            if sig * 10 >= xi:
                exp = minus_k + 1
                _remove_trailing_zeros_u64(sig, exp)
                return
            # Delegate rare shorter-interval round-up fallback to stdlib exact impl.
            var orig_sig = UInt64(0)
            var orig_exp = exp
            _to_decimal[DType.float64](orig_sig, orig_exp)
            sig = orig_sig
            exp = orig_exp
            return
        two_fc |= UInt64(1) << 53
    else:
        binary_exp = -1022 - 52

    var include_endpoints = (two_fc & 2) == 0

    # Step 1: Schubfach/Dragonbox multiplier calculation (kappa = 2, min_k = -292).
    var minus_k = ((binary_exp * 315653) >> 20) - 2
    var beta = binary_exp + ((-minus_k * 1741647) >> 19)
    var cache_index = -minus_k + 292
    var cache = table[cache_index]
    var c_hi = UInt64(cache >> 64)
    var c_lo = UInt64(cache)

    var deltai = c_hi >> UInt64(63 - beta)
    var u = (two_fc | 1) << UInt64(beta)
    var mul192 = UInt128(u) * UInt128(c_hi) + UInt128(_umul128_hi(u, c_lo))
    var z_int = UInt64(mul192 >> 64)
    var z_is_int = UInt64(mul192) == 0

    # Step 2: Divide by 10^(kappa+1) = 1000 via magic multiply.
    sig = _umul128_hi(z_int, UInt64(4722366482869645214)) >> 8
    var r = z_int - 1000 * sig

    if r < deltai:
        if r == 0 and z_is_int and not include_endpoints:
            sig -= 1
            r = 1000
        else:
            exp = minus_k + 3
            _remove_trailing_zeros_u64(sig, exp)
            return
    elif r == deltai:
        var parity, is_int = _compute_mul_parity_f64(two_fc - 1, cache, beta)
        if parity or (is_int and include_endpoints):
            exp = minus_k + 3
            _remove_trailing_zeros_u64(sig, exp)
            return

    # Step 3: Smaller divisor (10^kappa = 100, magic = 656).
    sig *= 10
    var dist = r - (deltai >> 1) + 50
    var approx_y_parity = ((dist ^ 50) & 1) != 0
    var prod = UInt32(dist) * UInt32(656)
    var divisible = (prod & UInt32(0xFFFF)) < UInt32(656)
    sig += UInt64(prod >> 16)

    if divisible:
        var parity, is_int = _compute_mul_parity_f64(two_fc, cache, beta)
        if parity != approx_y_parity:
            sig -= 1
        elif is_int and (sig & 1) != 0:
            sig -= 1

    exp = minus_k + 2


@inline(.always)
def format_float_toml[
    dtype: DType
](val: Scalar[dtype], dst: MutPointer[Byte, _]) -> Int where (
    dtype == DType.float64 or dtype == DType.float32
):
    """Format `Float64`/`Float32` into `dst` (capacity >= 40) using native UInt128 Dragonbox.

    Emits shortest round-trip TOML 1.1 decimal text (`nan`, `inf`, `-inf` for
    non-finite values, always with decimal point or exponent for finite values).
    """
    if isnan(val):
        dst[unsafe_offset=0] = Byte(ord("n"))
        dst[unsafe_offset=1] = Byte(ord("a"))
        dst[unsafe_offset=2] = Byte(ord("n"))
        return 3
    if isinf(val):
        if val < 0:
            dst[unsafe_offset=0] = Byte(ord("-"))
            dst[unsafe_offset=1] = Byte(ord("i"))
            dst[unsafe_offset=2] = Byte(ord("n"))
            dst[unsafe_offset=3] = Byte(ord("f"))
            return 4
        dst[unsafe_offset=0] = Byte(ord("i"))
        dst[unsafe_offset=1] = Byte(ord("n"))
        dst[unsafe_offset=2] = Byte(ord("f"))
        return 3

    var sig = FPUtils.get_mantissa_uint(val)
    var exp = Int(FPUtils.get_exponent_biased(val))
    var sign = FPUtils.get_sign(val)

    var out = 0
    if sign:
        dst[unsafe_offset=0] = Byte(ord("-"))
        out = 1

    if sig == 0 and exp == 0:
        dst[unsafe_offset=out] = Byte(ord("0"))
        dst[unsafe_offset=out + 1] = Byte(ord("."))
        dst[unsafe_offset=out + 2] = Byte(ord("0"))
        return out + 3

    var sig_u64: UInt64
    comptime if dtype == DType.float64:
        sig_u64 = UInt64(sig)
        _to_decimal_f64_fast(sig_u64, exp)
    else:
        _to_decimal[dtype](sig, exp)
        sig_u64 = UInt64(sig)

    # Convert decimal significand `sig_u64` into ASCII digits using 8-digit UInt32 chunks.
    # 40-byte buffer gives 16 bytes of safe tail slack for fixed-width SIMD copies.
    var d_buf = Array[Byte, 40](uninitialized=True)
    var d_ptr = d_buf.unsafe_ptr()
    var lut = _DIGIT_PAIRS.unsafe_ptr()
    var d_pos = _format_u64_to_tmp(sig_u64, d_ptr, lut)

    var ndigits = 24 - d_pos
    var digits = d_ptr.unsafe_offset(d_pos)
    var sci_exp = exp + ndigits - 1

    # Match shortest decimal style: scientific if < 1e-4 or >= 1e16.
    if sci_exp < -4 or sci_exp > 15:
        dst[unsafe_offset=out] = digits[unsafe_offset=0]
        out += 1
        if ndigits > 1:
            dst[unsafe_offset=out] = Byte(ord("."))
            out += 1
            dst.unsafe_store[width=16](out, digits.unsafe_load[width=16](1))
            out += ndigits - 1

        dst[unsafe_offset=out] = Byte(ord("e"))
        var abs_e: Int
        if sci_exp < 0:
            dst[unsafe_offset=out + 1] = Byte(ord("-"))
            abs_e = -sci_exp
        else:
            dst[unsafe_offset=out + 1] = Byte(ord("+"))
            abs_e = sci_exp
        out += 2

        if abs_e >= 100:
            var h = abs_e // 100
            var rem = (abs_e - h * 100) * 2
            dst[unsafe_offset=out] = Byte(ord("0") + h)
            _store_2(dst, out + 1, lut, rem)
            return out + 3
        _store_2(dst, out, lut, abs_e * 2)
        return out + 2

    if sci_exp < 0:
        # 0.00...<digits>
        dst[unsafe_offset=out] = Byte(ord("0"))
        dst[unsafe_offset=out + 1] = Byte(ord("."))
        out += 2
        var z = -sci_exp - 1
        for _ in range(z):
            dst[unsafe_offset=out] = Byte(ord("0"))
            out += 1
        dst.unsafe_store[width=16](out, digits.unsafe_load[width=16](0))
        if ndigits > 16:
            dst[unsafe_offset=out + 16] = digits[unsafe_offset=16]
        return out + ndigits

    if exp >= 0:
        # Integer-valued float: <digits><exp zeros>.0
        dst.unsafe_store[width=16](out, digits.unsafe_load[width=16](0))
        if ndigits > 16:
            dst[unsafe_offset=out + 16] = digits[unsafe_offset=16]
        out += ndigits
        for _ in range(exp):
            dst[unsafe_offset=out] = Byte(ord("0"))
            out += 1
        dst[unsafe_offset=out] = Byte(ord("."))
        dst[unsafe_offset=out + 1] = Byte(ord("0"))
        return out + 2

    # Decimal point falls inside `digits`: int_len = sci_exp + 1 (1..15), frac_len = -exp (1..16).
    var int_len = sci_exp + 1
    var frac_len = ndigits - int_len
    dst.unsafe_store[width=16](out, digits.unsafe_load[width=16](0))
    out += int_len
    dst[unsafe_offset=out] = Byte(ord("."))
    out += 1
    dst.unsafe_store[width=16](out, digits.unsafe_load[width=16](int_len))
    return out + frac_len
