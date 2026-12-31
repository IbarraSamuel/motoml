# Development & Contributing Guide

This guide covers repository layout, building from source, running Mojo/Python/GPU tests, fuzzing, sanitizers, and packaging releases.

---

## Repository Layout

```text
src/motoml/              # Core pure-Mojo 1.3.* package (`motoml`)
├── __init__.mojo        # Public re-exports
├── mode.mojo            # Mode.Strict, Mode.Eager, Mode.Trusted
├── parser.mojo          # parse_toml, try_parse_toml, parse_toml_file, TomlFile, TomlParser
├── result.mojo          # Linear Result[T, E] and internal ScalarResult[T]
├── mmap_file.mojo       # Read-only memory-mapped file handle
├── tape/                # Flat-tape parsing engine (shared by all modes)
│   ├── __init__.mojo
│   ├── node.mojo        # 32-byte Node, NodeKind, NodeFlags, KeySeg
│   ├── key_index.mojo   # Open-addressing hash index for O(1) lookup & dup checks
│   ├── lexer.mojo       # SIMD UTF-8, whitespace/comment, and scalar scanners
│   ├── decode.mojo      # Unified scalar & string escape validators/decoders
│   ├── fast_float.mojo  # Clinger + Eisel-Lemire + Mushtak-Lemire Float64 parser
│   ├── fast_float_tables.mojo  # Precomputed 128-bit powers-of-ten LUT
│   ├── fmt_num.mojo     # Division-free integer & UInt128 Dragonbox float formatters
│   └── reader.mojo      # Stateful flat-tape parser with cold line:col errors
└── types/               # Public value types, views, ownership, and codecs
    ├── __init__.mojo
    ├── attr.mojo        # Schema annotations (toml_attr, CaseStyle)
    ├── kind.mojo        # KindTag and compile-time Kind tokens
    ├── tempo.mojo       # Date, Time (nanosecond), Offset, DateTime
    ├── one_of.mojo      # Reflectable Variant wrapper (OneOf)
    ├── reflection.mojo  # Struct/tuple/array/union/dict & error-path helpers
    ├── ser.mojo         # Buffered two-pass TOML 1.1 serializer (to_toml, write_toml)
    ├── store.mojo       # Backing store and arena writer
    ├── json.mojo        # SIMD JSON escaping and tagged JSON streaming
    ├── view.mojo        # Toml, TomlTable, TomlArray, and iterators
    └── document.mojo    # TomlDocument owner and Mode.Eager materialization

gpu/                     # Optional MAX GPU companion package (`motoml_gpu`)
├── __init__.mojo        # Public GPU re-exports
├── kernels.mojo         # GPU Stage-1 & materialization kernels
├── stage2.mojo          # Stage-2 tape builder consuming GPU tokens
└── parser.mojo          # GpuTomlParser, parse_toml_gpu, toml_to_tagged_json_gpu

python/
├── interop/             # Mojo CPython extension sources (`core.mojo`, `cpu_entry.mojo`, `gpu_entry.mojo`)
└── motoml/              # Python wrapper (`__init__.py`, `_motoml.pyi`, `py.typed`)

tests/                   # Mojo tests, benchmarks, fuzzers, official toml-test suite, & pytest tests
└── python/              # Python pytest suites

conda.recipe/
└── recipe.yaml          # Conda/rattler-build recipe for prefix.dev/mojo-forge

docs/                    # User, API, benchmark, development, and agent usage guides
hatch_build.py           # Hatchling build hook compiling `_motoml.so`
pyproject.toml           # Python & Pixi project manifest
DESIGN.md                # Architecture, memory layouts, algorithms, and sanitizer notes
```

---

## Mojo Setup & Test Suites (Pixi)

`motoml` targets stable **Mojo `1.3.0`** (and **MAX `26.8.0`** for optional GPU acceleration) and is managed with [Pixi](https://pixi.sh).

```bash
# Clone the repository
git clone https://github.com/IbarraSamuel/motoml.git
cd motoml

# Precompile package to motoml.mojoc
pixi run package

# Run all 7 Mojo test suites
pixi run tests
```

Each Mojo test task automatically precompiles `src/motoml/` and moves `motoml.mojoc` into `tests/motoml.mojoc` via Pixi task dependencies (`package` + `move-to-test`). Run individual suites with:

```bash
pixi run test-parsing
pixi run test-strict-spec
pixi run test-views-and-types
pixi run test-reflection
pixi run test-reflection-serde
pixi run test-comptime
pixi run test-toml-suite
```

### GPU Environment Tasks

```bash
pixi run -e gpu test-gpu
pixi run -e gpu bench-gpu
```

### Standalone CLI Binary Builds

```bash
pixi run build        # builds ./motoml from tests/stdin_parser.mojo
pixi run debug_build  # builds ./motoml_debug with -D LOG=1
```

---

## Python Development, Testing & Wheel Builds

Use `uv` and Hatchling (`hatch_build.py`) to build the CPython extension (`python/motoml/_motoml.so`) and run `pytest`:

```bash
# Local development & pytest (CPU-only)
uv sync --no-install-project --group dev --group test
uv run --no-build-isolation --reinstall-package motoml --group dev --group test pytest

# With MAX GPU support in uv
uv sync --no-install-project --extra max --group dev --group test
uv run --no-build-isolation --reinstall-package motoml --extra max --group dev --group test pytest

# Build sdist and portable platform-tagged wheel locally
uv build --no-build-isolation

# Validate wheel/sdist metadata
uvx twine check --strict dist/*.whl dist/*.tar.gz
```

Pixi also exposes convenience tasks for building and testing the Python extension:

```bash
pixi run build-python
pixi run test-python
```

### How `hatch_build.py` Works

- Detects the platform wheel tag from Modular package metadata (`mojo-compiler`, `mojo`, `max-core`) or falls back to the active Python host tag.
- Builds CPU-only via `python/interop/cpu_entry.mojo` unless MAX GPU Mojo libraries are detected (or `MOTOML_DISABLE_GPU=1` is set), in which case it uses `python/interop/gpu_entry.mojo`.
- Targets portable CPU baselines for standard wheels (`apple-m1` on macOS arm64, `x86-64-v3` on Linux x86_64, `generic` + `+neon` on Linux aarch64) and host CPU for editable installs. Override with `MOTOML_TARGET_CPU` / `MOTOML_TARGET_FEATURES`.
- Sanitizes absolute build-host RPATHs via `install_name_tool` (macOS) or `patchelf` (Linux) so wheels stay portable.

---

## Fuzzing & Sanitizers

```bash
# Differential & mutation fuzzer against Python tomllib (auto-builds binary)
pixi run fuzz-lazy
```

Core parsing, views, reflection, `comptime`, all 712 `toml-test` 1.1.0 fixtures, and differential fuzzing are verified clean under LLVM AddressSanitizer (`--sanitize address`) with full Mojo assertions (`-D ASSERT=all`). See [DESIGN.md](../DESIGN.md#8-correctness-sanitizer--fuzzing-verification) for full verification details.

---

## Conda Packaging & Release Checklist

### Building the Conda Package Locally

Matches the release workflow in `.github/workflows/release.yml`:

```bash
pixi exec rattler-build build \
  --recipe conda.recipe/recipe.yaml \
  -c https://prefix.dev/max \
  -c https://prefix.dev/conda-forge
```

### Version Bump Checklist

CI (`verify-version` in `.github/workflows/release.yml`) checks manifest version consistency and tag matching on release tags (`vX.Y.Z`). Keep all **5** locations in sync when bumping versions:

1. `pyproject.toml` → `[project].version`
2. `pyproject.toml` → `[tool.pixi.workspace].version`
3. `pyproject.toml` → `[tool.pixi.package].version`
4. `conda.recipe/recipe.yaml` → `context.version`
5. `python/motoml/__init__.py` → `__version__` fallback value
