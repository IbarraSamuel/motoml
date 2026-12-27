# Python & GPU Guide

`motoml` ships as a Python package backed by a native Mojo CPython extension (`python/motoml/_motoml.so`), built via Hatchling (`hatch_build.py`). It includes type stubs (`_motoml.pyi`) and `py.typed`.

---

## Requirements & Installation

- **Python**: `>= 3.13` (tested on Python 3.13 and 3.14)
- **Core dependency**: `mojo-compiler>=1.3.0,<2.0.0` (installed automatically from PyPI)
- **Optional extras**:
  - `motoml[max]` (alias `motoml[gpu]`): installs `max-core>=26.8.0` to enable `GpuTomlParser`
  - `motoml[mojo]`: installs `mojo>=1.3.0,<2.0.0`

```bash
# Install CPU-only from PyPI
python -m pip install motoml

# Or with uv
uv pip install motoml

# Install with MAX GPU acceleration
python -m pip install "motoml[max]"

# Install from a local source checkout with GPU support
python -m pip install ".[max]"
```

### Build Environment Variables (`hatch_build.py`)

When building wheels or editable installs from source:

- `MOTOML_DISABLE_GPU=1`: force a CPU-only extension even when `max-core` is present.
- `MOTOML_TARGET_CPU=native` (or a specific LLVM CPU name): override the portable wheel baseline (`apple-m1`, `x86-64-v3`, or `generic` + `+neon`). Editable builds already target the host CPU by default.
- `MOTOML_TARGET_FEATURES=...`: pass custom `--target-features` flags to `mojo build`.

---

## Drop-In `tomllib` API (`loads`, `load`, `load_file`)

`loads`, `load`, and `load_file` match stdlib `tomllib` semantics while also supporting UTF-8 `bytes`/`bytearray`, an optional `mode="trusted"` fast path, and GIL-released parsing in Mojo for true multithreaded scaling (`ThreadPoolExecutor`):

```python
import decimal
import io
import motoml

# Accepts str, bytes, or bytearray
data = motoml.loads('title = "motoml"\nprice = 19.99\n', parse_float=decimal.Decimal)

# Skip parse-time validation on already-trusted inputs
fast = motoml.loads('workers = 16\n', mode="trusted")

# Read from binary or text file objects
cfg = motoml.load(io.BytesIO(b'port = 8080\n'))

# Memory-map and parse directly in Mojo (avoids Python-side file reads)
file_cfg = motoml.load_file("config.toml")
```

### Error Handling (`TOMLDecodeError`)

`TOMLDecodeError` subclasses `ValueError` for drop-in compatibility with `tomllib.TOMLDecodeError` and exposes:

- `err.msg` — human-readable message
- `err.doc` — source text if supplied
- `err.pos` — byte/character position if supplied
- `err.lineno` / `err.colno` — 1-based line and column parsed from the diagnostic

---

## Lazy Native Documents & Views (`parse`, `parse_file`)

Use `parse()` or `parse_file()` when reading only a subset of a large TOML document. Both return a `TomlDocument` (a subclass of `TomlView`) backed by Mojo's materialized `Mode.Eager` arena:

- Indexing into a **table** or **array** returns a lazy `TomlView`.
- Indexing into a **scalar** returns a native Python object (`str`, `int`, `float`, `bool`, `datetime.date`, `datetime.time`, `datetime.datetime`).
- Use `.view(key_or_index)` when you want a `TomlView` even for a scalar node.

```python
import motoml

doc = motoml.parse_file("config.toml")

# Table operations (read-only Mapping-like)
print(doc.kind, len(doc), "server" in doc)
server = doc["server"]             # TomlView(kind='table', ...)
port = server["port"]              # native int
tls = server.get("tls", False)
keys = server.keys()               # document order
pairs = server.items()             # nested containers remain TomlViews
server_dict = server.to_dict()     # materialize subtree into dict

# Array operations (read-only Sequence-like)
routes = doc["routes"]             # TomlView(kind='array', ...)
last = routes[-1]
slice_items = routes[0:2]          # list of items / TomlViews
routes_list = routes.to_list()     # materialize subtree into list

# Explicit scalar view & tagged JSON serialization
title_view = doc.view("title")
print(title_view.kind, title_view.value)
tagged_json = doc.to_json()
```

`TomlView` also supports `.to_py()`, `.values()`, iteration, equality comparison (`server == {"host": "127.0.0.1", "port": 8080}`), and `to_dict()` / `to_list()` (which raise `TypeError` if called on the wrong node kind).

---

## Serialization (`dumps`, `dump`)

Serialize Python `Mapping` objects to spec-compliant TOML 1.1 with `[sections]` and `[[array_of_tables]]`:

```python
import io
import motoml

payload = {
    "server": {"host": "127.0.0.1", "port": 8080},
    "routes": [{"path": "/health", "auth": False}],
}

text = motoml.dumps(payload)

# Works with both text and binary streams
text_buf = io.StringIO()
motoml.dump(payload, text_buf)

bin_buf = io.BytesIO()
motoml.dump(payload, bin_buf)
```

### Serialization Constraints & Errors

- Root value must be a `Mapping` (`TypeError` otherwise).
- Dict keys must be `str` (`TypeError` otherwise).
- `None` values are not supported in TOML (`TypeError`).
- Integers outside signed 64-bit range raise `OverflowError`.
- Timezone-aware `datetime.time` values raise `ValueError`.
- Cyclic dicts or excessively deep nesting raise `ValueError`.

---

## Validation & Tagged JSON (`validate`, `to_tagged_json`)

Both functions execute 100% in Mojo with the GIL released and accept `str`, `bytes`, or `bytearray` plus `mode="strict" | "trusted"`:

```python
import motoml

text = 'name = "motoml"\nport = 8080\n'
motoml.validate(text)                    # raises TOMLDecodeError if invalid
json_str = motoml.to_tagged_json(text)   # toml-test tagged JSON format
```

---

## Optional MAX GPU Acceleration (Python & Mojo)

### Python (`motoml[max]`)

When installed with `motoml[max]` (or `motoml[gpu]`), `GpuTomlParser` accelerates large single documents and batches using MAX. Inputs smaller than `min_gpu_bytes` (default `512 * 1024`) automatically fall back to the CPU path unless `force_gpu=True`.

Always check `motoml.has_gpu()` before constructing `GpuTomlParser()` — constructing it on a CPU-only build raises `RuntimeError`:

```python
import motoml

if motoml.has_gpu():
    gpu = motoml.GpuTomlParser(
        initial_capacity_bytes=2 * 1024 * 1024,
        min_gpu_bytes=512 * 1024,
    )
    print("Unified memory:", gpu.has_unified_memory)
    gpu.warmup()  # compile & warm up Stage-1 GPU kernels

    # Single document / file
    doc = gpu.parse('title = "large"\n', force_gpu=True)
    data = gpu.loads('title = "large"\n', force_gpu=True)
    file_doc = gpu.parse_file("large.toml", force_gpu=False)
    file_data = gpu.load_file("large.toml", force_gpu=False)

    # Batch parse many documents in a single GPU Stage-1 launch
    docs = gpu.parse_batch(["a = 1\n", "b = 2\n"], force_gpu=True)

    # Tagged JSON output via GPU
    tagged = gpu.to_tagged_json("a = 1\n", force_gpu=True)
```

### Mojo (`motoml_gpu` companion package)

The optional GPU companion package lives in `gpu/` and precompiles to `motoml_gpu.mojoc`, keeping core `motoml` 100% pure Mojo with zero `max` imports.

Exported symbols from `gpu/__init__.mojo`:

- `DEFAULT_MIN_GPU_BYTES` (`512 * 1024`)
- `GpuTomlParser(initial_capacity_bytes=2*1024*1024, min_gpu_bytes=DEFAULT_MIN_GPU_BYTES)` with:
  - `warmup[strict: Bool = True](mut self) raises`
  - `try_parse[mode](...)` / `parse[mode](...)` (supports `force_gpu: Bool = False` and `gpu_materialize: Bool = False` for `Mode.Eager`)
  - `parse_file[mode](mut self, path: StringSpan, *, force_gpu: Bool = False) raises -> TomlFile[mode]`
  - `parse_batch_eager(mut self, docs: Span[String, _], *, force_gpu: Bool = True) raises -> List[TomlDocument[Mode.Eager, ImmUntrackedOrigin]]`
- `parse_toml_gpu[mode](data: StringSpan, *, force_gpu: Bool = False) raises -> TomlDocument[...]`
- `toml_to_tagged_json_gpu[mode](mut parser: GpuTomlParser, content: StringSpan, *, force_gpu: Bool = True) raises -> String`

Run GPU tests and benchmarks using the `gpu` Pixi environment:

```bash
pixi run -e gpu test-gpu
pixi run -e gpu bench-gpu
```

---

## Python API Reference

All symbols exported in `motoml.__all__`:

| Symbol | Signature / Type | Description |
|---|---|---|
| `loads` | `loads(s, /, *, parse_float=float, mode="strict") -> dict[str, Any]` | Parse TOML `str`, `bytes`, or `bytearray` into a Python `dict` |
| `load` | `load(fp, /, *, parse_float=float, mode="strict") -> dict[str, Any]` | Parse TOML from a readable binary or text file object |
| `load_file` | `load_file(path, /, *, parse_float=float, mode="strict") -> dict[str, Any]` | Memory-map and parse a file in Mojo into a Python `dict` |
| `parse` | `parse(s, /) -> TomlDocument` | Parse TOML input into a lazy native `TomlDocument` |
| `parse_file` | `parse_file(path, /) -> TomlDocument` | Memory-map and parse a file into a lazy `TomlDocument` |
| `validate` | `validate(s, /, *, mode="strict") -> None` | Validate TOML 1.1 input in Mojo (GIL released) |
| `to_tagged_json` | `to_tagged_json(s, /, *, mode="strict") -> str` | Parse TOML and emit `toml-test` tagged JSON (GIL released) |
| `dumps` | `dumps(obj, /) -> str` | Serialize a Python `Mapping` to TOML 1.1 |
| `dump` | `dump(obj, fp, /) -> None` | Serialize a Python `Mapping` to a text or binary stream |
| `has_gpu` | `has_gpu() -> bool` | Return `True` if built with MAX GPU support and an accelerator is available |
| `GpuTomlParser` | `GpuTomlParser(initial_capacity_bytes=..., min_gpu_bytes=...)` | Reusable MAX GPU-accelerated parser (`warmup`, `parse`, `parse_file`, `loads`, `load_file`, `parse_batch`, `to_tagged_json`, `has_unified_memory`) |
| `TomlDocument` | Subclass of `TomlView` | Owning root document view backed by Mojo's `Mode.Eager` arena |
| `TomlView` | Lazy node view | Mapping/Sequence-like read-only view (`kind`, `value`, `to_py`, `to_dict`, `to_list`, `to_json`, `view`, `get`, `keys`, `values`, `items`) |
| `TOMLDecodeError` | Subclass of `ValueError` | Decode/validation error with `msg`, `doc`, `pos`, `lineno`, `colno` |
| `ParseMode` | `Literal["strict", "trusted"]` | Type alias for the `mode` keyword argument |
| `__version__` | `str` | Package version (`"1.3.1"`) |
