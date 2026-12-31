"""Fast IEEE-754 Float64 parser using Clinger + Eisel-Lemire + Mushtak-Lemire + SWAR 8-digit parsing.

Credits:
- William D. Clinger (1990), "How to Read Floating Point Numbers Accurately" (PLDI 1990).
- Michael Eisel & Daniel Lemire (2021), "Number Parsing at a Gigabyte per Second"
  (https://github.com/fastfloat/fast_float, Apache-2.0 / MIT).
- Noble Mushtak & Daniel Lemire (2022), "Fast Number Parsing Without Fallback"
  (https://arxiv.org/abs/2212.06644, simdjson Apache-2.0).
- Johnny Lee & Daniel Lemire, SWAR 8-digit ASCII decimal parsing (`parse_eight_digits_unrolled`).
"""

from std.bit import count_leading_zeros
from std.builtin.globals import global_constant
from std.memory import bitcast
from std.utils.numerics import inf

from .fast_float_tables import (
    LARGEST_POWER_OF_FIVE,
    POWER_OF_FIVE_128,
    POWER_OF_TEN_F64,
    SMALLEST_POWER_OF_FIVE,
)


@inline(.always)
def _is_4_digits(val: UInt32) -> Bool:
    """SWAR test: return True iff all 4 bytes in `val` are ASCII `'0'..'9'`."""
    var a = val + UInt32(0x46464646)
    var b = val - UInt32(0x30303030)
    return ((a | b) & UInt32(0x80808080)) == 0


@inline(.always)
def _parse_4_digits(val: UInt32) -> UInt64:
    """SWAR convert 4 little-endian ASCII digit bytes in `val` to `[0..9999]`.
    """
    var v = val - UInt32(0x30303030)
    v = (v * 10) + (v >> 8)
    var hi = UInt64(v & UInt32(0x000000FF))
    var lo = UInt64((v >> 16) & UInt32(0x000000FF))
    return hi * 100 + lo


@inline(.always)
def _is_8_digits(val: UInt64) -> Bool:
    """SWAR test: return True iff all 8 bytes in `val` are ASCII `'0'..'9'`."""
    var a = val + UInt64(0x4646464646464646)
    var b = val - UInt64(0x3030303030303030)
    return ((a | b) & UInt64(0x8080808080808080)) == 0


@inline(.always)
def _parse_8_digits(val: UInt64) -> UInt64:
    """SWAR convert 8 little-endian ASCII digit bytes in `val` to `[0..99999999]`.
    """
    var v = val - UInt64(0x3030303030303030)
    var mask = UInt64(0x000000FF000000FF)
    var mul1 = UInt64(0x000F424000000064)  # 100 + (1_000_000 << 32)
    var mul2 = UInt64(0x0000271000000001)  # 1 + (10_000 << 32)
    v = (v * 10) + (v >> 8)
    var v1 = (v & mask) * mul1
    var v2 = ((v >> 16) & mask) * mul2
    return ((v1 + v2) >> 32) & UInt64(0xFFFFFFFF)


@inline(.always)
def _bits_to_f64(bits: UInt64) -> Float64:
    return bitcast[DType.float64, 1](bits)


@inline(.always)
def _to_double(
    mantissa: UInt64, real_exponent: Int64, negative: Bool
) -> Float64:
    var bits = (mantissa & ((UInt64(1) << 52) - 1)) | (
        UInt64(real_exponent) << 52
    )
    if negative:
        bits |= UInt64(1) << 63
    return _bits_to_f64(bits)


@inline(.never)
def _eisel_lemire_f64(
    power: Int64, sig: UInt64, negative: Bool
) -> Tuple[Float64, Bool]:
    """Eisel-Lemire + Mushtak-Lemire 128-bit fallback (out-of-line to keep hot loops tiny).
    """
    if power < Int64(SMALLEST_POWER_OF_FIVE) or power > Int64(
        LARGEST_POWER_OF_FIVE
    ):
        return (0.0, False)

    var exponent: Int64 = (((152170 + 65536) * power) >> 16) + 1024 + 63
    var lz = Int(count_leading_zeros(sig))
    var i = sig << UInt64(lz)

    var index = 2 * Int(power - Int64(SMALLEST_POWER_OF_FIVE))
    ref p5 = global_constant[POWER_OF_FIVE_128]()
    var prod1 = UInt128(i) * UInt128(p5[index])
    var first_hi = UInt64(prod1 >> 64)
    var first_lo = UInt64(prod1)

    if (first_hi & 0x1FF) == 0x1FF:
        var prod2 = UInt128(i) * UInt128(p5[index + 1])
        var second_hi = UInt64(prod2 >> 64)
        first_lo += second_hi
        if second_hi > first_lo:
            first_hi += 1

    var upperbit = first_hi >> 63
    var mantissa = first_hi >> (upperbit + 9)
    lz += Int(1 ^ upperbit)

    var real_exponent = exponent - Int64(lz)
    if real_exponent <= 0:
        if -real_exponent + 1 >= 64:
            return (-0.0 if negative else 0.0, True)
        mantissa >>= UInt64(-real_exponent + 1)
        mantissa += mantissa & 1
        mantissa >>= 1
        real_exponent = Int64(0) if mantissa < (UInt64(1) << 52) else Int64(1)
        return (_to_double(mantissa, real_exponent, negative), True)

    if first_lo <= 1 and power >= -4 and power <= 23 and (mantissa & 3) == 1:
        if (mantissa << (upperbit + 9)) == first_hi:
            mantissa &= ~UInt64(1)

    mantissa += mantissa & 1
    mantissa >>= 1

    if mantissa >= (UInt64(1) << 53):
        mantissa = UInt64(1) << 52
        real_exponent += 1

    if real_exponent >= 2047:
        return (
            -inf[DType.float64]() if negative else inf[DType.float64](),
            True,
        )

    return (_to_double(mantissa, real_exponent, negative), True)


@inline(.always)
def compute_float64(
    power: Int64, sig: UInt64, negative: Bool
) -> Tuple[Float64, Bool]:
    """Convert `(-1)^negative * sig * 10^power` to IEEE-754 `Float64`.

    Returns `(value, True)` on exact conversion (including IEEE-754 overflow to
    `+/-inf` as permitted by TOML 1.1), or `(0.0, False)` if caller should fall
    back to `atof` (e.g. extreme exponent outside `[-342, 308]`).
    """
    # Fast path 1: Clinger's exact binary64 fast path.
    if -22 <= power and power <= 22 and sig <= UInt64(9007199254740991):
        var d = Float64(sig)
        ref pow10 = global_constant[POWER_OF_TEN_F64]()
        if power < 0:
            d = d / pow10[Int(-power)]
        else:
            d = d * pow10[Int(power)]
        return (-d if negative else d, True)

    if sig == 0:
        return (-0.0 if negative else 0.0, True)

    # Fast path 2: out-of-line Eisel-Lemire + Mushtak-Lemire 128-bit conversion.
    return _eisel_lemire_f64(power, sig, negative)
