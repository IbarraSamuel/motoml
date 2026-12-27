# Serde, Compile-Time Reflection & `toml_attr`

`motoml` uses Mojo `1.3.0`'s compile-time reflection (`reflect[T]`) and `@__annotation` metadata to convert bidirectionally between TOML 1.1 documents and typed Mojo values via `take[T]()`, `try_take[T]()`, `to_toml()`, `write_toml()`, and `try_to_toml()`.

---

## Struct & Nested Reflection (`take[T]()`)

Deserialize TOML tables directly into Mojo structs — including nested structs, `List[T]` (and `[[array_of_tables]]`), and `Optional[T]` for absent keys. Structs used with `take[T]()` need to be `Movable` (and `Deinitable`, which Mojo structs satisfy by default). Types used as `Dict` keys also need `Equatable` + `Hashable`, and `union` payloads commonly implement `Copyable`, `Movable`, and `Writable`.

```mojo
from std.collections import List, Optional
from motoml import parse_toml

struct RouteConfig(Movable):
    var path: String
    var auth: Bool
    var timeout_ms: Optional[Int]

struct ServerConfig(Movable):
    var host: String
    var port: Int
    var tls: Optional[Bool]

struct AppConfig(Movable):
    var title: String
    var tags: List[String]
    var server: ServerConfig
    var routes: List[RouteConfig]

def main() raises:
    var src = """
    title = "api-gateway"
    tags = ["edge", "prod"]

    [server]
    host = "0.0.0.0"
    port = 8443

    [[routes]]
    path = "/health"
    auth = false

    [[routes]]
    path = "/v1/orders"
    auth = true
    timeout_ms = 2500
    """

    var config = parse_toml(src).take[AppConfig]()
    print(config.title, config.server.host, config.server.port)
    print("TLS configured:", Bool(config.server.tls))
    print("Order timeout (ms):", config.routes[1].timeout_ms.value())
```

---

## Supported Types

| Category | Mojo Types | Notes |
|---|---|---|
| Integers | `Int`, `Int8`, `Int16`, `Int32`, `Int64`, `UInt`, `UInt8`, `UInt16`, `UInt32`, `UInt64` | Range-checked on `take[T]()`; unsigned types reject negative TOML integers (max `Int64.MAX`) |
| Floats | `Float32`, `Float64` | Supports `nan`, `inf`, `-inf`; no implicit `Int` → `Float` coercion |
| Booleans | `Bool` | Strict TOML boolean (`true` / `false`) |
| Strings | `String`, `StringSpan[origin]` | `StringSpan` is zero-copy (requires unescaped/literal strings in lazy modes; works on all strings in `Mode.Eager`) |
| Temporals | `Date`, `Time`, `DateTime` | Exact nanosecond precision for `Time` and `DateTime` |
| Sequences | `List[T]`, `Array[T, N]`, `Tuple[*Ts]`, `Set[T]` | `Array` and `Tuple` enforce exact length; `Tuple` supports heterogeneous types; `Set` deduplicates |
| Maps | `Dict[K, V]` | `K` can be `String`, `StringSpan[origin]`, or a fieldless `enum` |
| Optional | `Optional[T]` | Absent keys deserialize to `None`; `None` values are omitted on `to_toml()` |
| Views | `Toml`, `TomlTable`, `TomlArray` | Keep part of a document lazy inside a typed struct |
| Polymorphic | `OneOf[*Ts]`, fieldless `enum`, `union` | See [Polymorphic Values](#polymorphic-values-oneof-enum-union) |
| User structs | Any `struct` (`Movable & Deinitable`) | Supports nested structs and `toml_attr` customization |

---

## Polymorphic Values (`OneOf`, `enum`, `union`)

Handle heterogeneous TOML fields using:

- `OneOf[*Ts]` inside structs (Mojo's `reflect[T]` does not expose `std.utils.Variant`'s type parameters directly, so `OneOf` wraps `Variant` for reflection — passing `Variant[...]` directly to `take[T]()` raises an error).
- Ad-hoc `val.take[*Ts]()` returning `Variant[*Ts]` without defining a wrapper struct.
- Fieldless `enum`s and single- or multi-payload `union`s.

```mojo
from std.collections import List
from motoml import OneOf, parse_toml

struct TcpTarget(Copyable, Movable):
    var host: String
    var port: Int

struct UnixTarget(Copyable, Movable):
    var socket: String

union Upstream(Copyable, Movable):
    case tcp(TcpTarget)
    case unix(UnixTarget)

struct GatewayConfig(Movable):
    var listen: OneOf[Int, String]
    var upstreams: List[Upstream]

def main() raises:
    var src = """
    listen = 8080
    upstreams = [
        { host = "10.0.0.1", port = 9000 },
        { socket = "/var/run/backend.sock" },
    ]
    """

    var doc = parse_toml(src)
    var cfg = doc.take[GatewayConfig]()

    if cfg.listen.isa[Int]():
        print("Listening on port:", cfg.listen[Int])

    for upstream in cfg.upstreams:
        if case .tcp(t) = upstream:
            print("TCP upstream:", t.host, t.port)
        elif case .unix(u) = upstream:
            print("Unix upstream:", u.socket)

    # Ad-hoc multi-type extraction without defining a wrapper struct
    var port_or_addr = doc["listen"].take[Int, String]()
    print("Matched Int:", port_or_addr.isa[Int]())
```

### Fieldless `enum` and `union` Representations

`motoml` supports fieldless `enum`s plus three `union` tagging layouts controlled by `toml_attr.tag(...)` and `toml_attr.content(...)`:

1. **Default (untagged / externally tagged)**:
   - Unit cases match a TOML string (`u0 = "off"`).
   - Payload cases match untagged scalars/tuples/structs (`u1 = 9090`, `u2 = ["127.0.0.1", 443]`) or externally tagged single-key tables (`u3 = { host_port = ["0.0.0.0", 8443] }`, `u4 = { unix = { path = "/tmp/s.sock" } }`).
2. **Internally tagged** (`@__annotation(toml_attr.tag("type"))`):
   - The discriminant lives inside the same table alongside struct payload fields (`type = "tcp-node"`, `host = "10.0.0.5"`, `port = 8080`). Unit cases contain only the tag (`type = "disabled"`).
   - Struct payloads with `toml_attr.deny_unknown_fields` reject unexpected extra keys.
3. **Adjacently tagged** (`@__annotation(toml_attr.tag("kind"), toml_attr.content("data"))`):
   - The discriminant lives under `tag` and the payload (scalar, struct, or tuple array) lives under `content` (`kind = "coords"`, `data = [12, -4, "zone"]`). Unit cases omit `content` (`kind = "ping"`).

```mojo
from motoml import parse_toml, to_toml, toml_attr

@__annotation(toml_attr.kebab_case)
enum LogLevel(Copyable, Equatable, Hashable, Writable):
    case trace_all
    case debug
    case warn_only

@fieldwise_init
struct TcpBackend(Copyable, Equatable, Movable, Writable):
    var host: String
    var port: UInt16

@__annotation(toml_attr.tag("type"), toml_attr.kebab_case)
union InternalBackend(Copyable, Equatable, Movable, Writable):
    case disabled()
    case tcp_node(TcpBackend)

@__annotation(toml_attr.tag("kind"), toml_attr.content("data"), toml_attr.snake_case)
union AdjacentEvent(Copyable, Equatable, Movable, Writable):
    case ping()
    case coords(Int, Int, String)

def main() raises:
    var b = parse_toml('type = "tcp-node"\nhost = "10.0.0.5"\nport = 8080\n').take[InternalBackend]()
    var e = parse_toml('kind = "coords"\ndata = [12, -4, "zone"]\n').take[AdjacentEvent]()
    print(to_toml(b))
    print(to_toml(e))
```

---

## Schema Annotations (`toml_attr` & `CaseStyle`)

Attach annotations via `@__annotation(...)` with zero runtime overhead — case conversions and key renames are folded at compile time.

| Annotation | Applies To | Description |
|---|---|---|
| `toml_attr.rename_all(style)` | `struct`, `enum`, `union` | Convert all field or case names using `CaseStyle` (`.snake`, `.kebab`, `.camel`, `.pascal`, `.screaming_snake`, `.screaming_kebab`) |
| `toml_attr.snake_case` | `struct`, `enum`, `union` | Shorthand for `rename_all(CaseStyle.snake)` |
| `toml_attr.kebab_case` | `struct`, `enum`, `union` | Shorthand for `rename_all(CaseStyle.kebab)` |
| `toml_attr.camel_case` | `struct`, `enum`, `union` | Shorthand for `rename_all(CaseStyle.camel)` |
| `toml_attr.pascal_case` | `struct`, `enum`, `union` | Shorthand for `rename_all(CaseStyle.pascal)` |
| `toml_attr.screaming_snake_case` | `struct`, `enum`, `union` | Shorthand for `rename_all(CaseStyle.screaming_snake)` |
| `toml_attr.screaming_kebab_case` | `struct`, `enum`, `union` | Shorthand for `rename_all(CaseStyle.screaming_kebab)` |
| `toml_attr.deny_unknown_fields` | `struct` | Reject any TOML key that does not match a known field or alias |
| `toml_attr.tag("key")` | `union` | Enable internal (or adjacent, with `content`) tagging under `key` |
| `toml_attr.content("key")` | `union` | Pair with `tag(...)` to store payloads under `key` |
| `toml_attr.rename("key")` | field | Override the TOML key name used for both deserialization and serialization |
| `toml_attr.alias("alt")` | field | Accept an alternate TOML key name during deserialization when the primary key is absent (stackable) |
| `toml_attr.default(value)` | field | Fallback value when absent; supports string literals (for `String`/`StaticString`), exact matching types, and range-checked `Int` / `Float64` narrowing to smaller integer/`Float32` fields |
| `toml_attr.default_init` | field | Initialize an absent field via its `Defaultable` constructor `T()` |
| `toml_attr.skip` | field | Skip during both parsing (requires `default` or `default_init` / `Defaultable`) and serialization; if present in TOML under `deny_unknown_fields`, it is treated as unknown |
| `toml_attr.skip_if_empty` | field | Omit empty collections/strings during `to_toml()` / `write_toml()` |
| `toml_attr.flatten` | field | Inline a nested struct's fields into the parent table, or collect unclaimed keys into a catch-all `Dict[K, V]` |

### Example: Annotations & Serialization

```mojo
from std.collections import Dict
from motoml import parse_toml, to_toml, toml_attr

@__annotation(toml_attr.kebab_case)
enum LogLevel(Copyable, Writable):
    case debug
    case warn_only

@__annotation(toml_attr.kebab_case, toml_attr.deny_unknown_fields)
@fieldwise_init
struct ServerManifest(Movable):
    var service_name: String
    @__annotation(toml_attr.default(8080), toml_attr.alias("port"))
    var bind_port: UInt16
    @__annotation(toml_attr.default(LogLevel.warn_only))
    var log_level: LogLevel
    var feature_flags: Dict[String, Bool]

def main() raises:
    var raw = """
    service-name = "edge-proxy"
    port = 9443

    [feature-flags]
    http3 = true
    """
    var manifest = parse_toml(raw).take[ServerManifest]()
    print(to_toml(manifest))
```

### Example: Flattening Nested Structs & Catch-All `Dict`

```mojo
from std.collections import Dict
from motoml import parse_toml, to_toml, toml_attr

@__annotation(toml_attr.kebab_case)
@fieldwise_init
struct PackageMeta(Movable):
    var pkg_name: String
    @__annotation(toml_attr.default("0.1.0"))
    var pkg_version: String

@fieldwise_init
struct Manifest(Movable):
    var name: String
    @__annotation(toml_attr.flatten)
    var meta: PackageMeta
    @__annotation(toml_attr.flatten)
    var extra: Dict[String, Int]

def main() raises:
    var raw = """
    name = "workspace"
    pkg-name = "core"
    custom_a = 10
    custom_b = 20
    """
    var m = parse_toml(raw).take[Manifest]()
    # `m.extra` holds only {"custom_a": 10, "custom_b": 20}
    print(to_toml(m))
```

---

## TOML 1.1 Serialization (`to_toml`, `write_toml`, `try_to_toml`)

- **Root value requirement**: The root value passed to `to_toml`, `write_toml`, or `try_to_toml` must be a `struct`, `Dict`, or tagged/table-valued `union` (passing a scalar or `List` raises an error).
- **Two-pass formatting**: Pass 1 emits inline scalars, inline arrays, and empty `key = []` table arrays; Pass 2 emits `[section]` and `[[array_of_tables]]` headers. Control bytes (including `0x7F`) are escaped for strict TOML 1.1 compliance. `None` `Optional`s and `skip_if_empty` empty fields are omitted.
- **Streaming**: Use `write_toml(value, writer)` to write directly into any `Writer` (such as a pre-sized `String`).
- **Compile-time round-trip**: Combine `try_parse_toml[Mode.Eager]`, `try_take`, and `try_to_toml`:

```mojo
from motoml import Mode, toml_attr, try_parse_toml, try_to_toml

@__annotation(toml_attr.kebab_case)
struct AppCfg(Movable):
    var app_name: String
    @__annotation(toml_attr.default(4))
    var worker_count: Int

def _roundtrip() -> String:
    var doc = try_parse_toml[Mode.Eager]('app-name = "demo"\n').unsafe_take_value()
    var cfg = doc.try_take[AppCfg]().unsafe_take_value()
    return try_to_toml(cfg).unsafe_take_value()

def main():
    comptime TOML_OUT = _roundtrip()
    print(materialize[TOML_OUT]())
```

---

## Error Diagnostics

Deserialization errors include the full field/key/index path and 1-based `(line:col)` source location:

- Range mismatch inside an array of tables: includes `routes[1].port` and `(8:8)` alongside the target type (e.g. `UInt16`).
- Kind mismatch inside a `Dict`: includes `upstreams.edge.port` and `(5:8)`.
- Unknown field with `toml_attr.deny_unknown_fields`: `Unknown field 'typo-key' ... (2:1)`.
- Duplicate keys in `Mode.Trusted` are also caught when `deny_unknown_fields` is active on a struct.
