# Mojo Guide & API Reference

`motoml` targets stable **Mojo `1.3.0`** (with optional **MAX `26.8.0`** for GPU acceleration via `motoml_gpu`). It uses a single flat-tape parser (`src/motoml/tape/`) and exposes `Toml` as a lightweight 32-byte value view parameterized by `Mode`.

For struct/enum/union reflection and TOML serialization, see [docs/serde-and-reflection.md](serde-and-reflection.md). For architecture and memory layout internals, see [DESIGN.md](../DESIGN.md).

---

## Installation & Requirements

- **Mojo**: `1.3.0` (`mojo = "1.3.*"`)
- **Optional GPU companion**: MAX `26.8.0` (`max-core`), documented in [docs/python-guide.md](python-guide.md#optional-max-gpu-acceleration-python--mojo)

Add `https://prefix.dev/mojo-forge` alongside `https://prefix.dev/max` and `https://prefix.dev/conda-forge` in your `pixi.toml`, then run:

```bash
pixi add motoml
```

To precompile from a local checkout:

```bash
pixi run package
```

See [docs/development.md](development.md) for building from source and running test suites.

---

## Parsing Modes & Lifetimes

Every parsing entry point accepts a compile-time `mode: Mode` parameter (defaulting to `Mode.Strict`):

- **`Mode.Strict` (default)**: Lazy zero-copy borrowing parser with full TOML 1.1 compliance (UTF-8, duplicate keys, escape rules, lexical/range scalar validation, `line:col` parse errors).
- **`Mode.Eager`**: Parses with `Mode.Strict` validation, then materializes decoded strings, keys, scalars, arrays, and temporals into compact owned storage so documents outlive the source buffer with O(1) scalar loads and array indexing.
- **`Mode.Trusted`**: Lazy zero-copy parser skipping parse-time validation for maximum throughput on trusted inputs (checked on demand via `take[T]()`).

> [!NOTE]
> In lazy modes (`Mode.Strict`, `Mode.Trusted`), `TomlDocument` borrows the input `StringSpan` — keep the source buffer (or `TomlFile`) alive while using the document. In `Mode.Eager`, the source buffer can be freed immediately after `parse_toml[Mode.Eager]` returns.

```mojo
from motoml import Mode, TomlDocument, parse_toml

def load_owned_config(var raw_toml: String) raises -> TomlDocument[Mode.Eager]:
    # Strict validation + materialized owned arena; `raw_toml` can be dropped immediately
    var doc = parse_toml[Mode.Eager](raw_toml)
    _ = raw_toml^
    return doc^

def main() raises:
    # Mode.Eager: document outlives the source buffer and string_span() always succeeds
    var eager_doc = load_owned_config(String('greeting = "hello\\nworld"\n'))
    if case .some(span) = eager_doc["greeting"].string_span():
        print(span)

    # Mode.Trusted: skips parse-time validation for maximum throughput on trusted inputs
    var trusted_doc = parse_toml[Mode.Trusted]("workers = 16\n")
    print("Workers:", trusted_doc["workers"].take[Int]())
```

### Skipping Leaf-Table Indexing in `Mode.Trusted`

When parsing trusted inputs where you only iterate entries and do not need O(1) random lookups on wide tables (`> 8` keys), pass `index_keys=False` to skip leaf-table hash indexing:

```mojo
var doc = parse_toml[Mode.Trusted, index_keys=False](raw_toml)
```

---

## Navigating & Reading Values

`motoml` exposes `TomlDocument`, `TomlFile`, `Toml`, `TomlTable`, and `TomlArray`. Lookups support missing-chain propagation, unchecked fast casts, and checked extraction:

```mojo
from motoml import Kind, parse_toml

def main() raises:
    var src = """
    title = "api-gateway"

    [server]
    host = "127.0.0.1"
    port = 8080

    [[routes]]
    path = "/health"
    auth = false

    [[routes]]
    path = "/v1/users"
    auth = true
    """

    # Default lazy Mode.Strict (borrows `src`, full TOML 1.1 validation)
    var doc = parse_toml(src)

    # Checked extraction (raises on missing key or kind mismatch)
    var title = doc["title"].take[String]()
    var port = doc["server"]["port"].take[Int]()

    # Unchecked fast cast (aborts on missing/mismatch)
    var host = doc["server"]["host"][Kind.String]
    print(title, host, port)

    # Safe lookups and missing-chain propagation
    if "server" in doc and doc["server"].get("port"):
        print("Server port is configured")
    if doc["missing"]["nested"][0].is_missing():
        print("Missing chains safely evaluate to KindTag.Missing")

    # Iterate arrays and table entries in document order
    for route in doc["routes"]:
        print("Route:", route["path"][Kind.String], "auth:", route["auth"][Kind.Boolean])

    for key, val in doc["server"].items():
        print(key, "->", val.kind())
```

### Unchecked Casts vs Checked Extraction

- **Unchecked casts** (`val[Kind.Integer]`, `val[Kind.Float]`, `val[Kind.Boolean]`, `val[Kind.String]`, `val[Kind.Str]`, `val[Kind.Date]`, `val[Kind.Time]`, `val[Kind.DateTime]`, `val[Kind.Table]`, `val[Kind.Array]`) **abort** if the node is missing or has a different kind.
- **Checked extraction** (`val.take[T]()` / `val.try_take[T]()`) raises (or returns `.Err(...)`) on missing keys, kind mismatches, and integer range overflows.
- **No implicit int-to-float coercion**: a TOML integer (e.g., `port = 8080`) fails `take[Float64]()`.

---

## Zero-Copy & Zero-Allocation APIs

Use borrowed `StringSpan` views and streaming `Writer` methods on hot paths to avoid heap-allocating `String` copies:

- **String values**:
  - `val[Kind.Str]` — zero-copy `StringSpan[origin]`. Safe on **all** strings in `Mode.Eager`, and on unescaped or literal strings in lazy modes; **aborts** on escaped strings in lazy modes.
  - `val.as_str()` — infallible zero-copy `StringSpan[origin]` in `Mode.Eager` only (equivalent to `val[Kind.Str]`).
  - `val.string_span()` — returns `Optional[StringSpan[origin]]` (`None` if missing, not a string, or escaped in lazy mode; always `Some` for strings in `Mode.Eager`).
  - `val.write_string_to(w)` — streams decoded UTF-8 bytes directly into any `Writer` without heap allocation.
- **Node keys**:
  - `val.key()` — decoded key as an owned `String`.
  - `val.key_str()` — infallible zero-copy `StringSpan[origin]` (`Mode.Eager` only).
  - `val.key_span()` — returns `Optional[StringSpan[origin]]` (`None` if missing or escaped in lazy mode).
  - `val.write_key_to(w)` — streams decoded key bytes directly into any `Writer` without heap allocation.
- **Document-order iterators**:
  - Arrays: `for elem in arr` yields `Toml` elements.
  - Table `(key, value)` pairs:
    - `items()` → `(String, Toml)`
    - `items_span()` → `(Optional[StringSpan[origin]], Toml)` (zero allocation)
    - `eager_items()` → `(StringSpan[origin], Toml)` (`Mode.Eager` only, zero allocation)
  - Table keys:
    - `keys()` → `String`
    - `keys_span()` → `Optional[StringSpan[origin]]` (zero allocation)
    - `eager_keys()` → `StringSpan[origin]` (`Mode.Eager` only, zero allocation)

---

## Exact Temporals (`Date`, `Time`, `Offset`, `DateTime`)

RFC 3339 / TOML 1.1 dates, times (with exact integer `nanosecond` precision), offsets, and offset/local datetimes map to `Equatable`, `TrivialRegisterPassable`, `Writable` structs:

| Type | Fields & Constructors |
|---|---|
| `Date` | `Date(year=..., month=..., day=...)` (keyword-only), `Date.from_string(v)` |
| `Time` | `Time(hour=..., minute=..., second=0, nanosecond=0)` (keyword-only), `Time.from_string(v)` |
| `Offset` | `Offset()` / `Offset.utc` / `Offset(hour=..., minute=..., positive=...)` (keyword-only), `Offset.from_string(v)` |
| `DateTime` | `DateTime(date=..., time=..., offset=..., is_local=...)` (`@fieldwise_init`), `DateTime.from_string(v)` |

```mojo
from motoml import Date, DateTime, Time, parse_toml

def main() raises:
    var src = """
    release_date = 2026-11-21
    cutoff_time = 14:30:00.125
    deployed_at = 2026-11-21T08:30:00-05:00
    """

    var doc = parse_toml(src)
    var d = doc["release_date"].take[Date]()
    var t = doc["cutoff_time"].take[Time]()
    var dt = doc["deployed_at"].take[DateTime]()

    print("Date:", String(d))
    print("Time nanoseconds:", t.nanosecond)
    print("Deployed:", String(dt))
```

---

## Memory-Mapped File Parsing (`parse_toml_file`)

`parse_toml_file` returns an owning `TomlFile[mode]` handle backed by a read-only `MappedFile`:

- In lazy modes (`Mode.Strict`, `Mode.Trusted`), `TomlFile` keeps the mapping alive and guarantees `doc` drops before the mapping is unmapped.
- In `Mode.Eager`, the document is materialized into owned storage and the file mapping is released immediately before `parse_toml_file` returns.

```mojo
from motoml import Kind, Mode, parse_toml_file

def main() raises:
    # Zero-copy memory-mapped file (borrows mmap until `cfg` drops)
    var cfg = parse_toml_file("config.toml")
    print(cfg["service"][Kind.String])

    # Stream `toml-test` tagged JSON to any Writer
    var json_out = String()
    cfg.to_json(json_out)
    print(json_out)

    # Eager mode materializes into owned storage and unmaps the file immediately
    var owned = parse_toml_file[Mode.Eager]("config.toml")
    print(owned["service"][Kind.String])
```

---

## Reusable Parser (`TomlParser`)

For tight parsing loops, reuse a `TomlParser` to retain internal tape, key-index, array-slot, escape-scratch, arena, and temporal buffers across calls:

```mojo
from motoml import Kind, Mode, TomlParser

def main() raises:
    var parser = TomlParser(capacity=64)

    var view1 = parser.parse[Mode.Strict]("port = 8080\n")
    print(view1["port"][Kind.Integer])
    # Finish using `view1` before parsing again with `parser`
    _ = view1

    var res = parser.try_parse[Mode.Eager]("name = \"worker\"\n")
    if res.is_ok():
        var view2 = res^.unsafe_take_value()
        print(view2["name"].as_str())
    else:
        print(res^.unsafe_take_error())
```

> [!IMPORTANT]
> `TomlParser.parse` and `TomlParser.try_parse` return a `Toml` view that borrows `parser` (and also borrows `data` in lazy modes). Finish using the returned view before calling `parser.parse` / `parser.try_parse` again.

---

## Non-Raising `Result` & Compile-Time (`comptime`) Parsing

`try_parse_toml`, `try_take`, and `try_to_toml` return a linear `Result[T, E]` (`union Result[...] (not Deinitable)` with cases `.Ok(T)` and `.Err(E)`). Because `Result` is linear, every value **must** be explicitly consumed with one of its methods:

| Method | Behavior |
|---|---|
| `is_ok()` / `is_err()` | Inspect the active case without consuming |
| `take()` | Consume and return `Ok(T)`, or raise `Err(E)` |
| `take_error()` | Consume and return `Err(E)`, or raise if `Ok` |
| `unsafe_take_value()` / `unsafe_take_error()` | Consume payload after checking `is_ok()` / `is_err()` |
| `unwrap_value()` / `unwrap_error()` | Consume payload or abort on the wrong case |
| `or_else(var default)` | Return `Ok(T)` or discard `Err` and return `default` |
| `as_optional()` | Convert to `Optional[T]`, discarding any `Err` |
| `forget()` | Drop a `Result` when `T` is `Deinitable` |
| `and_then(func)` / `map(func)` | Transform the `Ok` payload, preserving `Err` |

```mojo
from motoml import Kind, Mode, parse_toml, try_parse_toml

comptime EMBEDDED_CONFIG = """
[app]
name = "motoml"
workers = 4
"""

def main() raises:
    # 1. Parse and validate TOML at compile time
    comptime PARSED = try_parse_toml[Mode.Eager](EMBEDDED_CONFIG)
    var comptime_doc = materialize[PARSED]().take()
    print("Workers:", comptime_doc["app"]["workers"][Kind.Integer])

    # 2. Non-raising error handling with line:col diagnostics
    var res = try_parse_toml("port = 8080\nport = 9090\n")
    if res.is_ok():
        var doc = res^.unsafe_take_value()
        print("Port:", doc["port"][Kind.Integer])
    else:
        var err = res^.unsafe_take_error()
        print("Parse error:", err)  # includes `2:1` location

    # 3. Provide a fallback document on parse failure
    var defaults = parse_toml[Mode.Eager]("workers = 1\n")
    var cfg = try_parse_toml[Mode.Eager]("workers = [invalid").or_else(defaults^)
    print("Fallback workers:", cfg["workers"][Kind.Integer])
```

---

## Tagged JSON Streaming

Stream any document or subtree as `toml-test` tagged JSON directly to any `Writer`, or parse and convert in one step:

```mojo
from motoml import Mode, parse_toml, toml_to_tagged_json

def main() raises:
    var doc = parse_toml('port = 8080\n')
    var out = String()
    doc.to_json(out)
    print(out)

    # One-shot helper
    print(toml_to_tagged_json[Mode.Strict]('port = 8080\n'))
```

---

## `Toml` View & Extraction API

| Function / Method / Operator | Return Type | Description |
|---|---|---|
| `parse_toml[mode, *, index_keys](src)` | `TomlDocument` | Parse a `StringSpan` (raises with `line:col` on error; `index_keys=False` skips leaf-table hashing in `Mode.Trusted`) |
| `try_parse_toml[mode, *, index_keys](src)` | `Result[TomlDocument]` | Non-raising parse returning linear `Result` (supports `comptime` with `Mode.Eager`) |
| `parse_toml_file[mode](path)` | `TomlFile[mode]` | Memory-map and parse a file (unmaps immediately in `Mode.Eager`) |
| `TomlParser(capacity=0)` | `TomlParser` | Reusable parser retaining internal tape/arena buffers (`.parse(...)`, `.try_parse(...)`) |
| `toml_to_tagged_json[mode](content)` | `String` | One-shot parse and `toml-test` tagged JSON serialization |
| `val.kind()` | `KindTag` | Dynamic tag (`String`, `Integer`, `Float`, `Boolean`, `Date`, `Time`, `DateTime`, `Array`, `Table`, `Missing`) |
| `val.is_kind[Kind.X]()` | `Bool` | Compile-time parameterized kind check |
| `val.is_missing()` / `Bool(val)` | `Bool` | Check whether a key/index lookup succeeded |
| `val[key]` / `val[index]` | `Toml` | O(1) table lookup or O(1) array element lookup |
| `val.get(key)` / `val.get(index)` | `Optional[Toml]` | Safe lookup returning `None` if absent |
| `key in val` | `Bool` | Table key membership check |
| `len(val)` | `Int` | O(1) child count for tables and arrays |
| `val[Kind.String]` | `String` | Unchecked decoded string (aborts on missing/mismatch) |
| `val[Kind.Str]` / `val.as_str()` | `StringSpan[origin]` | Zero-copy borrowed UTF-8 span (`as_str()` in `Mode.Eager`; `Kind.Str` on all `Eager` or unescaped/literal lazy strings) |
| `val[Kind.Integer]` | `Int` | Unchecked `Int` (aborts on missing/mismatch) |
| `val[Kind.Float]` | `Float64` | Unchecked IEEE-754 `Float64` including `nan`/`inf`/`-inf` |
| `val[Kind.Boolean]` | `Bool` | Unchecked `Bool` |
| `val[Kind.Date]` / `Time` / `DateTime` | `Date` / `Time` / `DateTime` | Unchecked temporal value |
| `val[Kind.Table]` / `val[Kind.Array]` | `TomlTable` / `TomlArray` | Narrow view to typed table or array wrapper |
| `val.take[T]()` / `val.try_take[T]()` | `T` / `Result[T]` | Checked extraction into scalar, fixed-width int/float, `StringSpan`, temporal, `List`, `Array`, `Tuple`, `Set`, `Dict`, `Optional`, `OneOf`, `enum`, `union`, or struct `T` |
| `val.take[*Ts]()` | `Variant[*Ts]` | Ad-hoc multi-type extraction (for `Ts.length > 1`) |
| `to_toml(v)` / `write_toml(v, w)` / `try_to_toml(v)` | `String` / `None` / `Result[String]` | Serialize a struct, `Dict`, or table-valued `union` to TOML 1.1 |
| `val.string_span()` / `val.key_span()` | `Optional[StringSpan]` | Zero-copy borrowed UTF-8 span if contiguous (always available in `Mode.Eager`) |
| `val.key()` / `val.key_str()` | `String` / `StringSpan` | Decoded node key (`key_str()` zero-copy in `Mode.Eager`) |
| `val.write_string_to(w)` / `write_key_to(w)` | `None raises` | Stream decoded string or key directly to `Writer` without heap allocation |
| `val.items_span()` / `val.eager_items()` | Iterator | Zero-allocation table `(key_span, value)` iterators (`items()` also available) |
| `val.keys_span()` / `val.eager_keys()` | Iterator | Zero-allocation table key iterators (`keys()` also available) |
| `val.to_json(writer)` | `None raises` | Stream `toml-test` tagged JSON directly to any `Writer` |
