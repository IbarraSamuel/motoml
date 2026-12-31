# Agent Usage Guide for `motoml`

Compact, high-density reference for AI coding agents writing **Mojo `1.3.0`** or **Python `>=3.13`** code that uses `motoml` (v`1.3.3`).

---

## API Selection Matrix

| Task | Mojo API (`from motoml import ...`) | Python API (`import motoml`) |
|---|---|---|
| Parse TOML string (strict, default) | `parse_toml(src)` | `motoml.loads(src)` (dict) or `motoml.parse(src)` (lazy) |
| Parse TOML file (mmap) | `parse_toml_file(path)` | `motoml.load_file(path)` (dict) or `motoml.parse_file(path)` (lazy) |
| Return document after dropping source string | `parse_toml[Mode.Eager](src)` | `motoml.parse(src)` (always owns `Mode.Eager` arena) |
| Fast parse of trusted/pre-validated TOML | `parse_toml[Mode.Trusted](src)` (or `index_keys=False`) | `motoml.loads(src, mode="trusted")` |
| Deserialize into typed struct / enum / union | `doc.take[Config]()` / `doc.try_take[Config]()` | *(use `loads()` + your own dataclass/pydantic)* |
| Serialize struct / dict / table-union to TOML 1.1 | `to_toml(val)` / `write_toml(val, writer)` / `try_to_toml(val)` | `motoml.dumps(mapping)` / `motoml.dump(mapping, fp)` |
| Parse & validate at compile time | `comptime R = try_parse_toml[Mode.Eager](SRC)` | N/A |
| Non-raising parse with `line:col` error | `try_parse_toml(src)` → linear `Result` | catch `motoml.TOMLDecodeError` |
| Parse many strings in a tight loop | reuse `TomlParser` (`.parse` / `.try_parse`) | `motoml.loads(...)` or `GpuTomlParser.parse_batch(...)` |
| Validate TOML without keeping a dict/view | `try_parse_toml(src)` (consume `Result`) | `motoml.validate(src)` |
| Emit `toml-test` tagged JSON | `doc.to_json(writer)` / `toml_to_tagged_json(src)` | `doc.to_json()` / `motoml.to_tagged_json(src)` |
| GPU-accelerated batch parse (`motoml[max]` / `motoml_gpu`) | `GpuTomlParser.parse_batch_eager(docs)` | `if motoml.has_gpu(): GpuTomlParser().parse_batch(docs)` |

---

## Exact Imports & Symbol Inventory

### Mojo Core (`src/motoml/__init__.mojo`)

```mojo
from motoml import (
    Mode,                       # Mode.Strict, Mode.Eager, Mode.Trusted
    parse_toml,                 # raises -> TomlDocument
    try_parse_toml,             # -> Result[TomlDocument] (linear)
    parse_toml_file,            # raises -> TomlFile[mode]
    toml_to_tagged_json,        # raises -> String
    TomlFile, TomlParser, TomlDocument,
    Result,                     # linear union (not Deinitable): .Ok / .Err
    Kind, KindTag, _Kind,       # String, Str, Integer, Float, Boolean, Date, Time, DateTime, Array, Table, Missing
    Toml, TomlTable, TomlArray,
    TomlIter, TomlItemIter, TomlKeyIter,
    TomlSpanItemIter, TomlSpanKeyIter,
    TomlStrItemIter, TomlStrKeyIter,
    Date, Time, Offset, DateTime,
    OneOf,                      # reflectable Variant wrapper for struct fields
    CaseStyle, toml_attr,       # @__annotation schema customization
    to_toml, write_toml, try_to_toml,
)
```

### Mojo GPU Companion (`gpu/__init__.mojo`, precompiled as `motoml_gpu.mojoc`)

```mojo
from motoml_gpu import (
    DEFAULT_MIN_GPU_BYTES,      # 512 * 1024
    GpuTomlParser,              # warmup, try_parse, parse, parse_file, parse_batch_eager
    parse_toml_gpu,
    toml_to_tagged_json_gpu,
)
```

### Python (`python/motoml/__init__.py` `__all__`)

`loads`, `load`, `load_file`, `parse`, `parse_file`, `validate`, `to_tagged_json`, `dumps`, `dump`, `has_gpu`, `GpuTomlParser`, `TomlDocument`, `TomlView`, `TOMLDecodeError`, `ParseMode`, `__version__`.

---

## Copy-Paste Mojo `1.3.0` Recipes

### 1. Parse & Read Values

```mojo
from motoml import Kind, parse_toml

def main() raises:
    var doc = parse_toml('[server]\nhost = "127.0.0.1"\nport = 8080\n')
    var port = doc["server"]["port"].take[Int]()        # checked (raises)
    var host = doc["server"]["host"][Kind.String]       # unchecked (aborts on mismatch)
    if "server" in doc and doc["server"].get("port"):
        print(host, port)
    if doc["missing"]["nested"][0].is_missing():
        print("missing chain safe")
    for k, v in doc["server"].items():
        print(k, v.kind())
```

### 2. Struct Reflection, `toml_attr` & `to_toml` / `write_toml`

```mojo
from std.collections import Dict, List
from motoml import parse_toml, to_toml, toml_attr, write_toml

@__annotation(toml_attr.kebab_case)
enum LogLevel(Copyable, Writable):
    case debug
    case warn_only

@__annotation(toml_attr.kebab_case, toml_attr.deny_unknown_fields)
@fieldwise_init
struct Config(Movable):
    var service_name: String
    @__annotation(toml_attr.default(8080), toml_attr.alias("port"))
    var bind_port: UInt16
    @__annotation(toml_attr.default(LogLevel.warn_only))
    var log_level: LogLevel
    @__annotation(toml_attr.skip_if_empty, toml_attr.default_init)
    var tags: List[String]
    @__annotation(toml_attr.flatten)
    var extra: Dict[String, Bool]

def main() raises:
    var raw = 'service-name = "edge"\nport = 9443\nhttp3 = true\n'
    var cfg = parse_toml(raw).take[Config]()
    var out = to_toml(cfg)
    var streamed = String()
    write_toml(cfg, streamed)
    print(out)
```

Also supported on structs/fields: `toml_attr.rename("key")`, `toml_attr.skip`, `toml_attr.rename_all(CaseStyle.camel)` (and `.snake_case`, `.pascal_case`, `.screaming_snake_case`, `.screaming_kebab_case`).

### 3. Polymorphic Values (`OneOf`, `enum`, Tagged `union`, `take[*Ts]()`)

```mojo
from motoml import OneOf, parse_toml, toml_attr

@fieldwise_init
struct Tcp(Copyable, Movable):
    var host: String
    var port: Int

@__annotation(toml_attr.tag("type"), toml_attr.kebab_case)
union Backend(Copyable, Movable):
    case disabled()
    case tcp_node(Tcp)

@__annotation(toml_attr.tag("kind"), toml_attr.content("data"))
union Event(Copyable, Movable):
    case ping()
    case coords(Int, Int, String)

struct App(Movable):
    var listen: OneOf[Int, String]

def main() raises:
    var doc = parse_toml('listen = 8080\n')
    var app = doc.take[App]()
    if app.listen.isa[Int]():
        print(app.listen[Int])
    var adhoc = doc["listen"].take[Int, String]()
    print(adhoc.isa[Int]())
    var b = parse_toml('type = "tcp-node"\nhost = "10.0.0.1"\nport = 9000\n').take[Backend]()
    var e = parse_toml('kind = "coords"\ndata = [1, 2, "ok"]\n').take[Event]()
    _ = b^
    _ = e^
```

### 4. Owned `Mode.Eager` Return & Zero-Copy `as_str()` / `eager_items()`

```mojo
from motoml import Mode, TomlDocument, parse_toml

def load_owned(var raw: String) raises -> TomlDocument[Mode.Eager]:
    var doc = parse_toml[Mode.Eager](raw)
    _ = raw^  # safe: Mode.Eager owns its arena
    return doc^

def main() raises:
    var doc = load_owned(String('msg = "hi\\nthere"\n'))
    print(doc["msg"].as_str())
    for k, v in doc.eager_items():
        print(k, v.kind())
```

### 5. Reusable `TomlParser` & `parse_toml_file`

```mojo
from motoml import Kind, Mode, TomlParser, parse_toml_file

def main() raises:
    var parser = TomlParser(capacity=64)
    var v1 = parser.parse[Mode.Strict]("a = 1\n")
    print(v1["a"][Kind.Integer])
    _ = v1  # release borrow before next parse call

    var v2 = parser.parse[Mode.Eager]("b = 2\n")
    print(v2["b"][Kind.Integer])

    var f = parse_toml_file[Mode.Eager]("config.toml")  # unmaps immediately
    print(len(f))
```

### 6. Non-Raising `try_parse_toml`, Linear `Result`, & `comptime`

```mojo
from motoml import Kind, Mode, parse_toml, try_parse_toml

comptime EMBEDDED = '[app]\nworkers = 4\n'

def main() raises:
    # Compile-time parse & validate
    comptime PARSED = try_parse_toml[Mode.Eager](EMBEDDED)
    var cdoc = materialize[PARSED]().take()
    print(cdoc["app"]["workers"][Kind.Integer])

    # Branch-based handling
    var res = try_parse_toml("a = 1\na = 2\n")
    if res.is_ok():
        var doc = res^.unsafe_take_value()
        print(doc["a"][Kind.Integer])
    else:
        print(res^.unsafe_take_error())

    # Fallback on error
    var fallback = parse_toml[Mode.Eager]("workers = 1\n")
    var cfg = try_parse_toml[Mode.Eager]("bad = [").or_else(fallback^)
    print(cfg["workers"][Kind.Integer])
```

### 7. Exact Temporals

```mojo
from motoml import Date, DateTime, Offset, Time, parse_toml

def main() raises:
    var doc = parse_toml("d = 2026-11-21\nt = 14:30:00.125\ndt = 2026-11-21T08:30:00Z\n")
    var d = doc["d"].take[Date]()
    var t = doc["t"].take[Time]()
    var dt = doc["dt"].take[DateTime]()
    var manual = DateTime(
        date=Date(year=2026, month=11, day=21),
        time=Time(hour=8, minute=30, second=0, nanosecond=0),
        offset=Offset.utc,
        is_local=False,
    )
    print(String(d), t.nanosecond, dt == manual)
```

---

## Copy-Paste Python `>=3.13` Recipes

```python
import decimal
import io
import motoml

# 1. Drop-in tomllib API (str, bytes, bytearray; GIL released)
data = motoml.loads('price = 19.99\n', parse_float=decimal.Decimal)
data_from_bytes = motoml.loads(b'workers = 8\n', mode="trusted")
data_from_fp = motoml.load(io.BytesIO(b'k = "v"\n'))
data_from_file = motoml.load_file("config.toml")  # mmap in Mojo

try:
    motoml.loads("a = 1\na = 2\n")
except motoml.TOMLDecodeError as err:
    print(err.lineno, err.colno, err.msg)

# 2. Lazy native document & views (scalars return Python types; containers stay TomlView)
doc = motoml.parse_file("config.toml")
port = doc["server"]["port"]          # int
title_view = doc.view("title")        # explicit TomlView even for scalar
sub = doc["server"].to_dict()         # dict
arr = doc["routes"].to_list()         # list
tagged = doc.to_json()                # str

# 3. Serialization, validation, tagged JSON
text = motoml.dumps({"server": {"host": "127.0.0.1", "port": 8080}})
buf = io.StringIO()
motoml.dump({"a": 1}, buf)
motoml.validate(text)
json_str = motoml.to_tagged_json(text)

# 4. Optional MAX GPU acceleration
if motoml.has_gpu():
    gpu = motoml.GpuTomlParser()
    gpu.warmup()
    docs = gpu.parse_batch(["a = 1\n", "b = 2\n"])
```

---

## Common Agent Pitfalls & Gotchas (Do / Don't)

1. **Mojo `1.3.0` syntax**: **Do** use `def`, `comptime`, `StringSpan`, `Array`, `var`/`deinit`, `@fieldwise_init`, `enum`/`union`, and `std.collections` / `std.memory` / `std.testing`. **Don't** emit legacy `fn`, `alias`, `StringSlice`, `InlineArray`, `StaticTuple`, `owned`, `@value`, or top-level `collections`.
2. **Linear `Result` must be consumed**: `Result` is `not Deinitable`. **Do** consume every `Result` via `.take()`, `.take_error()`, `.unsafe_take_value()`, `.unsafe_take_error()`, `.unwrap_value()`, `.unwrap_error()`, `.or_else(...)`, `.as_optional()`, or `.forget()`. **Don't** ignore or drop it implicitly.
3. **Lazy borrow lifetimes**: `parse_toml(src)` (`Mode.Strict`) and `Mode.Trusted` borrow `src`. **Don't** return a lazy `TomlDocument` from a function that drops `src` — **do** use `parse_toml[Mode.Eager](src)`.
4. **`TomlParser` view borrowing**: Views returned by `parser.parse(...)` borrow `parser` (and `data` in lazy modes). **Do** finish using the view before calling `parser.parse(...)` again.
5. **`Kind.Str` vs `Kind.String` vs `string_span()`**: **Don't** call `val[Kind.Str]` on escaped strings in lazy modes (it aborts). **Do** use `val.string_span()` (`Optional[StringSpan]`), `val[Kind.String]`, `val.write_string_to(w)`, or `Mode.Eager` (`val.as_str()`).
6. **Unchecked `[Kind.X]` aborts; no int→float coercion**: **Do** prefer `val.take[T]()` / `val.get(...)` for untrusted data or validation. Remember TOML integers never coerce implicitly to `Float64`.
7. **Use `OneOf[*Ts]` instead of raw `Variant` in structs**: Direct `take[Variant[...]]()` is unsupported because `reflect[T]` does not expose `Variant`'s type list. **Do** use `OneOf[Int, String]` for struct fields or `val.take[Int, String]()` for ad-hoc extraction.
8. **`to_toml` root rules**: **Do** pass a `struct`, `Dict`, or tagged/table-valued `union` to `to_toml` / `write_toml`. **Don't** pass a bare scalar or `List`.
9. **Temporal constructors are keyword-only**: **Do** construct `Date(year=2026, month=11, day=21)`, `Time(hour=8, minute=30, second=0, nanosecond=0)`, and `Offset(hour=5, minute=0, positive=False)` with keyword arguments (or `.from_string(...)`).
10. **Python `dumps` & GPU guards**: **Don't** pass `None`, non-`str` dict keys, ints outside signed 64-bit, or timezone-aware `datetime.time` to `motoml.dumps()`. **Do** guard `motoml.GpuTomlParser()` with `if motoml.has_gpu():` (constructing it on CPU-only builds raises `RuntimeError`).
