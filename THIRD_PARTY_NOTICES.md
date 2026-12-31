# Third-Party Notices & Algorithm Attributions

`motoml` is licensed under the [Apache License 2.0](LICENSE).

Several high-performance algorithms, mathematical lookup tables, and SIMD
implementation techniques in `motoml` are inspired by or adapted from the
following permissively licensed open-source projects and academic publications.
We gratefully acknowledge their authors and licenses below:

---

### 1. simdjson & simdutf (Apache-2.0)
- **Authors:** Geoff Langdale, Daniel Lemire, John Keiser, and contributors
- **Repositories:** <https://github.com/simdjson/simdjson>, <https://github.com/simdutf/simdutf>
- **Publications:**
  - John Keiser & Daniel Lemire (2020), *"Validating UTF-8 In Less Than One Instruction Per Byte"* (arXiv:2010.03090)
  - Noble Mushtak & Daniel Lemire (2023), *"Fast Number Parsing Without Fallback"*, Software: Practice and Experience (arXiv:2212.06644)
- **Used in `motoml`:**
  - `src/motoml/tape/lexer.mojo`: Vectorized Keiser-Lemire 16-byte SIMD UTF-8 validation.
  - `src/motoml/tape/fast_float.mojo`: Mushtak-Lemire 128-bit fallback-free power-of-5 `Float64` conversion.

### 2. fast_float (Apache-2.0 / MIT / BSL-1.0)
- **Authors:** Daniel Lemire, Michael Eisel, Noble Mushtak, Johnny Lee, and contributors
- **Repository:** <https://github.com/fastfloat/fast_float>
- **Publications:**
  - Daniel Lemire (2021), *"Number Parsing at a Gigabyte per Second"*, Software: Practice and Experience (arXiv:2101.11408)
  - William D. Clinger (1990), *"How to Read Floating Point Numbers Accurately"*, PLDI 1990
- **Used in `motoml`:**
  - `src/motoml/tape/fast_float.mojo` & `src/motoml/tape/fast_float_tables.mojo`: Clinger's fast path, Eisel-Lemire + Mushtak-Lemire 128-bit power-of-5 tables and binary64 conversion, and SWAR 4/8-digit decimal parsing (also used in `src/motoml/tape/decode.mojo`, `src/motoml/tape/lexer.mojo`, and `src/motoml/types/tempo.mojo`).

### 3. Dragonbox (Apache-2.0 / BSL-1.0)
- **Author:** Junekey Jeon
- **Repository:** <https://github.com/jk-jeon/dragonbox>
- **Used in `motoml`:**
  - `src/motoml/tape/fmt_num.mojo`: Native `UInt128` Dragonbox binary64-to-decimal conversion and branchless trailing-zero removal (reusing Mojo stdlib's `cache_f64` table).

### 4. EmberJson (Apache-2.0)
- **Author:** Brian Grenier
- **Repository:** <https://github.com/bgreni/EmberJson>
- **Used in `motoml`:**
  - `src/motoml/tape/lexer.mojo`: Mojo `_dynamic_shuffle` + `llvm.usub.sat.v16i8` + `__is_run_in_comptime_interpreter` comptime-safe SIMD guard pattern.

### 5. Glaze (MIT)
- **Author:** Stephen Berry
- **Repository:** <https://github.com/stephenberry/glaze>
- **Used in `motoml`:**
  - `src/motoml/types/json.mojo` & `src/motoml/types/ser.mojo`: Direct-to-`String` unchecked buffer serialization and compile-time pre-formatted struct field key tokens (`_toml_key_eq_static`, `_toml_key_empty_arr_static`).

### 6. sonic-rs (Apache-2.0)
- **Authors:** ByteDance / CloudWeGo contributors
- **Repository:** <https://github.com/cloudwego/sonic-rs>
- **Used in `motoml`:**
  - `src/motoml/types/json.mojo`, `src/motoml/types/ser.mojo`, & `src/motoml/tape/decode.mojo`: Speculative 16-byte SIMD copy-while-escaping / copy-while-unescaping with 256-entry escape lookup tables.

### 7. yyjson (MIT) & jeaiii / itoa
- **Authors:** YaoYuan (`yyjson`), James Anhalt (`jeaiii`), Andrei Alexandrescu (*"Three Optimization Tips for C++"*)
- **Repository:** <https://github.com/ibireme/yyjson>
- **Used in `motoml`:**
  - `src/motoml/tape/fmt_num.mojo`: Two-digit lookup table (`00..99`) integer formatting and division-free multiply-shift 8-digit splitting.

### 8. toml-test (MIT)
- **Authors:** Martin Tournoij, Andrew Gallant, and contributors
- **Repository:** <https://github.com/toml-lang/toml-test>
- **Used in `motoml`:**
  - `tests/toml_files/`: Official TOML 1.1 language compliance test suite.
