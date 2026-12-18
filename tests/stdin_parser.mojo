from motoml import toml_to_tagged_json, Mode
from std.io.io import _FDOpen
from std.sys import stdin


def main() raises:
    var in_str = String()
    with _FDOpen["r"](stdin) as stdh:
        while True:
            try:
                var content = stdh.readline()
                in_str.write(content, "\n")
            except:
                break

    var json = toml_to_tagged_json[Mode.Strict](in_str)
    print(json)
