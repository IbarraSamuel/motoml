# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.3.0] - 2026-12-18

### Changed
- Migrated Pixi (`https://prefix.dev/max`), Python/uv packaging (standard PyPI), and GitHub Actions CI/CD workflows from Mojo `1.3` nightly (`1.3.0.dev2026120205`) to stable **Mojo `1.3.0`** and **MAX `26.8.0`** — installing `motoml` from PyPI no longer requires `--extra-index-url` or `--pre`.
- Aligned project, Pixi workspace/package, and Python `motoml.__version__` versions to `1.3.0`.
- Updated core, reflection, serializer, and test modules for Mojo `1.3.0` stable (`enum`/`union` keywords, `std.builtin._enum.EnumLike`, `FieldAt`, `ParameterList.Of` / `TypeList.Of` / `TypeList.Splat`, `_FDOpen`, and union storage/payload access) with zero compiler warnings.
- Updated `README.md` and `DESIGN.md` for stable Mojo `1.3.0` installation, syntax, and tape/serializer architecture.

## [0.1.0] - 2026-12-03

### Added
- Full TOML 1.1 compliant flat-tape parser (`Mode.Strict`, `Mode.Eager`, `Mode.Trusted`) passing all 712 official `toml-test` 1.1.0 cases.
- Lightweight 32-byte `Toml` views, exact nanosecond temporals (`Date`, `Time`, `Offset`, `DateTime`), memory-mapped file parsing (`parse_toml_file`), tagged JSON streaming (`to_json`), and compile-time (`comptime`) parsing.
- Bidirectional compile-time reflection serde (`take[T]()`, `to_toml`, `write_toml`) with `@__annotation(toml_attr....)` schema customization.
- Optional portable two-stage SIMT GPU TOML 1.1 parser backed by MAX (`motoml[max]` / `motoml[gpu]`).
- Python CPython extension package (`motoml`) with `tomllib`-compatible `loads`/`load`, `load_file`, `parse`/`parse_file`, lazy `TomlDocument`/`TomlView`, `validate`, `to_tagged_json`, `dumps`/`dump`, optional `GpuTomlParser`, and typing stubs (`py.typed`, `_motoml.pyi`).
- Portable Hatchling wheel build hook and GitHub Actions CI/CD pipelines for PyPI Trusted Publishing and GitHub Releases.

[Unreleased]: https://github.com/IbarraSamuel/motoml/compare/v1.3.0...HEAD
[1.3.0]: https://github.com/IbarraSamuel/motoml/compare/v0.1.0...v1.3.0
[0.1.0]: https://github.com/IbarraSamuel/motoml/releases/tag/v0.1.0
