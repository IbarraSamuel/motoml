"""Standalone isolated `.mojoc` consumer smoke test for motoml."""

from std.testing import TestSuite, assert_equal, assert_true

from motoml import Kind, Mode, parse_toml, to_toml


@fieldwise_init
struct _ConfigDto(Copyable):
    var name: String
    var port: Int
    var enabled: Bool


def test_mojoc_consumer_parse_and_serde() raises:
    var src = """
    name = "perno"
    port = 8080
    enabled = true
    """
    var d_strict = parse_toml[Mode.Strict](src)
    assert_equal(d_strict["name"][Kind.String], "perno")
    assert_equal(d_strict["port"][Kind.Integer], 8080)
    assert_true(d_strict["enabled"][Kind.Boolean])

    var d_eager = parse_toml[Mode.Eager](src)
    var dto = d_eager.take[_ConfigDto]()
    assert_equal(dto.name, "perno")
    assert_equal(dto.port, 8080)
    assert_true(dto.enabled)

    var serialized = to_toml(dto)
    var roundtrip = parse_toml[Mode.Strict](serialized)
    assert_equal(roundtrip["name"][Kind.String], "perno")
    assert_equal(roundtrip["port"][Kind.Integer], 8080)
    assert_true(roundtrip["enabled"][Kind.Boolean])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
