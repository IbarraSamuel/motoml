# motoml

Fast, spec-compliant TOML 1.1 parser, lazy document viewer, and serializer for **Mojo** and **Python**, with optional MAX GPU acceleration.

## Why `motoml`?

- **Spec-compliant TOML 1.1**: Passes all 712 official `toml-test` 1.1.0 test cases (218 valid + 494 invalid).
- **High speed**: Parses real-world configs at ~1–2.5 GB/s on CPU, with optional GPU batch parsing via MAX.
- **First-class Mojo & Python support**: Use natively in Mojo (`1.3.0`) or as a drop-in `tomllib` replacement and TOML serializer in Python (`3.13+`).
- **Typed Mojo configuration**: Deserialize TOML directly into Mojo structs, enums, and unions with `take[T]()`, and serialize back with `to_toml()`.
- **Zero-copy & lazy access**: Memory-map files (`parse_toml_file` / `parse_file`) and read only the keys you need without loading everything upfront.

---

## Installation

### Python (`>= 3.13`)

```bash
# CPU-only (installs mojo-compiler automatically)
pip install motoml

# With uv
uv add motoml

# Optional MAX GPU acceleration
pip install "motoml[max]"
```

### Mojo (`1.3.0`, via Pixi)

`motoml` is published on `https://prefix.dev/mojo-forge` for Linux (`x86_64`, `aarch64`) and macOS (`arm64`). Add the channel alongside `https://prefix.dev/max` and `https://prefix.dev/conda-forge`:

```toml
[workspace]
channels = [
    "https://prefix.dev/mojo-forge",
    "https://prefix.dev/max",
    "https://prefix.dev/conda-forge",
]
```

Then install the package:

```bash
pixi add motoml
```

To build or run tests from source, see [docs/development.md](docs/development.md).

---

## Quickstart

### Mojo

```mojo
from std.collections import List, Optional
from motoml import parse_toml, to_toml

struct ServerConfig(Movable):
    var host: String
    var port: Int
    var tls: Optional[Bool]

struct AppConfig(Movable):
    var title: String
    var tags: List[String]
    var server: ServerConfig

def main() raises:
    var raw = """
    title = "api-gateway"
    tags = ["edge", "prod"]

    [server]
    host = "127.0.0.1"
    port = 8080
    """

    var doc = parse_toml(raw)

    # Read individual values safely
    var title = doc["title"].take[String]()
    if doc["server"].get("port"):
        print(title, "on port", doc["server"]["port"].take[Int]())

    # Or deserialize into a struct and serialize back to TOML 1.1
    var cfg = doc.take[AppConfig]()
    print(to_toml(cfg))
```

### Python

```python
import motoml

raw = """
title = "api-gateway"

[server]
host = "127.0.0.1"
port = 8080
"""

# Drop-in replacement for stdlib `tomllib` (also supports bytes/bytearray)
data = motoml.loads(raw)
print(data["server"]["port"])  # 8080

# Lazy view (reads only the keys you touch; use `parse_file` for mmap files)
doc = motoml.parse(raw)
print(doc["server"]["host"])  # "127.0.0.1"

# Serialize back to spec-compliant TOML 1.1
text = motoml.dumps({"server": {"host": "127.0.0.1", "port": 8080}})
print(text)
```

---

## Parsing Modes at a Glance

In Mojo, `parse_toml` defaults to `Mode.Strict`, and you can choose between three modes depending on lifetime and speed needs:

| Mode | Validation | Source Lifetime | Best For |
|---|---|---|---|
| `Mode.Strict` *(default)* | Full TOML 1.1 | Borrows the input string or file | Most configs, untrusted inputs, and one-shot reads |
| `Mode.Eager` | Full TOML 1.1 | Owns a self-contained copy | Returning parsed documents, repeated reads, or `comptime` parsing |
| `Mode.Trusted` | Skipped at parse time (checked on `take[T]()`) | Borrows the input string or file | Maximum throughput on already-validated inputs |

See [Parsing Modes & Lifetimes](docs/mojo-guide.md#parsing-modes--lifetimes) for details and lifetime examples.

---

## Performance Highlights

Measured with Mojo `1.3.0` on Apple Silicon (macOS):

- **~1.5 GB/s** on real-world lockfiles and **~1.0 GB/s** on real-world config files (`Mode.Strict`)
- **2.5–3.0 GB/s** on plain string corpora (`Mode.Strict` / `Mode.Trusted`)
- **8.5–12.75 ns** per lookup + integer read on a 4,000-key table
- **140 ns** per `parse_toml` + `take[Struct]()` call (`Mode.Strict`)

See [docs/benchmarks.md](docs/benchmarks.md) for full tables and tuning tips, and [DESIGN.md](DESIGN.md) for architecture and algorithm details.

---

## Documentation

| Guide | Contents |
|---|---|
| [Mojo Guide](docs/mojo-guide.md) | Parsing modes, lifetimes, views, zero-copy APIs, temporals, `TomlParser`, `Result`, `comptime`, and full API table |
| [Serde & Reflection](docs/serde-and-reflection.md) | Struct/enum/union deserialization, `OneOf`, `toml_attr` annotations, and `to_toml` / `write_toml` serialization |
| [Python & GPU Guide](docs/python-guide.md) | `tomllib`-compatible API, lazy `TomlDocument` / `TomlView`, `dumps`, validation, and optional MAX GPU acceleration |
| [Benchmarks](docs/benchmarks.md) | Full 1 MB throughput tables, access/reflection latencies, benchmark commands, and tuning tips |
| [Development](docs/development.md) | Repository layout, building from source, Mojo/Python test suites, fuzzing, sanitizers, and releasing |
| [Design & Architecture](DESIGN.md) | Internal memory layout, SIMD/float algorithms, safety invariants, and sanitizer verification |

---

## AI Coding Agents

If you use an AI coding agent with `motoml`:

- [AGENTS.md](AGENTS.md) — Repository rules, architecture boundaries, Mojo `1.3.0` conventions, invariants, and test commands for agents contributing to `motoml`.
- [CLAUDE.md](CLAUDE.md) — Entry point for Claude Code pointing to `AGENTS.md` and the usage guide.
- [docs/agent-usage-guide.md](docs/agent-usage-guide.md) — Compact API selection matrix, copy-paste recipes, and common pitfalls for agents writing Mojo or Python code that uses `motoml`.

---

## Acknowledgments & License

`motoml` builds on permissively licensed algorithms and ideas from projects including `simdjson`/`simdutf`, `fast_float`, `Dragonbox`, `EmberJson`, `Glaze`, `sonic-rs`, `yyjson`/`jeaiii`, and `toml-test`. See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for full attributions.

Licensed under the [Apache 2.0 License](LICENSE).
