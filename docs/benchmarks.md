# Benchmarks & Performance Tuning

Measured with stable **Mojo `1.3.0`** on Apple Silicon (macOS). For baseline-vs-final deltas, 10 MB scaling results, and architectural rationale, see [DESIGN.md](../DESIGN.md).

---

## 1 MB Synthetic & Hold-Out Corpora (`pixi run bench-lazy`, 15 runs median)

| Corpus | Set | Strict (MB/s) | Trusted (MB/s) | Eager (MB/s) | Parse + `to_json` (MB/s) |
|---|---|---:|---:|---:|---:|
| `strings_plain` | Tuned | **2,457 MB/s** | **3,049 MB/s** | **2,257 MB/s** | **1,136 MB/s** |
| `array_of_tables` | Tuned | **833 MB/s** | **1,052 MB/s** | **749 MB/s** | **410 MB/s** |
| `many_tables` | Tuned | **810 MB/s** | **867 MB/s** | **698 MB/s** | **443 MB/s** |
| `mixed` | Tuned | **760 MB/s** | **797 MB/s** | **570 MB/s** | **375 MB/s** |
| `huge_table` | Tuned | **759 MB/s** | **801 MB/s** | **683 MB/s** | **442 MB/s** |
| `dates` | Tuned | **734 MB/s** | **752 MB/s** | **608 MB/s** | **479 MB/s** |
| `strings_escaped` | Tuned | **694 MB/s** | **889 MB/s** | **403 MB/s** | **313 MB/s** |
| `ints_floats` | Tuned | **605 MB/s** | **622 MB/s** | **426 MB/s** | **252 MB/s** |
| `inline_nested` | Tuned | **556 MB/s** | **614 MB/s** | **467 MB/s** | **289 MB/s** |
| `dotted_keys` | Tuned | **524 MB/s** | **538 MB/s** | **482 MB/s** | **370 MB/s** |
| `realworld_lock` | Hold-Out | **1,527 MB/s** | **1,752 MB/s** | **1,342 MB/s** | **768 MB/s** |
| `realworld_config` | Hold-Out | **1,027 MB/s** | **1,178 MB/s** | **791 MB/s** | **580 MB/s** |
| `toml_test_concat` | Hold-Out | **867 MB/s** | **1,057 MB/s** | **661 MB/s** | **484 MB/s** |

---

## Access, Iteration & Reflection (`pixi run bench-generic`)

- **4k-key lookup + integer read** (`doc[k][Kind.Integer]`): **12.75 ns/entry** (`Strict`) | **8.5 ns/entry** (`Eager`)
- **Child iteration + integer read**: **2.75 ns/entry** (`Strict`) | **2.0 ns/entry** (`Eager`)
- **Array index (`arr[i][Kind.Integer]`)**: **3.0 ns/elem** (`Strict`) | **0.5 ns/elem** (`Eager`)
- **Struct reflection (`parse_toml` + `take[Struct]()`)**: **140 ns/call** (`Strict`) | **210 ns/call** (`Eager`)

---

## Running Benchmarks Locally

```bash
# 1 MB throughput across Strict, Trusted, Eager, and Parse + to_json
pixi run bench-lazy

# Lookup, iteration, array indexing, and struct reflection latency
pixi run bench-generic

# Parser comparison benchmark
pixi run bench-parser

# Optional MAX GPU benchmark (requires the `gpu` Pixi environment)
pixi run -e gpu bench-gpu
```

---

## Practical Performance Tips

- **Pick the right `Mode`**:
  - Use **`Mode.Strict`** for single-pass or short-lived reads where the source buffer stays alive.
  - Use **`Mode.Eager`** when reusing a parsed document repeatedly, indexing arrays/scalars heavily, or dropping the source buffer.
  - Use **`Mode.Trusted`** for pre-validated inputs; add `index_keys=False` when you only iterate entries and do not need O(1) random lookups on wide tables.
- **Reuse `TomlParser` in tight loops**: Keeping a single `TomlParser` alive reuses internal tape, key-index, array-slot, escape-scratch, arena, and temporal buffers across parses.
- **Avoid unnecessary `String` allocations in Mojo**: Prefer `val[Kind.Str]` / `val.as_str()` (`Mode.Eager`), `val.string_span()`, `items_span()` / `eager_items()`, `keys_span()` / `eager_keys()`, and `write_string_to(w)` / `write_key_to(w)` on hot paths.
- **Order struct fields like the TOML file**: `take[T]()` uses a sequential sibling cursor hint, so matching field declaration order avoids hash lookups.
- **In Python**:
  - Use `motoml.parse()` / `motoml.parse_file()` when reading only a subset of keys from large documents.
  - Use `motoml.load_file()` instead of reading into Python and calling `loads()` to memory-map directly in Mojo.
  - Use `GpuTomlParser.parse_batch()` when parsing many independent documents with MAX GPU support (`motoml[max]`).
