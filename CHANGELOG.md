# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.1.0] - 2026-12-03

### Added
- Full TOML 1.1 compliant flat-tape parser (`Mode.Strict`, `Mode.Eager`, `Mode.Trusted`) passing all 712 official `toml-test` 1.1.0 cases.
- Lightweight 32-byte `Toml` views, exact nanosecond temporals (`Date`, `Time`, `Offset`, `DateTime`), memory-mapped file parsing (`parse_toml_file`), tagged JSON streaming (`to_json`), and compile-time (`comptime`) parsing.
- Bidirectional compile-time reflection serde (`take[T]()`, `to_toml`, `write_toml`) with `@__annotation(toml_attr....)` schema customization.
- Optional portable two-stage SIMT GPU TOML 1.1 parser backed by MAX (`motoml[max]` / `motoml[gpu]`).
- Python CPython extension package (`motoml`) with `tomllib`-compatible `loads`/`load`, `load_file`, `parse`/`parse_file`, lazy `TomlDocument`/`TomlView`, `validate`, `to_tagged_json`, `dumps`/`dump`, optional `GpuTomlParser`, and typing stubs (`py.typed`, `_motoml.pyi`).
- Portable Hatchling wheel build hook and GitHub Actions CI/CD pipelines for PyPI Trusted Publishing and GitHub Releases.

[Unreleased]: https://github.com/IbarraSamuel/motoml/compare/v0.1.0...HEAD
[0.1.0]: https://github.com/IbarraSamuel/motoml/releases/tag/v0.1.0
