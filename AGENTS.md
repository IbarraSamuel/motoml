# AGENTS.md

Repository guide for AI coding agents contributing to `motoml`.

If you are writing downstream Mojo or Python code that *consumes* `motoml` rather than editing this repo, read [docs/agent-usage-guide.md](docs/agent-usage-guide.md) instead.

---

## Project Overview & Layer Boundaries

`motoml` (v`1.3.3`) is a spec-compliant TOML 1.1 parser, lazy view API, bidirectional reflection serde library, and serializer targeting stable **Mojo `1.3.0`**, **Python `>=3.13`**, and optional **MAX `26.8.0`**.

Respect strict layer boundaries:

- **`src/motoml/`** — Core pure-Mojo `1.3.*` package (`motoml`). **Never import `max` or `layout` in `src/motoml/`.**
  - `src/motoml/tape/` — Shared flat-tape parser engine (`node.mojo`, `key_index.mojo`, `lexer.mojo`, `decode.mojo`, `fast_float.mojo`, `fast_float_tables.mojo`, `fmt_num.mojo`, `reader.mojo`).
  - `src/motoml/types/` — Public value types, views, ownership, reflection, JSON streaming, and TOML serialization (`attr.mojo`, `kind.mojo`, `tempo.mojo`, `one_of.mojo`, `reflection.mojo`, `ser.mojo`, `store.mojo`, `json.mojo`, `view.mojo`, `document.mojo`).
- **`gpu/`** — Optional MAX GPU companion package (`motoml_gpu`). Imports `motoml`, `max.gpu.host`, and `layout`.
- **`python/interop/`** — Mojo CPython extension (`core.mojo` shared logic; `cpu_entry.mojo` for CPU-only wheels; `gpu_entry.mojo` when MAX GPU is enabled).
- **`python/motoml/`** — Python package wrapper (`__init__.py`), typing stub (`_motoml.pyi`), and `py.typed`. **Keep `_motoml.pyi` and `__all__` in sync whenever changing `python/interop/`.**
- **`tests/`** — Mojo `TestSuite` suites, official `toml-test` 1.1.0 fixtures (`tests/toml_files/`), benchmarks, fuzzers, and Python `pytest` suites (`tests/python/`).
- **`conda.recipe/recipe.yaml`** — Conda/`rattler-build` recipe published to `prefix.dev/mojo-forge`.

---

## Build & Verification Commands

Run commands from the repository root:

```bash
# Precompile core package
pixi run package

# Run all 7 Mojo test suites
pixi run tests

# Run a single Mojo test suite
pixi run test-parsing
pixi run test-strict-spec
pixi run test-views-and-types
pixi run test-reflection
pixi run test-reflection-serde
pixi run test-comptime
pixi run test-toml-suite

# Python extension & pytest (CPU-only)
uv sync --no-install-project --group dev --group test
uv run --no-build-isolation --reinstall-package motoml --group dev --group test pytest

# Python extension & pytest (with MAX GPU)
uv sync --no-install-project --extra max --group dev --group test
uv run --no-build-isolation --reinstall-package motoml --extra max --group dev --group test pytest

# GPU Mojo tests & benchmarks
pixi run -e gpu test-gpu
pixi run -e gpu bench-gpu

# Differential & mutation fuzzing against Python tomllib
pixi run fuzz-lazy

# Benchmarks
pixi run bench-lazy
pixi run bench-generic

# Build and validate sdist + wheel
uv build --no-build-isolation
uvx twine check --strict dist/*.whl dist/*.tar.gz
```

Note: `pixi run test-*` automatically runs `package` and moves `motoml.mojoc` into `tests/motoml.mojoc`.

---

## Mojo `1.3.0` Conventions

Write idiomatic, warning-free **Mojo `1.3.0`** code:

- Use `def` (not legacy `fn`).
- Use `comptime` (not `alias`).
- Use `StringSpan` (not `StringSlice`).
- Use `Array` (not `InlineArray` or `StaticTuple`).
- Use `var` / `deinit` (not `owned`).
- Use `@fieldwise_init` (not `@value`).
- Use `enum` / `union` keywords for sum types.
- Use `std.*` module imports (`std.collections`, `std.testing`, `std.memory`, `std.sys`, `std.utils`, `std.os`).
- Keep builds free of compiler warnings across `src/motoml/`, `gpu/`, `python/interop/`, and `tests/`.

---

## Critical Invariants (Do Not Violate)

1. **32-byte layout**: `sizeof[Node]() == 32`, and public views (`Toml`, `TomlTable`, `TomlArray`) must remain 32-byte `TrivialRegisterPassable` values.
2. **Pointer-passed stateful engines**: `_Parser`, `KeyIndex`, `_JsonBufWriter`, and `GpuTomlParser` must remain `(Movable, not RegisterPassable)` to avoid stack `sret` copies across call boundaries.
3. **Drop order in `TomlFile`**: `var doc` must stay declared before `var _file` in `src/motoml/parser.mojo` so the document tape always drops before `MappedFile` unmaps memory.
4. **Cross-mode parity & TOML 1.1 compliance**:
   - `Mode.Strict` and `Mode.Eager` must pass all **712 / 712** `toml-test` 1.1.0 cases (218 valid + 494 invalid).
   - `Mode.Trusted` must pass all **218 / 218** valid cases.
   - All three modes must produce byte-for-byte identical `to_json` output on valid TOML 1.1 inputs.
5. **Linear `Result[T, E]`**: `Result` is `not Deinitable` — every `Result` must be explicitly consumed (`.take()`, `.take_error()`, `.unsafe_take_value()`, `.unsafe_take_error()`, `.or_else(...)`, `.as_optional()`, or `.forget()`).
6. **Version sync (enforced by CI)**: Whenever bumping the version, update all **5** locations together:
   - `pyproject.toml`: `[project].version`, `[tool.pixi.workspace].version`, `[tool.pixi.package].version`
   - `conda.recipe/recipe.yaml`: `context.version`
   - `python/motoml/__init__.py`: `__version__` fallback
7. **Public exports**: Keep `src/motoml/__init__.mojo`, `gpu/__init__.mojo`, `python/motoml/__init__.py` (`__all__`), and `python/motoml/_motoml.pyi` synchronized when adding or renaming public APIs.

---

## Where to Read More

| Document | Purpose |
|---|---|
| [docs/agent-usage-guide.md](docs/agent-usage-guide.md) | Compact API matrix, Mojo `1.3.0` / Python recipes, and usage pitfalls |
| [DESIGN.md](DESIGN.md) | Memory layouts, SIMD/float algorithms, safety invariants, and sanitizer verification |
| [docs/mojo-guide.md](docs/mojo-guide.md) | Full Mojo usage guide and `Toml` view API reference |
| [docs/serde-and-reflection.md](docs/serde-and-reflection.md) | Reflection, `OneOf`, `enum`/`union`, `toml_attr`, and `to_toml` / `write_toml` |
| [docs/python-guide.md](docs/python-guide.md) | Python API, lazy views, `dumps`, and optional MAX GPU acceleration |
| [docs/development.md](docs/development.md) | Full repository tree, build/test workflows, fuzzing, and conda packaging |
