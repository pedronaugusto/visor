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
`check-consumer` builds a program that takes both from those functions, and one
on `visor` alone from a store that holds neither lazy package.

## The terminal

`Terminal` (`src/terminal.zig`) owns a `Tty`, an `Input`, a `Session` and the
output, in one allocation. `open` returns a pointer because the parts point at
each other: the input holds the `Tty`, the `Tty` holds the renderer whose modes a
panic undoes, and the panic registrations hold the `Tty`. No function takes a
`Terminal` by value.

Arming the way back is internal to `src/tty.zig` and comes before the first byte
of entering. Each step of `open` has its undo, in the reverse order; the mode and
the screen are restored before the renderer they need is freed. The file given
to `adopt` is the terminal's from the moment that succeeds, and stays the
caller's otherwise.

A panic, or a write that fails for good, can leave the terminal in the middle of
anything: a control string, whose reader takes all that follows for more of it, or
a link. So the way back begins with the string terminator, which does nothing
outside a string, and closes the link where the terminal has links. `leave` on a
terminal that takes its bytes needs neither.

No `std.Io` is kept, and an `Io.File.Writer` would keep one, so output collects in
an `Io.Writer.Allocating` and `flush` sends it. A `WriteFailed` from that memory is
a failed allocation and is returned as `OutOfMemory`. `flush` removes exactly what
the terminal accepted, so the renderer's record of what the terminal shows stays
true across a failed write.

A frame, or a command that sends or frees a picture, that finds no memory half
way is taken back from it whole: half a control string in the output would make
the terminal read the next frame as more of it. The renderer and `Layers` do that
for any `Io.Writer.Allocating`, the one writer known to keep all it was given.
Behind any other writer they remember the failure, and what they write next begins
with the string's end.

`read` touches the input half alone and everything else the other. The one thing
they share is the mouse's unit, an atomic in `Input`. The queue between two tasks,
and what may wait on it, is the program's.

The terminal keeps the modes the program asked for apart from the ones it has,
and fits them again when the capabilities change or the terminal reports a size,
since mouse reports in pixels need the cell's.

## Styled runs

A line of mixed styles is a slice of `Window.Segment`, a text with its style and
its link. `Window.print` takes one, and so does everything that shows such a
line: a paragraph's line, a table's row and a title each have `segments` beside
their plain text, and it stands in place of the text when it has any. There is
no second type for it. `List.Segment` is the same with two columns more, which
only a list has.

A run is measured alone, so a cluster ends where its run does; that is what the
grid draws too. A word does not end there. `wrap` breaks a string and a slice of
runs by the same code, which walks a source of clusters and gives rows as offsets
into it. A string is one source, a slice of runs another, and text with escapes in
it a third. An offset in runs counts their bytes as if they were one string.

## Text with escapes in it

A string never becomes a sequence here: a control is skipped wherever text is
drawn. A program that shows the coloured output of another says so with a type,
`EscapedText`. It reads SGR and OSC 8, the two that say how text looks, and passes
over every other sequence and control. Its answers are the plain functions' by the
same names, `width`, `fit` and `rows`, plus `skip` for the left side. A part of one
is an `EscapedText` again, holding the style and the link its first byte is
written in, so it can be cut twice or drawn alone. `segments` gives its runs for a
window. `write` spells it again for a program with no screen, from what was read
and not from the bytes given, and ends with the style and the link off.

morse frames and reads the sequences. The type is here because a cut needs widths,
and morse has none.

## The terminal lent

`Terminal.lend` gives the terminal to another program and `Terminal.takeBack` has
it again; `Terminal.stop` is the two around stopping this process, for Ctrl+Z,
which raw mode delivers as a key. `suspend` and `resume` are Zig keywords.

Lending is leaving, by the same code in the same order, and the memory kept. So a
write that fails, a full terminal and a panic have the answers they have for
`leave`. While it is lent the terminal is not registered for a panic: it is
someone else's, in the mode they want.

Taking it back is entering, by the same code, with what is known now: the modes
asked for, the capabilities learned, the size read again. Three things differ.
The mode to go back to at the end stays the one `open` found, since the other
program may have died and left its own. The modes such a program can leave on that
this one did not ask for (the mouse, focus, paste, the colour scheme, a scrolling
region) are turned off first, after the end of a control string and of a link it
may have died in. And what was half read of a sequence is
forgotten, since the rest of it was thrown away with the unread input. The renderer
forgets its last frame when it enters again, so the next one is drawn whole.
Pictures are deleted, as leaving deletes them.

`stop` sends the stop to the process group, which is what the key does in a
program that is not raw, and then to the calling thread alone. Only a signal to a
thread is certain to have acted before the call returns, and without that the
terminal would be taken back before the process stopped.

## Drawing options and what is a widget

An option is off by default and a frame that does not set it is the frame it was.
`Paragraph`, `Table`, `List`, `Tree`, `Keys`, `Chart`, `BarChart`, `Block` and
`Markdown` grow by options. Four things draw something no widget did and are
widgets: `LineInput`, `Spinner`, `KeyHelp` and `Digits`.

`LineInput` is one row of a `TextInput`: it takes one, so the text, the cursor, the
selection and the editing are those a program has already, and adds what a single
row needs, the column it is scrolled to, a mask, a placeholder and a suggestion. It
handles no key and holds no focus. A mask is drawn once a cluster, so nothing of
the text but its length is on the screen.

`Spinner` has no clock: the program gives the step, from whatever it counts.

Borders join by what is on the grid. Every box drawing character is four arms, each
none, light, heavy or double, and a joined border draws the character that has the
arms of both. Nothing has to be told which boxes are neighbours, but a frame has
to be cleared before it is drawn again, or a border joins what was there before.

Code in Markdown is coloured by the program: a function given a whole run of
code returns the styled spans in it. It is given the run and not a line, since a
string or a comment may go over several, and a run is one range of the document's
text for that.

The rows kept around a selection are one function for `List`, `Tree` and `Table`,
in rows, since a list's items may be taller than one.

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
