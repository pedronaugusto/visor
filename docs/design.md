# Visor design

The `visor` module owns cell storage, pools, terminal input, rendering and, as
`visor.widgets`, the widgets. It is one module because a second would buy
nothing: the widgets bring no dependency and link nothing the base does not,
and Zig compiles only what a program names, so a program that draws no widget
builds none. The layering stays at file level, enforced by gantry's layer
check in `ci/layers.zig`: widgets look down at the base through
`src/widgets/base.zig`, `src/visor.zig` names `widgets.zig` last, and no file
of the base imports a widget. `src/dependencies.zig` is the single seam to
morse, conduit, xenoglyph, aegis, reactor and warp. The allocator belongs to
each allocating owner; blocking operations receive the caller's `std.Io`.

`visor.markdown` and `visor.pictures` are modules of their own because each
brings a dependency, datapad and aperture. Both are lazy, and Zig fetches a lazy
package for every build that asks for it, so `build` asks for neither. The
functions `markdown` and `pictures` in `build.zig` do, on the first ask, and keep
the module in the instance's own table, so one instance has one of each.
`check-consumer` builds a program that takes both from those functions, and
`check-markdown-consumer` and `check-pictures-consumer` hold the lazy ones
outside the graph of a program on `visor` alone.

## The terminal

`Terminal` (`src/terminal.zig`) owns a `Tty`, an `Input`, a `Session` and the
output, in one allocation. `open` returns a pointer because the parts point at
each other: the input holds the `Tty`, the `Tty` holds the renderer whose modes a
panic undoes, and the panic registrations hold the `Tty`. No function takes a
`Terminal` by value.

Arming the way back is internal to `src/tty.zig` and comes before the first byte
of entering. Each step of `open` has its undo, in the reverse order; the mode and
the screen are restored before the renderer they need is freed. An adopted file
is the terminal's from the moment `open` succeeds, and stays the caller's
otherwise.

No `std.Io` is kept, and an `Io.File.Writer` would keep one, so output collects in
an `Io.Writer.Allocating` and `flush` sends it. A `WriteFailed` from that memory is
a failed allocation and is returned as `OutOfMemory`. `flush` removes exactly what
the terminal accepted, so the renderer's record of what the terminal shows stays
true across a failed write.

`read` touches the input half alone and everything else the other. The one thing
they share is the mouse's unit, an atomic in `Input`. The queue between two tasks,
and what may wait on it, is the program's.

The terminal keeps the modes the program asked for apart from the ones it has,
and fits them again when the capabilities change or the terminal reports a size,
since mouse reports in pixels need the cell's.

## Pool identities and bytes

A screen stores 32-byte cells and exports 48-byte checked cells. The packed text
encoding remains a four-byte offset and two-byte byte length, little-endian;
a checked text carries its issuing pool identity in six additional bytes.
Links encode a table position plus one, with zero reserved for no link, and
carry the same issuing identity in their upper 48 bits.

Aegis scalar domains distinguish `PoolGeneration`, `GraphemeOffset`, `LinkOffset`,
`LinkIndex` and `ByteLength`. The public Text and Link accessors return these
domains; indexing and encoding extract `raw()` explicitly. Scalars have the
same size and alignment as their representations. A generation is an identity
of an entire screen pool. Compaction and resize prepare replacement pools,
rewrite live cells, then issue a fresh generation. Reset also invalidates pooled
handles. This is not slot removal or a slot-map generation.

An atomic issuer reserves pool identities process-wide. It validates the 48-bit
ceiling before each compare/exchange and refuses exhaustion. That safe-type
internal remains raw because reservation is atomic; a serial aegis Counter
would change its concurrency contract. Packed cell bytes and composite Link
handles also remain safe-type internals. Identity and bounds are checked when
resolving imported cells, independently of the build's runtime safety setting.

Interning validates the complete 32-bit-addressable byte extent with aegis byte
counts before allocation or mutation. Link URI and parameter offsets are both
prepared before appending either field. Allocation failure preserves the owner;
borrowed substrings are saved as local offsets across potential reallocation.
Those local pointer comparisons carry a no-danger reason: they never import an
identity or dereference a reconstructed pointer.

Hashing, equality and rendering use raw slice indices only after the pool or
screen boundary has established their bounds. The byte layout, inline tier,
whole-cell comparison and borrow lifetimes remain part of the design. Growth,
compaction, resize and destruction can invalidate borrowed pool slices even
when a checked handle's scalar value is unchanged.

## Source policy

`ci/preflight.json` selects A004 at gate level for the adopted identity and byte domains, including tests, benchmarks, compiler fixtures and examples. preflight's lint runs glint, which holds the package to it at that level. The two packed generation encoding exceptions name their exact safe-type-internals boundary.
