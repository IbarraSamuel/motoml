"""Public TOML 1.1 parsing entry points.

Single flat-tape parser (`_parse_tape`) backing all three `Mode`s:
- `Mode.Strict` (default): zero-copy lazy view with full TOML 1.1 validation.
- `Mode.Eager`: strict validation + owned materialized `TomlDocument[Mode.Eager]`.
- `Mode.Trusted`: zero-copy lazy view skipping validation for maximum speed.

`parse_toml` / `parse_toml_file` raise on invalid TOML; `try_parse_toml`
returns a `Result` (useful for compile-time parsing or branch-based handling).
"""

from std.builtin.variadics import TypeList, _MLIR
from std.collections import List, Optional, Span
from std.memory import Pointer
from std.utils import Variant
from .mmap_file import MappedFile
from .mode import Mode
from .result import Result
from .tape.key_index import KeyIndex
from .tape.node import Node
from .tape.reader import _parse_tape, _parse_tape_into
from .types.document import TomlDocument, _materialize, _materialize_into
from .types.store import _Store
from .types.view import (
    Toml,
    TomlItemIter,
    TomlIter,
    TomlKeyIter,
    TomlSpanItemIter,
    TomlSpanKeyIter,
    TomlStrItemIter,
    TomlStrKeyIter,
)


struct TomlFile[mode: Mode = Mode.Strict](Movable, Sized, Writable):
    """Owning handle for a memory-mapped TOML file and its parsed document.

    `doc` is declared before `_file` so the document tape always drops before
    the memory mapping is unmapped.
    """

    var doc: TomlDocument[Self.mode, ImmUntrackedOrigin]
    var _file: Optional[MappedFile]

    def __init__(
        out self,
        var doc: TomlDocument[Self.mode, ImmUntrackedOrigin],
        var file: Optional[MappedFile],
    ):
        self.doc = doc^
        self._file = file^

    @always_inline
    def root(self) -> Toml[origin_of(self), Self.mode]:
        """Return the root `Toml` table view bound to this `TomlFile`."""
        var r = self.doc.root()
        return Toml[origin_of(self), Self.mode](
            r.doc_ptr.unsafe_origin_cast[origin_of(self)](),
            r.nodes_ptr.unsafe_origin_cast[origin_of(self)](),
            r.store_ptr.unsafe_origin_cast[origin_of(self)](),
            r.node_idx,
        )

    @always_inline
    def __getitem__(self, key: StringSpan) -> Toml[origin_of(self), Self.mode]:
        return self.root()[key]

    @always_inline
    def get(
        self, key: StringSpan
    ) -> Optional[Toml[origin_of(self), Self.mode]]:
        return self.root().get(key)

    @always_inline
    def __contains__(self, key: StringSpan) -> Bool:
        return key in self.root()

    @always_inline
    def __len__(self) -> Int:
        return len(self.doc)

    @always_inline
    def __iter__(self) -> TomlIter[origin_of(self), Self.mode]:
        return self.root().__iter__()

    @always_inline
    def items(self) -> TomlItemIter[origin_of(self), Self.mode]:
        return self.root().items()

    @always_inline
    def items_span(
        self,
    ) -> TomlSpanItemIter[origin_of(self), Self.mode]:
        return self.root().items_span()

    @always_inline
    def eager_items(
        self,
    ) -> TomlStrItemIter[origin_of(self)] where Self.mode == Mode.Eager:
        return self.root().eager_items()

    @always_inline
    def keys(self) -> TomlKeyIter[origin_of(self), Self.mode]:
        return self.root().keys()

    @always_inline
    def keys_span(
        self,
    ) -> TomlSpanKeyIter[origin_of(self), Self.mode]:
        return self.root().keys_span()

    @always_inline
    def eager_keys(
        self,
    ) -> TomlStrKeyIter[origin_of(self)] where Self.mode == Mode.Eager:
        return self.root().eager_keys()

    @always_inline
    def take[T: Movable & Deinitable](self) raises -> T:
        return self.root().take[T]()

    @always_inline
    def try_take[T: Movable & Deinitable](self) -> Result[T]:
        return self.root().try_take[T]()

    @always_inline
    def take[
        *Ts: Movable & Deinitable
    ](self) raises -> Variant[*Ts] where Ts.length > 1:
        return self.root().take[*Ts]()

    @always_inline
    def take[
        Trait: type_of(AnyType),
        values: _MLIR.KGENParamListType[Trait],
        //,
        ts: TypeList[Trait=Trait, values],
    ](self) raises -> Variant[*ts] where ts.length > 0:
        return self.root().take[ts]()

    def to_json[W: Writer](self, mut w: W) raises:
        self.root().to_json(w)

    def write_to(self, mut w: Some[Writer]):
        self.root().write_to(w)


struct TomlParser(Movable):
    """Reusable flat-tape TOML 1.1 parser retaining internal tape and store buffers.

    Reuses `nodes`, `key_index`, `array_slots`, `esc_scratch`, `arena`, and
    `temporals` across repeated parses to eliminate per-call heap allocations.
    The returned `Toml` view borrows the parser (and source text in lazy modes),
    enforcing lifetime safety at compile time.
    """

    var nodes: List[Node]
    var store: _Store
    var esc_scratch: String

    def __init__(out self, capacity: Int = 0):
        self.nodes = List[Node](capacity=capacity)
        self.store = _Store(KeyIndex())
        self.esc_scratch = String()

    def try_parse[
        mode: Mode = Mode.Strict,
        *,
        index_keys: Bool = True,
    ](mut self, data: StringSpan) -> Result[
        Toml[origin_of(self, data.origin), mode]
    ] where (mode != Mode.Eager):
        """Parse TOML text reusing internal tape buffers, returning a lazy `Toml` view.
        """
        comptime strict = mode != Mode.Trusted
        var bytes = data.as_bytes()
        var res = _parse_tape_into[strict, index_keys](
            bytes,
            self.nodes,
            self.store.key_index,
            self.store.array_slots,
            self.esc_scratch,
        )
        if case .Err(_) = res:
            return .Err(res^.unsafe_take_error())
        _ = res^.unsafe_take_value()
        comptime out_origin = origin_of(self, data.origin)
        return .Ok(
            Toml[out_origin, mode](
                bytes.unsafe_ptr().unsafe_origin_cast[out_origin](),
                self.nodes.unsafe_ptr()
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[out_origin](),
                Pointer(to=self.store)
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[out_origin](),
                0,
            )
        )

    def try_parse[
        mode: Mode,
    ](mut self, data: StringSpan) -> Result[
        Toml[origin_of(self), Mode.Eager]
    ] where (mode == Mode.Eager):
        """Parse TOML text strictly and materialize into reusable `Mode.Eager` buffers.
        """
        var bytes = data.as_bytes()
        var res = _parse_tape_into[True, True](
            bytes,
            self.nodes,
            self.store.key_index,
            self.store.array_slots,
            self.esc_scratch,
        )
        if case .Err(_) = res:
            return .Err(res^.unsafe_take_error())
        _ = res^.unsafe_take_value()
        _materialize_into(
            bytes,
            self.nodes,
            self.store.key_index,
            self.store.arena,
            self.store.array_slots,
            self.store.temporals,
        )
        comptime out_origin = origin_of(self)
        return .Ok(
            Toml[out_origin, Mode.Eager](
                self.store.arena.unsafe_ptr()
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[out_origin](),
                self.nodes.unsafe_ptr()
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[out_origin](),
                Pointer(to=self.store)
                .unsafe_mut_cast[False]()
                .unsafe_origin_cast[out_origin](),
                0,
            )
        )

    @always_inline
    def parse[
        mode: Mode = Mode.Strict,
        *,
        index_keys: Bool = True,
    ](mut self, data: StringSpan) raises -> Toml[
        origin_of(self, data.origin), mode
    ] where (mode != Mode.Eager):
        """Parse TOML text reusing internal buffers, raising on invalid TOML."""
        return self.try_parse[mode, index_keys=index_keys](data).take()

    @always_inline
    def parse[
        mode: Mode,
    ](mut self, data: StringSpan) raises -> Toml[
        origin_of(self), Mode.Eager
    ] where (mode == Mode.Eager):
        """Parse TOML text strictly into reusable `Mode.Eager` buffers, raising on error.
        """
        return self.try_parse[Mode.Eager](data).take()


def try_parse_toml[
    mode: Mode = Mode.Strict,
    *,
    index_keys: Bool = True,
](
    data: StringSpan,
) -> Result[TomlDocument[mode, data.origin]] where (
    mode != Mode.Eager
):
    """Parse TOML text into a lazy `TomlDocument` borrowing `data`, returning `Result`.

    Pass `index_keys=False` with `Mode.Trusted` to skip leaf-table `KeyIndex`
    hashing when wide-table random lookups are not needed.
    """
    comptime strict = mode != Mode.Trusted
    var bytes = data.as_bytes()
    var tape_res = _parse_tape[strict, index_keys](bytes)
    if case .Err(_) = tape_res:
        return .Err(tape_res^.unsafe_take_error())
    var nodes, key_index, array_slots = (
        tape_res^.unsafe_take_value().into_parts()
    )
    return .Ok(
        TomlDocument[mode, data.origin](
            bytes, nodes^, _Store(key_index^, array_slots^), 0
        )
    )


def try_parse_toml[
    mode: Mode,
](
    data: StringSpan,
) -> Result[
    TomlDocument[Mode.Eager, ImmUntrackedOrigin]
] where (mode == Mode.Eager):
    """Parse TOML text with `Strict` validation and materialize an owned `Mode.Eager` document.
    """
    var bytes = data.as_bytes()
    var tape_res = _parse_tape[True](bytes)
    if case .Err(_) = tape_res:
        return .Err(tape_res^.unsafe_take_error())
    return .Ok(_materialize(bytes, tape_res^.unsafe_take_value()))


# --- Raising API (`parse_toml`, `parse_toml_file`, `toml_to_tagged_json`) ---


@always_inline
def parse_toml[
    mode: Mode = Mode.Strict,
    *,
    index_keys: Bool = True,
](
    data: StringSpan,
) raises -> TomlDocument[mode, data.origin] where (
    mode != Mode.Eager
):
    """Parse TOML text into a lazy `TomlDocument` borrowing `data`, raising on error.
    """
    return try_parse_toml[mode, index_keys=index_keys](data).take()


@always_inline
def parse_toml[
    mode: Mode,
](
    data: StringSpan,
) raises -> TomlDocument[
    Mode.Eager, ImmUntrackedOrigin
] where (mode == Mode.Eager):
    """Parse TOML text strictly and materialize an owned `Mode.Eager` document, raising on error.
    """
    return try_parse_toml[Mode.Eager](data).take()


def parse_toml_file[
    mode: Mode = Mode.Strict,
](path: StringSpan) raises -> TomlFile[mode]:
    """Parse a TOML file through a read-only memory mapping."""
    var mapped_file = MappedFile(path)
    var raw_bytes = mapped_file.bytes()
    comptime if case .Eager = mode:
        var tape = _parse_tape[True](raw_bytes).take()
        var doc = _materialize(raw_bytes, tape^)
        _ = mapped_file^
        return TomlFile[mode](
            rebind_var[TomlDocument[mode, ImmUntrackedOrigin]](doc^),
            Optional[MappedFile](None),
        )
    else:
        comptime strict = mode != Mode.Trusted
        var nodes, key_index, array_slots = (
            _parse_tape[strict](raw_bytes).take().into_parts()
        )
        var untracked_bytes = Span[Byte, ImmUntrackedOrigin](
            unsafe_ptr=raw_bytes.unsafe_ptr()
            .unsafe_mut_cast[False]()
            .unsafe_origin_cast[ImmUntrackedOrigin](),
            length=len(raw_bytes),
        )
        var doc = TomlDocument[mode, ImmUntrackedOrigin](
            untracked_bytes, nodes^, _Store(key_index^, array_slots^), 0
        )
        return TomlFile[mode](doc^, Optional(mapped_file^))


def toml_to_tagged_json[
    mode: Mode = Mode.Strict,
](content: StringSpan) raises -> String:
    """Parse TOML text and serialize it as `toml-test` tagged JSON."""
    var out = String(capacity_bytes=max(256, content.byte_length() * 3))
    comptime if mode == Mode.Eager:
        var doc = parse_toml[Mode.Eager](content)
        doc.to_json(out)
    else:
        var doc = parse_toml[mode](content)
        doc.to_json(out)
    return out^
