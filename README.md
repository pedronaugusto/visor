# visor

[![CI](https://github.com/pedronaugusto/visor/actions/workflows/ci.yml/badge.svg)](https://github.com/pedronaugusto/visor/actions/workflows/ci.yml)

visor is a cell grid and a diff renderer for programs that draw their own
screen. You draw into a grid; it writes the shortest run of bytes that moves
the terminal from the frame it is showing to the one it should be showing.
`visor.widgets` holds a layout and the widgets drawn on that grid, and the base
never imports it.

## Install

Requires Zig 0.17.1.

```sh
zig fetch --save "git+https://github.com/pedronaugusto/visor#v0.10.0"
```

```zig
const visor_dep = b.dependency("visor", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("visor", visor_dep.module("visor"));
// For the Markdown widget:
if (@import("visor").markdown(visor_dep)) |module| exe.root_module.addImport("visor.markdown", module);
// For pictures as sixels and iTerm2 files:
if (@import("visor").pictures(visor_dep)) |module| exe.root_module.addImport("visor.pictures", module);
```

`visor` is the grid and the renderer, and
`visor.widgets` inside it is the layout and the widgets. Those widgets
bring no dependency and link nothing the base does not, and Zig compiles only
what a program names, so a program that draws no widget builds none.
`visor.markdown` is the Markdown widget, a module of its own because it brings
a dependency, [datapad](https://github.com/pedronaugusto/datapad), which reads
the Markdown. `markdown(visor_dep)` in visor's `build.zig` makes it on the first
ask and gives the same module on every other; it is null while datapad is not
fetched, and Zig fetches it when `build` returns and configures again. A program
that never asks fetches nothing of datapad. `pictures(visor_dep)` is the same
for `visor.pictures` and [aperture](https://github.com/pedronaugusto/aperture),
which makes the PNG files and sixel palettes picture protocols take from an
image; the module hands aperture on as `pictures.aperture`, whose `View` its
calls take. `morse` comes with visor, re-exported as `visor.morse`, and
is also available as `visor_dep.module("morse")` for a program that wants the
writers on their own; `visor.reactor` is there for `Tty.resizeWake`, which
returns its `Wake`.

Its dependencies: [`morse`](https://github.com/pedronaugusto/morse) for
every escape sequence written and every reply parsed,
[`conduit`](https://github.com/pedronaugusto/conduit) for the terminal's own
calls — raw mode and the way back, the size, the device's name — of which only
its `conduit.tty` module is imported, which on Linux links no C library,
[`xenoglyph`](https://github.com/pedronaugusto/xenoglyph) for grapheme
segmentation and widths, whose Unicode 18 tables are source in its package, so
nothing is generated at build time,
[`aegis`](https://github.com/pedronaugusto/aegis) for distinct pool identities,
byte addresses, table positions and checked byte counts,
[`reactor`](https://github.com/pedronaugusto/reactor) for the wait on the
terminal and a resize at once,
[`warp`](https://github.com/pedronaugusto/warp) for deflating the pixels of pictures, and
[`datapad`](https://github.com/pedronaugusto/datapad), for `visor.markdown`
alone, and [`aperture`](https://github.com/pedronaugusto/aperture), for
`visor.pictures`. Those two are lazy: each is fetched for a program that asks
for its module, and for no other. All are pinned by release.

**Allocation.** One allocator, taken at `Screen.init` and `Renderer.init`.
`draw` allocates nothing. With `commit = false`, `print` only measures and
allocates nothing. Committed printing and `Screen.write` can allocate for a
grapheme longer than six bytes the screen has not seen before, and say so
with a `try`. Interning new links, pool compaction and resizing can allocate.
The owned-copy helpers allocate through the copy's allocator.

**Compaction.** The pools keep every grapheme and link ever interned until
`compactPool`, or a resize to a new size, sweeps out what no cell uses; a
resize to the same size only damages the grid. A program showing endless
new text calls `compactPool` now and then, and pays for it: the pools'
identity changes, so the next `draw` repaints every cell.

Text and link targets returned by the screen are borrowed. Inline text
lives in its cell; pooled text and targets live in growable pools, so
interning unrelated text or links can invalidate their slices even when the
cell is unchanged. Compaction, resize and deinitialization can invalidate
pool slices too. `dupeTextAt` and `dupeTextOf` make copies the caller frees
with the copy's allocator; `dupeTarget` returns an `OwnedTarget` whose
`target()` lends const URI and params and `deinit` frees them. These copies survive later drawing.

## Stability

visor is 0.x and tracks Zig 0.17.x. A breaking change comes only in a minor release
(0.5 to 0.6), with a CHANGELOG entry saying what changed and what to write instead; a
patch release never breaks.

## Usage

<!-- BEGIN GENERATED zig build docs -- quickstart -->
```zig
const std = @import("std");
const visor = @import("visor");

pub fn main(init: std.process.Init) !void {
    const size: visor.Size = .{ .cols = 24, .rows = 3 };
    var screen: visor.Screen = try .init(init.gpa, size);
    defer screen.deinit();
    var renderer: visor.Renderer = try .init(init.gpa, size, .{});
    defer renderer.deinit();
    var out: std.Io.Writer.Allocating = .init(init.gpa);
    defer out.deinit();

    const panel = screen.window().child(.{ .border = .{ .where = .all, .glyphs = .rounded } });
    _ = try panel.print(&.{ .{ .text = "tests: ", .style = .{ .bold = true } }, .{ .text = "1 of 9" } }, .{});
    const first = try renderer.draw(&out.writer, &screen, null);

    // What `draw` writes is the difference from the frame before.
    try panel.write(7, 0, "2", .{}, .none);
    const second = try renderer.draw(&out.writer, &screen, null);
    var buffer: [64]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(init.io, &buffer);
    try stdout.interface.print("{d} cells, then {d}\n", .{ first.cells, second.cells });
    try stdout.interface.flush();
}
```
<!-- END GENERATED -->

A full-screen program is its terminal and a loop:

<!-- BEGIN GENERATED zig build docs -- loop -->
```zig
const terminal = try visor.Terminal.open(gpa, io, .{});
defer terminal.close(io);
while (true) {
    try paint((try terminal.begin()).window());
    _ = try terminal.present(io);
    const event = (try terminal.next(io, .none)).?;
    if (quit(event)) return;
}
```
<!-- END GENERATED -->

`open` takes the screen and asks the terminal what it can do; `close` gives it
back as it was found. `paint` draws in a `Window`, and `quit` is the program's.
[`examples/live.zig`](examples/live.zig) is this program with one frame for all
the events that have arrived, and `bay live` runs it.
[`examples/queue.zig`](examples/queue.zig) is one with a loop of its own: a task
reads the terminal onto a queue beside another source of messages
(`bay queue`).

The parts work alone too, with no terminal at all. The block below is a region of [`examples/usage.zig`](examples/usage.zig),
which `bay examples` builds and runs. CI compares the two.

<!-- BEGIN GENERATED zig build docs -- usage -->
```zig
const std = @import("std");
const visor = @import("visor");

// What the terminal can do. Nothing here reads an environment
// variable: `Caps.Probe` writes the questions, the caller reads the
// answers on its own clock, and a caller that would rather assume
// sets the fields itself.
const caps: visor.Caps = .{
    .width_method = .unicode,
    .truecolor = true,
    .osc8 = true,
    .sync = true,
};

// The grid, and the renderer that remembers what the terminal was
// last shown and what it can do. One allocator each, taken here and
// never again.
const size: visor.Size = .{ .cols = 40, .rows = 7 };
var screen: visor.Screen = try .init(gpa, size);
defer screen.deinit();
screen.measure = caps.measure();

var renderer: visor.Renderer = try .init(gpa, size, caps);
defer renderer.deinit();

// Drawing code holds a window and nothing else. A child is clipped to
// its parent, and a border is drawn as the child is made, so what
// comes back is the inside of the frame.
const root = screen.window();
const panel = root.child(.{
    .col = 1,
    .row = 1,
    .cols = 30,
    .rows = 5,
    .border = .{ .where = .all, .glyphs = .rounded, .style = .{ .dim = true } },
});

// Runs of styled text, wrapped. `print` says where it stopped and can
// allocate for an unseen grapheme longer than six bytes.
const link = try screen.link("https://ziglang.org", "id=1");
_ = try panel.print(&.{
    .{ .text = "visor ", .style = .{ .bold = true } },
    .{ .text = "draws a grid", .style = .{ .fg = .ansi(.cyan) } },
    .{ .text = "\n" },
    .{ .text = "ziglang.org", .style = .{ .underline = .single }, .link = link },
}, .{ .wrap = .word });

// A wide grapheme takes two columns and the grid knows it: the second
// one is a tail, and nothing can be written into it by accident.
try panel.write(0, 2, "\u{4e2d}", .{ .fg = .rgb(0x9a, 0xe0, 0xd5) }, .none);

// Where the cursor should end the frame, in this window's own
// coordinates.
panel.showCursor(12, 2);
panel.setCursorShape(.bar);

// The frame. `draw` writes the difference between what the terminal
// was last shown and this, allocates nothing, and never flushes: the
// caller decides when the bytes leave.
var buffer: std.Io.Writer.Allocating = .init(gpa);
defer buffer.deinit();
const stats = try renderer.draw(&buffer.writer, &screen, null);

// `Stats` is what makes a budget a test rather than a comment, and
// what tells a caller how big a write buffer a frame wants. `report`
// is the program's own output, here standard output.
try report.print("frame: {d} bytes, {d} cells in {d} runs, {d} moves\n", .{
    stats.bytes, stats.cells, stats.runs, stats.moves,
});

// Drawn again with nothing changed, the renderer writes nothing at
// all. That is not an optimisation, it is the property the whole
// design is checked against.
var second: std.Io.Writer.Allocating = .init(gpa);
defer second.deinit();
std.debug.assert((try renderer.draw(&second.writer, &screen, null)).bytes == 0);

// And this is how a program built on visor tests its own screens: the
// emulator reads the bytes back into a grid, and the two are compared
// cell by cell, covered columns included.
var term: visor.Term = try .init(gpa, size);
defer term.deinit();
term.setMeasure(caps.measure());
try term.feed(buffer.written());
try visor.expectScreensEqual(&screen, term.screen());

// The grid as text, one row a line, for a golden file or a failing
// test to be read from.
try visor.dumpScreen(term.screen(), report, .{});

// Every sequence visor writes comes from morse, which it re-exports
// whole: one fetch, and everything under the grid is reachable.
var control: [128]u8 = undefined;
var w: std.Io.Writer = .fixed(&control);
try visor.morse.mouse(&w, .{ .motion = .press });
```
<!-- END GENERATED -->

The other examples are built and run by the same command, the two above through
their `--check` path, which needs no terminal.
[`examples/viewer.zig`](examples/viewer.zig) is a file viewer on the widgets —
a sidebar, a scrollbar, a status line and a resize —
[`examples/gallery.zig`](examples/gallery.zig) draws every widget once, and
[`examples/progress.zig`](examples/progress.zig) is a screen of two rows at
the prompt, in inline mode, that prints finished steps above itself, grows
to three and leaves its last frame in the history.

## Design

visor draws a program's screen into a terminal: a grid of cells the program
writes, and a renderer that turns the difference between two frames into the
bytes the terminal needs. Four things set it apart, and come first: the
renderer prices every cursor move in bytes and writes the fewest; widths are
correct for grapheme clusters, in the measure the terminal itself uses; what
the terminal can do is asked of it, never guessed; and pictures are layers
beside the text grid, never cells in it.

### The renderer writes the fewest bytes

**The cursor move is a search.** Every candidate is costed in bytes — the
absolute move, the column, the row, the four relative moves, the carriage
return, and backspaces — and the shortest wins, with the absolute move as the
tie-break, because it is the one that is right whatever the terminal did with
the last one.

**Changed cells go out as runs.** A contiguous run gets one cursor move and
one style pen. Across an unchanged gap, the renderer counts the bytes for its
text, style and link transitions through the next changed cell and compares
them with the shortest cursor move; the cheaper path decides whether the run
continues.

**A row is written whole when the diff would cost more.** Both are priced by
counting their exact text, style, link, erase and cursor-move bytes, so the
choice takes no extra emit pass.

**A blank run is erased, not painted.** A row blank to its end is `EL`, four
bytes whatever the width; a blank run longer than the sequence that erases it
is `ECH`, which leaves the cursor where it was.

**A run of one glyph is the glyph and a count.** Where the terminal has `REP`,
a rule, a gauge or a row of padding goes out as one glyph and a repeat, when
the count saves more than it costs. A cluster of more than one codepoint is
never repeated, because what a terminal repeats after one is its last
codepoint; nor is one whose width the terminal is told, because no standard
says what `REP` does after a control string.

The renderer caches 1,024 SGR transitions in buckets of sixteen, checking
both styles on every hit. Recurring RGB transitions can share a bucket
without replacing one another; full buckets replace entries in turn.

**Damage is conservative.** A write marks a cell only when it changes it. If
another write restores the displayed value before drawing, the mark remains:
the screen does not duplicate the renderer's previous-frame baseline. The
renderer compares every named row with that baseline and emits nothing when
the row was restored. The grid fuzz checks that damage never under-reports.

**A frame is one write.** `draw` writes to a `*std.Io.Writer` and never
flushes it, so batching is yours. `Stats.bytes` says how large the buffer
wants to be.

The writer is the caller's, and `draw` never flushes. Between frames, one-off
sequences must not paint, move the cursor, change SGR or a link, or change
tracked modes. Queries, clipboard writes and notifications fit that contract.
After moving the cursor, call `Renderer.untrustCursor()` so the next move is
absolute. Painting or changing SGR or a link also needs `repaint`; change
tracked modes through `setModes` or `setCaps` so `leave` can undo them.

**Synchronised output brackets a frame, not a session.** Mode 2026 left on for
a program's lifetime makes the terminal repaint at whatever timeout it
invented, which is ten frames a second on the tightest of them. `draw` writes
the bracket, into its own buffer, and keeps it only when the frame turns out
too large for the terminal to take in one read; `leave` writes the closing
half whether or not it wrote the opening one.

### Widths are right for grapheme clusters

**Widths come from one model, held to a real terminal.** Clusters are cut and
measured by [xenoglyph](https://github.com/pedronaugusto/xenoglyph): Unicode's
grapheme rules, with a skin tone joining only an emoji it can modify, as a
terminal draws it, and a cell-width model that states each of its rules. visor
measures by the method the terminal uses: by codepoint (`wcwidth`), by cluster
(mode 2027), or told (the text sizing protocol, where a lone mark or Hangul
vowel is given a cell of its own). A `Measure` is that method and how wide an
ambiguous character is: box drawing, bullets, arrows, Greek and Cyrillic take
one column, or two on a terminal set to draw them wide. No question asks a
terminal which, so a program that knows sets `Caps.ambiguous = .wide`.
`Caps.measure()` is the measure of a terminal and `Screen.measure` the one a
grid is written by; a frame drawn from a screen that holds another is refused
with `MeasureMismatch` before a byte goes out. On such a terminal a widget's
own lines, blocks and bullets would take two columns, so a default glyph that
is wider than its place there is ASCII (`|`, `-`, `+`, `#`, `.`, `*`), and what
is made of blocks, a canvas's marks and sextants, is braille, which is narrow
everywhere. A glyph the program gives is drawn as given. The conformance build feeds
what visor writes to a real emulator and holds visor's grid to the one the
emulator ends up with, by codepoint and by cluster, across resizes and for
every grapheme of its corpus.

**Measured by codepoint, the grid holds what such a terminal shows.** A
terminal that measures by codepoint gives every codepoint that takes columns
cells of its own and joins the ones that take none to the cell before them,
so the astronaut that is a woman, a joiner and a rocket is a woman in two
columns and a rocket in the next two. `graphemeWidth` counts it that way and
`Screen.write` puts such a cluster in those cells, so the grid never claims a
cluster in two columns that the terminal spreads over four.

**Measured by cluster, cells drawn apart stay apart.** A terminal in mode
2027 joins a codepoint to the cell on the left of the cursor wherever the
break rules find no break, whatever was drawn when: a regional indicator
beside another is a flag, a skin tone beside a thumb is that thumb's tone,
and a spacing mark joins anything. A cell that would join its neighbour goes
out with the mode off around it, so the terminal measures it by codepoint and
gives it a cell of its own, and such a codepoint is never repeated with `REP`.

**A row the terminal might measure differently is never diffed.** Whether the
two width models disagree about a cluster is worked out once, when the cell is
written, and a row holding one is repainted whole from an absolute position
with the cursor not trusted afterwards. The terminal does not wrap while such
a row is written: what it has no room for goes over the last column, so the
row may be a column out and no other row changes. The rows of `printAbove` are
written the same way, and a frame with no such row does not name the mode. A
change of capabilities, the width method and how wide ambiguous characters are
among them, repaints every row. A `Session`'s screen is measured again when
the measure changes: a grapheme that takes another width there keeps its place
where it fits, over a blank to its right if it needs one, and is a blank
otherwise, and nothing beside it moves. Under mode 2027 the models agree and
the re-anchor is skipped. A character of two columns that its text selector
narrows to one (a watch and U+FE0E) covers the column on its right until the
selector is read, so its row is still written whole, and in the last column it
goes out one column to the left and is pushed into place. Where the terminal
takes the text sizing protocol, the cluster goes out with its width stated
instead, and the row is diffed like any other; `.explicit` states the width of
everything but ASCII, and the terminal's own tables stop mattering.

**Wide graphemes are in the grid, not inferred at render time.** A wide
cluster is a head and a covered column, always adjacent; overwriting either
repairs the other; one with a single column left becomes a spacer, which the
diff can tell from a space someone asked for.

### What the terminal can do is asked, never guessed

**Nothing is guessed.** No terminfo, no capability database, and no
environment variable read — not `TERM`, not `COLORTERM`, not `NO_COLOR`.
`Caps.Probe` writes morse's probe and folds the answers in, including the
colour count `Co` into `Caps.colors`, and is settled
when every question is answered or, after the device attributes, when the
terminal has been quiet for the caller's quiet period; a caller who would
rather trust the environment configures a separate `Caps` value, or hands
`COLORTERM` and `NO_COLOR` to `Caps.guessColor`. Colours are drawn in what
`Caps.colorProfile` says the terminal shows: direct colour, the 256-colour
palette, the sixteen theme slots, or none. Every colour is fitted to it with
`morse.Color.fit` before it is compared or written, matched against the
terminal's own slots when `Palette.slots` has them. With nothing known it is
the 256-colour palette; direct colour needs evidence. Probe
questions and learned progress are internal; construct it with `init`, feed
answers, and read copied capabilities and `hasAnswered` / `lastAnswer`. A mode the terminal
answers set or reset is one it has: nothing has turned synchronised output or
in-band resize reports on when the probe asks, so a terminal that has them
answers reset.

`Session.init(gpa, winsize, questions)` holds the screen, renderer, `Winsize`,
`Caps.Probe` and `Layers` together. Its component methods lend the owners; size, capabilities and probe progress
are read through const queries.
Pass terminal events to `handle(w, event, now)`, `now` a `std.Io.Timestamp`
on the caller's clock, which says a frame is due;
keys and application policy are still yours. Housekeeping is retained if
capability output fails; a later event retries that output without replaying
the input. Drain the batch, call `resize(w)` once, paint `screen()`, then
`draw(w)` and flush your writer. Both grids follow
the last resize; an unchanged in-band report repaints too, and each resize
asks for the cell's pixel size again. `setRows(rows)` gives an inline screen
that many rows of the terminal, at most all of them, from the next `resize`.
`setCaps` sets the caller's whole policy; a probe answer arriving later changes
only the fields it learned, so overrides such as `osc8` survive it. Input keeps
its parser, buffers and unread bytes internal.

**`Terminal` puts the parts in order.** `Terminal.open(gpa, io, options)` opens
the controlling terminal, and `Terminal.adopt(gpa, io, file, options)` takes one
that is open already; either makes it raw; watches for resizes; enters the screen with what the program knows already (`options.caps`);
writes the probe's questions; and reads until they are answered, a second at
most. Then it asks for the modes the terminal turned out to have. A failure at
any step undoes the ones before it. An event that arrives meanwhile is kept, and
`next` and `read` give those first, in order. An answer that comes later, through
a slow connection or a multiplexer, is folded in whenever it comes, and the modes
are fitted again. The probe's graphics question carries `Terminal.probe_id`, the
largest image id, which a program never sends a picture under.

`begin()` gives the screen at the terminal's last size, not cleared, and
`present(io)` draws what changed and sends it. `next(io, timeout)` reads an event
and folds it in. A program with a loop of its own splits that in two: `read` on
a reading task, `handle` on the loop's, which says whether a frame is due. What
an event borrows is good until the next read, so one that waits on a queue is
copied with `morse.Event.copySize` and `copy`. The reading task is cancelled and
awaited before `close`.

Output collects in memory, so `begin`, `setModes` and `setCaps` take no
`std.Io`, a frame is one write, and what the program puts in `writer()`, a title
or the clipboard, goes out in order with it. `flush` takes off exactly what the
terminal accepted: after a failed or cancelled write the rest goes out next
time. Memory over 1 MiB is given back once it is sent. `leave` is `close`'s work
on the terminal for a program that wants its error. `session()` lends the
`Session` underneath, and every part is public for a program that needs another
order.

**A terminal is asked only for modes it has, and the mouse is read in the unit
it was asked for.** `Session.enter(w, input, mode, modes)` and
`Session.setModes(w, input, modes)` leave out keyboard flags a terminal without
the kitty protocol would not understand, and ask for the mouse in pixels only
where the terminal reports them and a cell's size is known, in cells otherwise.
The same call sets the unit the `Input` reads reports in, since a report's bytes
do not say. Only differences are written, so asking for the same modes again
after an answer turns on what the terminal turned out to have. `input` is null
for a program with no `Tty`, serving a screen over a connection, which gives its
own `morse.KeyParser` the unit: `parser.mouse_pixels = session.mousePixels()`.

**A reported size is taken up to a number of cells.** What a terminal says its
size is decides what is allocated, 64 bytes a cell over the two grids, so a
size of more than `Session.max_cells`, 1048576, is left out and the grids stay
as they are. `Session.setMaxCells` and `Terminal.Options.max_cells` set another
number, lower for a screen served to many connections. A size of no columns or
no rows is a terminal that does not know its own, and is left out too.

`ProbeWait.init(now, timeout, quiet).remaining(probe, now)` gives the next
read's budget as a `std.Io.Duration`, or null when done; `now` is a
`std.Io.Timestamp` and the spans are `std.Io.Duration`s. It owns no clock or read: an early
key can be handled by the application while forwarded probe replies arrive.
`Terminal.open` runs that loop, and is the one to use unless the program puts
the parts together itself.

**After a resize, nothing on the terminal is taken as known.** A terminal
that changes size keeps what fitted, cuts it, moves its rows up with the
cursor, or takes in a frame drawn at the old size after it changed, and says
nothing about which. So `Renderer.resize`, like `repaint`, forgets the
previous frame: the next `draw` writes every row whole, a row with nothing on
it erased to the end of the line rather than taken to be blank already, and
places every picture again, a placement with the same ids replacing the one
the terminal kept wherever it went. There is no erase of the whole display
first, because that takes every picture down with it. A program that hears of
its size in band (mode 2048) hears of it after the terminal's grid changed,
so its next frame lands on the new grid. The signal can come before the grid
changes, and a frame drawn in that gap stays wrong until the next repaint, so
`enter` turns 2048 on wherever `Caps.in_band_resize` says the terminal has
it.

**A frame is drawn for the capabilities that were entered.** The renderer
holds the only copy of them: `Renderer.init(gpa, size, caps)` takes them,
`enter`, `draw` and `printAbove` use them, and `capabilities()` gives them
back. `Renderer.setCaps(w, caps)` is the one way to change them. Before
entering it writes nothing; while the screen is entered it stays in place, and
only the mode differences are written. Either way the next draw repaints. When
the write fails the old ones stay in force, and the same call again writes
what is missing.
Leaving and entering a renderer that has drawn also repaints text and pictures.

**A cell's pixel size is the terminal's word, not a division.** The
operating system and a resize report give the text area, which a terminal may
pad, so the area divided by the grid is a little too large and the error grows
toward the right edge. `Winsize` keeps the area and the cell apart, takes the
cell only from the terminal's answer to `CSI 16 t`, and when it has to divide
it says so.

`Winsize.locate(mouse)` returns its zero-based column and row and fractions
`x` and `y` within that cell. Pixel reports use the fractional `CellSize`;
cell reports point to the middle. Unknown pixel size returns null.

### Pictures live in the layer model

**The grid is text; the pictures are beside it.** A `Screen` holds cells
and nothing else, and a program that shows pictures keeps its `Layers` next
to it and hands both to `Renderer.draw`, which is the one that orders them.

`Caps.pictures()` chooses kitty, iTerm2, sixel, then cells. Set
`Caps.picture_protocol` to override that order, including forcing cells.
The probe learns sixel from DA1 attribute 4, its register count and pixel
limits from XTSMGRAPHICS, and iTerm2 from XTVERSION. A caller honoring the
environment passes its `TERM_PROGRAM` value to `caps.termProgram(value)`;
only `iTerm.app` enables iTerm2. Visor reads no environment itself.

`Layers.storeSixel(id, image)` retains a copy of morse's pixels and palette;
`Layers.storeIterm(id, file_bytes, part_bytes)` retains an encoded PNG, JPEG
or another terminal-supported file. Zero `part_bytes` uses one OSC; a
nonzero value uses morse's multipart writer. Declare and retire these ids
through the same `Layer` and `Layers` methods as kitty pictures. Encoders
and protocol byte counts remain morse's; visor adds no protocol encoder.

`visor.pictures` makes those two from an image of any pixel format,
aperture's borrowed `aperture.View`: `pictures.storeSixel(gpa, &layers, id,
image, quantize_options)` quantizes it into at most 256 registers through
aperture (a pixel whose register is less than half opaque is left undrawn),
and `pictures.storeIterm(gpa, &layers, id, image, part_bytes)` encodes it as
a PNG. Kitty takes pixels as they are, so it needs neither.
Pass `Layers.configureSize(winsize)` the probe's geometry before drawing;
`Session.layers()` supplies its current size. Sixels are clipped to the
placement's explicit cell rectangle and terminal pixel limits, using
`Winsize.cellSize()`; unknown pixel geometry suppresses sixels. Their
source rectangle crops pixels before morse quantizes to the supported
palette. iTerm2 files are fitted to the explicit cell rectangle, clipped
to the grid, without preserving aspect ratio. Neither inline path supports
pixel placement offsets; supply a prepared image and a nonzero rectangle.

Inline pictures are stored here rather than in a terminal id. A changed
placement or a changed cell invalidates the text baseline, restores the
grid and sends every declared inline picture again after the text pass.
This also handles removal, scroll, resize, repaint and failed output. An
unchanged frame still writes nothing, whether the program left the screen
alone or cleared it and drew the same. These protocols paint over the
cells they occupy; `under` orders inline pictures but cannot put them
under independent text as kitty does. Sixels reserve the bottom row when
cursor-right mode is unavailable. With reported mode 8452 support,
`Renderer.enter` enables it and `leave` undoes it. Inline files request
`doNotMoveCursor`; the renderer restores its own cursor after either path.
`Canvas.Picture.sixel_palette` supplies the palette when a canvas chooses
sixel; without one the canvas draws cells there. An iTerm2 canvas uses the
cell fallback; an application with an image file places it through
`storeIterm`.

**The text pass never writes a graphics command and never deletes a
kitty placement.** A picture that moves is re-placed under the same image and
placement id, which the protocol replaces without flicker; one that leaves is
deleted by name after the frame's placements, with its pixels kept, so a
picture swapped for another is covered before it goes. `Layers` sends the
pixels too — chunked, deflated when that helps, quiet unless asked — and frees
them, so a program writes no graphics command of its own. Nothing waits on the
terminal's word unless asked to: an image sent quietly is shown at once.
A direct transmission asking for an answer is shown on the answer or when the
caller's grace period runs out, and a terminal that never answers is not waited
for twice. A shared-memory trial needs its own answer; silence refuses that
picture and releases its object.

Image ids are `ImageId` and `PlacementId` of `morse.graphics` (`visor.ImageId`, built with `.fromRaw`), and sizes in pixels are its `Pixels`.
`Replacement` keeps a current picture while a new one is in flight. Share an
`ImageIds` range between replacements, with the probe's graphics id excluded.
Construct it through `init` and issue ids through `acquire`; bounds and the
allocation cursor are internal.
`send` takes pixels and transmit options; `declare` takes the placement and
caller-supplied time and grace. Pass graphics replies to `Layers.ack` and call
`declare` again. Its result says another frame is needed while waiting;
`current()` and `pending()` return copied ids; ownership changes through the
replacement methods. `takeDirty` asks for new pixels after a refusal. A swap places the new picture,
drops the old placement, then frees its pixels inside `commitFrame(w, caps)`.
The renderer calls that itself; callers of `emit` call it after their frame
reaches the writer. Failed writes retain retirement for the next attempt.

**A picture on the same machine goes through shared memory.** With
`Layers.configureSharedMemory(true)` called, the pixels are put in a shared memory object and
only its name goes through the terminal's input: no deflate, no base64, and a
picture that cost a frame costs a copy (a full-screen picture on a 4K display,
from about 15 ms to under 3). The first one asks for an answer; an error, or no
answer within the grace period, turns the medium off for this configuration, and that picture
is refused so the program sends it again in the escape code, which is what a
terminal on another machine, over ssh, gets from then on. A picture the system
has no room for there (a full `/dev/shm`, on Linux) goes in the escape code,
and so do the ones after it. An object the
terminal did not read is unlinked, never left behind. On Windows the object
is a named file mapping, as the kitty protocol names it there: the terminal
opens, reads and closes it, and `Layers` keeps the handle that made it until
the terminal has answered, or the picture is replaced or deleted, then closes
it, which takes the mapping away.

**A picture can be written where it is sent from.** `Layers.prepare(id, len,
how)` hands back `len` bytes to fill and `transmitPrepared(w)` sends them, as
`transmit` would have sent a copy: through shared memory the bytes are the
object's, mapped, so a frame a GPU downloads there reaches the terminal with
no copy of the program's; in the escape code they are a buffer `Layers` keeps
and reuses. `Replacement.prepare` and `sendPrepared` do the same for a
replacement. One picture is prepared at a time; `discardPrepared` takes it
back unsent and releases its object. If the medium is turned off or refused
before the picture goes, its bytes go in the escape code from where they were
written.

`Layers.init(allocator)` captures the allocator for its images, placements and
compression storage. `transmit`, `declare`, `retire` and `deinit`, and the
`Replacement` operations using those layers, take no allocator. Metadata
accessors return borrowed, read-only slices.

`Layers.configureSharedMemory(true)` allows pictures through shared memory;
`false` disables it. Allowing it again while allowed keeps the terminal's
learned answer. Each outstanding object is released when it is done with,
whatever the configuration is by then, and an older object's reply cannot
settle a new configuration. No `std.Io` is kept or needed: an object is
memory, made and released as `shm_open` and `shm_unlink` do, or on Windows
`CreateFileMappingW` and closing its handle. Names come from
one atomic process-wide namespace and are never reused.

### The grid

**A stored cell is thirty-two bytes and is compared as memory.** The grapheme lives
in the cell when it is six bytes or fewer, which covers every
single-codepoint cluster and a base with a combining mark, and in a pool the
screen owns when it is longer. The style is `morse.Style`, which has a
defined layout and no padding, so a whole row is one `memcmp` rather than a
field comparison per cell. Nothing in a cell is undefined, and a colour's
unused channels are zeroed on the way in, so comparing the memory and
comparing the meaning are the same answer.

A checked cell copies forty-eight bytes and binds pooled text and links to their issuing generation; the grid keeps thirty-two bytes per cell.
`Text.offset()` returns `?GraphemeOffset`, `Text.length()` returns `ByteLength`,
`Text.generation()` and `Link.generation()` return `PoolGeneration`, and
`Link.index()` returns `?LinkIndex`. These aegis scalar domains preserve their
integer layouts and cannot be assigned across meanings. Use `fromRaw` for an
explicit import and `raw()` at a slice-index or encoding boundary. Importing a
number does not establish that a handle belongs to a screen; resolution still
checks its generation and bounds.
`Screen.diff` yields changed positions without copying checked cells; `Row.diff` yields changed columns and `Row.eql` compares whole rows. They use the same pool identity semantics as `Cell.eql`: equal pooled contents in different generations differ. The iterators borrow both screens until iteration ends; neither screen may change, compact, resize or be destroyed during that borrow.

State documented `Private:` belongs to the value that holds it and is
read and changed through that value's methods; the doc comments say what
each lends and for how long. Pooled handles carry the generation of the pool
that issued them, so a handle that outlived a compaction or came from another
screen is refused with `InvalidHandle` rather than read. `copyCell` moves a
live cell between screens, and the owned-copy helpers keep content through
compaction.

**A cell is a claim; text is content.** A hand-built `Cell` is checked by
`Screen.cell` — one cluster, UTF-8, no control, a column or two by the
screen's measure, a shape that matches — and refused with
`InvalidCell` or `InvalidHandle` before the grid changes. Text handed to
`write`, `print` or a widget is drawn the way a terminal would draw it:
bytes that are not UTF-8 become the replacement character, and a control or
a cluster that takes no column, such as a combining mark that begins a
segment, is drawn as nothing. Only more than one cluster in one `write` is
an error. Every fallible draw returns `DrawError`, which is `CellError` and
`Allocator.Error`.

`Screen.writeOwnedCellUnchecked` and its Window counterpart are the bridge
for another terminal's measured cells: handles stay checked, while the
caller guarantees the glyph, shape and canonical text bytes. The source
terminal's width is kept even when the parent would measure it differently.

`Window` checks the whole glyph or scaled cell extent before direct writes
and copies. Multi-cell fills use the fill rectangle as their boundary.
A placement that cannot fit leaves the grid alone.

`Screen.link` refuses C0 controls and DEL in a URI or params with
`error.ControlInText` before interning. Ordinary UTF-8 is kept unchanged.

Window keeps its screen and clipped rectangle together behind `screen()` and
`rect()`. `ink()` borrows the drawing policy. Construct views through `Screen.window()`, `child` and `sub`, and
apply ink through `inked`. Recreate windows after their screen is resized.

Damage owns its row storage behind marking and clearing methods; `rowCount()`
returns its extent. It keeps the allocator `init` was given, which `resize` and
`deinit` use.

Text and visual-row iterators keep their source, cursor and refill state
internal. Construct them through `init` or `TextInput.rows`, and advance
through `next` / `nextAt`. Reconstruct an iterator to start another traversal.

**Scaled text is a block the grid knows about.** `writeScaled` draws a
grapheme at up to seven cells' height through the text sizing protocol: the
head and a block of covered cells, as many rows tall as the scale and as many
columns wide as the scale times the width. Writing into any cell of the block
clears the whole of it, as a terminal does; the renderer writes the head as
one sequence and never touches the block; and on a terminal without the
protocol the grapheme is drawn at its own size with the rest of the block
blank.

`fitEnd(text, cols, ellipsis, measure)` keeps the suffix, cut at a grapheme
boundary, with room for a leading ellipsis. As with `fit`, write the ellipsis
yourself only when the returned slice is shorter than the input.

### Text with escapes in it

A string is text here, and a control in it is never sent. For another program's
coloured output there is a type, `EscapedText`, that reads the styles (SGR) and
the links (OSC 8) in it and passes over every other sequence:

<!-- BEGIN GENERATED zig build docs -- escaped -->
```zig
const line: visor.EscapedText = .init(output); // "\x1b[1;31merror\x1b[0m: no such file"
const columns = line.width(screen.measure);

// In a window or a paragraph, as runs.
const segments = try line.segments(gpa, screen);
defer gpa.free(segments);
_ = try window.print(segments, .{ .wrap = .word });

// Or with no screen at all: cut to the width and written again.
try line.fit(80, "", .unicode).write(stdout);
```
<!-- END GENERATED -->

`fit`, `skip` and `rows` cut it where the text without its sequences would be cut,
and give an `EscapedText` that begins in the style and link the whole has there.
`write` spells the styles and links again and ends with both off, so what it sends
of a stranger's text is colours, links and characters. A tab is a control like the
others: expand it first.

### Inline screens and the way out

**Inline mode addresses nothing by row number.** A screen entered inline
takes its rows from the row the cursor is on, the terminal scrolling for the
ones that do not fit, and saves an origin there with `DECSC`. Every move after
that is relative — to the cursor, or to the origin restored when the cursor
is not trusted — and the cheaper of the two is what is written. Growing
takes more rows the same way, shrinking gives them back blank, and `leave`
puts the cursor on the row below with the last frame still showing. A
scrolling region is an absolute thing, so scroll detection is off.

`Renderer.printAbove(writer, lines, screen, layers)` prints rows above
an inline screen in the same frame that draws it: a line of log, a task that
finished, a message done changing, above a view that is still live. The rows
of `lines`, a grid as wide as the screen drawn with any window or widget, are
written from the origin down, each ended by a carriage return and a line feed,
so rows that reach the bottom of the terminal scroll it and go up into its
scrollback like any other output; the screen's rows are then taken again under
them and the screen drawn against the blank rows it stands on, priced as any
frame is. Outside inline mode it returns `NotInline` and writes nothing.

**The way out undoes the way in, and nothing else.** `enter` takes the
screen and the input modes the program asked for; `leave` turns off exactly
those, in reverse. The kitty keyboard flags are a stack per screen, so they
are pushed after the switch to the alternate screen and popped before the
switch back. The mouse is one motion and one encoding, as the terminal keeps
it: `enter` puts it in exactly the state asked for, whatever was on before,
`setModes` changes only the setting that differs, the old mode off before the
new one on, and `leave` turns off that motion and that encoding. Focus
reports are a mode of their own. A screen `Terminal.open` took is given back by
`leave` or `close`, whatever failed; `restoreGlobal` and the panic handler,
installed with `pub const panic = visor.Panic;`, give back every registered
terminal from a buffer on the stack. The way back is in place before the first
byte of entering is written, so a program that dies leaves the shell with its
keyboard, its mouse and its cursor. It begins by ending what a cut write may have
left open, a picture's data or a link.

**The terminal can be lent and taken back.** `lend` gives it to an editor or a
shell as this program found it; `takeBack` makes it raw again, turns off the
reports the other program may have left on, undoes its scrolling region, enters
the screen with the modes last asked for, and has the next frame drawn whole:

<!-- BEGIN GENERATED zig build docs -- lend -->
```zig
try terminal.lend(io);
const edited = edit(io, path); // spawns $EDITOR and waits for it
try terminal.takeBack(io);
try edited;
_ = try terminal.begin(); // at the size the terminal has now
_ = try terminal.present(io);
```
<!-- END GENERATED -->

`stop(io)` is the same around SIGTSTP, for a program whose key map has Ctrl+Z:
it returns once the shell continues the program, and with an error where the
system refuses to stop it. While the terminal is lent no
task may be reading it, and a program that ends or panics then writes nothing to
it. Pictures go with the screen, so the program transmits them again. The mode
`close` puts back is always the one `open` found.

`Tty` is the terminal's file, its saved mode and the resize watcher, for a
program that enters the screen itself, with `Session.enter` and
`Session.leave`: `restore` and `close` then put back the mode alone.
It keeps no `std.Io`: `close`, `raw`, `size`, `writer` and `read` take the
caller's, as `Input.next` does. Keep a `Tty` at a stable address from its first
use, and make its calls from one thread.

### Input

**Input is morse's events, read.** `Input.next` reads the terminal, frames
the bytes with `morse.KeyParser` and hands back the parser's events as they
are: a key, the mouse, and an answer to a question read as a typed `reply` —
a colour, a size, a mode, a graphics acknowledgement — which `Palette`,
`Winsize`, `Caps.Probe` and `Layers.ack` take as they come, so nothing is
parsed twice, nothing is dropped on the way and there is no second event
type. The lone `ESC` is settled on `Input.Options.escape`, 20 ms unless the
program says otherwise, on Windows too; a resize wakes the wait through the
wake the signal handler sets and comes back as the same `resize` event an
in-band report is, with pixels. A Windows console sends no signal, so there
the wait looks at the window's size four times a second. It starts no thread and keeps no clock: it
blocks on the caller's `std.Io`, and cancelling the task it runs in is what
stops it. `next(io, timeout)` is null
when the timeout passes in silence, which is how a probe's quiet period is
waited out without a second task or a cancelled read; with `.none` it waits as
long as it takes and is never null. `Session.setModes` may change the mouse's
unit while another task is in `next`: the reports parsed after it are read in
the new one.

`Input.init` borrows both buffers and refuses an empty read buffer with
`error.EmptyReadBuffer`; use `try` when constructing it. The parser buffer
must hold at least `morse.KeyParser.min_buffer` bytes, and the read buffer
at least one. Both buffers and the `Tty` must outlive the reader.

### Widgets

**A widget is a value, and the caller keeps what survives the frame.** It is
built where it is drawn, handed a window, and gone by the end of the call.
What has to be remembered between frames — a list's selection, a table's
scroll, where a scrollbar is — is a separate struct the program owns and
passes by pointer; the widget reads it, moves it when the selection would
otherwise be off screen, and forgets it. There is no retained tree, no
event callback and no focus model, so there is nothing to keep in step with the
program's own state.

**A program's look is an ink, not a pass over the screen.** A look that
depends on where a cell lands -- every other row faded, a region brought up
from the background -- or that watches what is drawn cannot be said in a
widget's style options, and drawing a widget on a scratch screen to restyle
its cells afterwards costs an allocation and a comparison of every cell. A
window may carry a `Window.Ink`, a function the program owns that turns the
style a cell was written in into the style it is drawn in, given where on
the screen it lands and what it holds. Children inherit it, every write goes
through it, and widgets know nothing of it. It is held by pointer so a
window stays three words, and with none a write pays one branch: on a page
of widgets that is below what moving the same code elsewhere in the binary
costs, which is as far as a measurement can see.

**Layout is splitting, not solving.** A rectangle is divided by fixed sizes,
percentages, floors, ceilings and shares of what is left, in one pass over
the constraints, with no allocation and no cache; splits nest because a part
is a rectangle like any other. A general constraint solver is a package of
its own.

## API

| | |
|---|---|
| The grid's contents | `Cell`, `Cell.Text`, `Cell.Kind`, `Cell.Shape`, `Style`, `Color`, `Underline`, `Link`, `Target`. |
| Colours as the terminal shows them | `Palette` — `ask`, `update`, `resolve`, `known` — `Rgb`, `mix`. |
| The grid | `Screen` — `init`, `deinit`, `dimensions`, `resize`, `copyCell`, `readCell`, `rowAt`, `diff`, `cell`, `writeOwnedCell`, `writeOwnedCellUnchecked`, `write`, `writeScaled`, `fill`, `clear`, `scroll`, `intern`, `link`, `compactPool`, `damageAll`, `window`, `textAt`, `textOf`, `target`, `dupeTextAt`, `dupeTextOf`, `dupeTarget`, `headOf`, and the fields `cursor`, `pointer`, `measure`. `Cursor`, `Damage`, `Span`, `CellError`, `DrawError`. |
| The views | `Window` — `screen`, `rect`, `ink`, `child`, `sub`, `inked`, `print`, `printSegment`, `copyCell`, `readCell`, `writeOwnedCell`, `writeOwnedCellUnchecked`, `write`, `writeScaled`, `fill`, `clear`, `scroll`, `width`, `hit`, `linkAt`, `copyText`, `showCursor`, `hideCursor`, `setCursorShape`, `cols`, `rows`, `size`. `Window.Segment`, `Window.Print`, `Window.PrintOptions`, `Window.ChildOptions`, `Window.Border`, `Window.Ink` and its `Stroke`. `Rect`, `Point`, `Size`. |
| Measuring text | `Measure`, `Method`, `Ambiguous`, `Wrap`, `Graphemes`, `width`, `graphemeWidth`, `Parts`, `combinesOnly`, `disagrees`, `wrap`, `Row`, `RowsOf` with `TextClusters` and `Cluster`, `fit`, `fitEnd`. `EscapedText` — `init`, `runs`, `width`, `fit`, `skip`, `rows`, `segments`, `write` — with `EscapedText.Run`. |
| The render pass | `Renderer` — `init`, `deinit`, `dimensions`, `capabilities`, `entered`, `resize`, `draw`, `printAbove`, `repaint`, `repaintRow`, `enter`, `setCaps`, `setModes`, `untrustCursor`, `leave`. `Renderer.Stats`, `Renderer.PrintError`, `Mode`, `Modes`. |
| What the terminal can do | `Caps`, `Caps.measure`, `Caps.Pictures`, `Caps.pictures`, `Caps.termProgram`, `Caps.Probe` — `init`, `questions`, `capabilities`, `hasAnswered`, `lastAnswer`, `write`, `feed`, `complete`, `settled`. |
| Pictures | `Image`, `Image.State`, `Image.state`, `Layer`, `Layer.Order`, `Layers` — `init`, `deinit`, `images`, `declarations`, `placements`, `hasFrameWork`, `answerPolicy`, `fallbackCount`, `configureSharedMemory`, `configureSize`, `storeSixel`, `storeIterm`, `inlineChanged`, `transmit`, `prepare`, `transmitPrepared`, `discardPrepared`, `ready`, `ack`, `deleteImage`, `deleteAll`, `retire`, `declare`, `undeclare`, `image`, `clear`, `repaint`, `count`, `emit`, `commitFrame` — `Transmit`, `Replacement` — `send`, `prepare`, `sendPrepared`, `Sent`, `settle`, `declare`, `canSend`, `current`, `pending`, `takeDirty`, `retire` — `ImageIds`. |
| This program's terminal | `Terminal`: `open`, `adopt`, `close`, `leave`, `lend`, `takeBack`, `stop`, `next`, `read`, `handle`, `begin`, `present`, `printAbove`, `setModes`, `setCaps`, `setRows`, `writer`, `flush`, `capabilities`, `windowSize`, `layers`, `session`, `probe_id`. `Terminal.Options`, `Terminal.Options.Probe`, `Terminal.WriteError`, `ReadError`, `OpenError`, `FrameError`, `PrintError`, `LeaveError`, `TakeBackError`, `StopError`. |
| Its parts | `Tty` — `open`, `adopt`, `close`, `raw`, `restore`, `size`, `writer`, `read`, `inputFile`, `watchResize`, `unwatchResize`, `resized`, `resizeWake`, `drainResize`. `restoreGlobal`, `Panic`. `Input` — `init`, `next`, `Input.Options`. `Winsize` — `cellSize`, `locate`, `update`, `resized` — `Pixels`, `CellSize`, `MouseLocation`. `Session` — `init`, `deinit`, `screen`, `renderer`, `layers`, `windowSize`, `capabilities`, `probe`, `setCaps`, `enter`, `setModes`, `mousePixels`, `setRows`, `leave`, `handle`, `setMaxCells`, `resize`, `draw`, and `max_cells` — `ProbeWait`. |
| Testing your own screens | `Term` — `init`, `deinit`, `setMeasure`, `feed`, `screen`, `position`, `savedCursor`, `graphics`, `resize`, `dump`, `dumpStyles`, `DumpStylesError`. `expectScreensEqual`, `dumpScreen` and `DumpOptions`, `dumpScreenStyles`, `firstDifference`. |
| Everything under it | `visor.morse` and `visor.reactor`, whole. |

`Date.init(year, month, day)` checks Gregorian month and day invariants and
returns `InvalidDate` for a date that does not exist. `year()`, `month()` and
`day()` read its components; today and selected days use these checked values.

`dumpScreenStyles` writes padded base-62 IDs, most significant digit first.
Every ID in the legend and grid uses the fewest digits needed for the whole
legend: one through 62 styles, two through 3,844, and more for larger legends.

### `visor.widgets`

| | |
|---|---|
| Layout | `Layout` — `horizontal`, `vertical`, `split`, `splitFixed`, `repeat`, `fitCount`, and the fields `direction`, `constraints`, `spacing`, `margin`. `Constraint` — `fixed`, `percent`, `min`, `max`, `fill`. `Direction`, `Padding`, `Align`, `place`, `offset`. |
| The widgets | `Block` (borders that may `join`, corners, several titles an edge, padding, and the window inside), `Paragraph` (wrap, alignment, scroll, `Rows` iterator), `Edges` (styled items at both edges of a row), `List` — `draw`, `visible` — with `List.State`, `List.Segment` and `List.Visible`, `Table` — `draw`, `visible` — with `Table.State`, `Table.Row` and `Table.Visible`, `Tree` — `draw`, `visible`, `rowCount`, `rowOf`, `nodeAt`, `parentOf`, `hasChildren`, `isShown`, `shownAncestor`, `firstShown`, `lastShown`, `nextShown`, `previousShown` — with `Tree.Node` (depth, and open as the program keeps it), `Tree.State` (`next`, `previous`, `first`, `last`, `parent`, `child`), `Tree.Guides`, `Tree.Symbols` and `Tree.Visible`, `Tabs`, `Gauge`, `LineGauge`, `Sparkline`, `BarChart` with `BarChart.Group`, `Chart` with `Chart.LegendPlace`, `Scrollbar` and `Scrollbar.State`, `Canvas`, `Calendar`, `TextInput` (layout, selection drawn in its own style) and `TextInput.State`, `TextInput.Buffer` — `init`, `initText`, `deinit`, `text`, `cursor`, `selection`, `selectedText`, `input`, `target`, `move`, `moveRows`, `moveTo`, `selectAll`, `selectNone`, `insert`, `delete`, `replaceAll`, `reset`, `undo`, `redo`, `canUndo`, `canRedo`, `seal`, `clearHistory`, and the field `history_limit` — with `TextInput.Buffer.Motion` and `TextInput.Range`, `LineInput` — `draw`, `at` — with `LineInput.State`, `Digits` — `draw`, `width`, `rows` — `Spinner` — `draw`, `width`, `Spinner.dots`, `Spinner.line`, `Keys`, `KeyHelp` — `draw`, `rows`, `width`, `Rule`, `Sextants`. Beside them: `Item`, `Line`, `Bar`, `Dataset`, `Axis`, `Marker`, `Date`, `sextant`. |
| Scrolling | `Scroll` and `Scroll.State`: which rows of something longer a view shows, held still while it grows. |
| What every draw fails with | `DrawError`. |

A line of mixed styles is a slice of `Window.Segment`, what `Window.print`
takes. A paragraph's `Line` holds one in place of its `text`, and wraps it as the
one text it is:

<!-- BEGIN GENERATED zig build docs -- paragraph -->
```zig
try (widgets.Paragraph{
    .lines = &.{
        .{ .text = "building" },
        .{ .segments = &.{
            .{ .text = "error", .style = .{ .bold = true, .fg = .ansi(.red) } },
            .{ .text = ": no such file: main.zig" },
        } },
    },
    .wrap = .word,
    .scroll = scroll,
}).draw(window);
```
<!-- END GENERATED -->

A table's row holds one a column, beside a footer and an alignment for each
column:

<!-- BEGIN GENERATED zig build docs -- table -->
```zig
try (widgets.Table{
    .rows = &.{
        .{ .cells = &.{ "parse", "12" } },
        .{ .segments = &.{
            &.{ .{ .text = "link", .style = .{ .bold = true } }, .{ .text = " (cold)" } },
            &.{.{ .text = "940", .style = .{ .fg = .ansi(.red) } }},
        } },
    },
    .widths = &.{ .{ .fill = 1 }, .{ .fixed = 6 } },
    .aligns = &.{ .left, .right },
    .footer = .{ .cells = &.{ "total", "952" } },
}).draw(window, &table_state);
```
<!-- END GENERATED -->

Panels that share a line overlap by it and `join`; a corner on another panel's
side is drawn as a tee:

<!-- BEGIN GENERATED zig build docs -- joined -->
```zig
const panel: widgets.Block = .{ .borders = .all, .join = true };
const left = try panel.draw(window.child(.{ .cols = 21 }));
const right = try panel.draw(window.child(.{ .col = 20 }));
```
<!-- END GENERATED -->

A `TextInput` wraps. A `LineInput` draws one on a single row that scrolls
sideways, over the same `TextInput.Buffer`:

<!-- BEGIN GENERATED zig build docs -- line-input -->
```zig
try (widgets.LineInput{
    .input = buffer.input(),
    .placeholder = &.{.{ .text = "password", .style = .{ .dim = true } }},
    .mask = "*",
}).draw(window, &line_state);
```
<!-- END GENERATED -->

Without a mask, `suggestion` shows dimmed past the text's end. The keys, and
which input they go to, are the program's.

### `visor.markdown`

| | |
|---|---|
| The widget | `Markdown` (owned `Document` with its `cells` and `alignments`, and `Document.InitError`, caller `Theme`, `Rows` iterator with `columns`, `TableLine`, `Quoted` line iterator, `Highlighter` and `CodeSpan`, wrap, scroll, code scrolling, GitHub Flavored Markdown read by datapad). |

### `visor.pictures`

| | |
|---|---|
| Encoding | `storeSixel` (an image quantized into a sixel's palette and registers), `storeIterm` (an image as a PNG file), both from an `aperture.View`. `aperture`, whole. |

### Canvas

`Canvas` draws points, lines, rectangle outlines, circles, discs, polylines
and maps in plot coordinates. A map is a slice of separate contours supplied
by the caller; there is no bundled geographic dataset. The existing
`painter(window)` writes cells immediately, with braille, sextants, blocks,
half blocks, dots or bars. Its y bounds name the bottom and top, and either may
be the larger.

<!-- BEGIN GENERATED zig build docs -- canvas -->
```zig
const widgets = @import("visor").widgets;

const canvas: widgets.Canvas = .{ .x_bounds = .{ 0, 100 }, .y_bounds = .{ 0, 100 }, .marker = .sextant };
const shapes: []const widgets.Canvas.Shape = &.{
    .{ .geometry = .{ .circle = .{ 50, 50, 30 } }, .paint = .{ .rgba = .{ 255, 200, 0, 255 } } },
    .{ .geometry = .{ .line = .{ 0, 0, 100, 100 } }, .paint = .{ .blend = .additive } },
};
try canvas.draw(window, shapes, .{}); // cells

var surface = try widgets.Canvas.Surface.init(gpa, 640, 320);
defer surface.deinit();
try canvas.draw(window, shapes, .{
    .caps = caps,
    .picture = .{ .surface = &surface, .layers = &layers, .writer = writer, .image = image_id },
});
```
<!-- END GENERATED -->

With kitty graphics and picture resources, or sixel graphics and a
`sixel_palette` among them, `draw` clears the surface, rasterizes
antialiased shapes and transmits and declares a picture beneath text through
`Layers`. Without them it draws the same shapes as cells.
Paint width is in output pixels; cell marks remain binary and use paint's
RGB foreground. Pixel blending is straight-alpha source-over (`normal`)
or saturated RGB light and alpha sums (`additive`). No glow or colour
policy is built in. Invalid coordinates draw nothing; strokes are clipped
before pixel iteration, including coverage just outside the plot.

The caller owns the surface, image ids and retirement. For repeated frames,
`canvas.raster(&surface)` paints without clearing or sending: pass its RGBA
`pixels()` and `dimensions().width` / `dimensions().height` through
`Replacement.send` and declare the replacement as usual. This keeps picture acknowledgements and swaps with
the same owner as every other picture. Surface owns its allocator, dimensions
and storage; `pixels()` lends const bytes
and `pixelsMut()` lends bytes for editing. `resize(width, height)` prepares a
cleared allocation before changing dimensions. Surface pixels stay borrowed
until `resize` or `deinit`; no painter reallocates them. `Sextants` weights picture brightness
and foreground RGB by alpha when showing an RGBA picture in cells. `examples/gallery.zig` draws cells
and rasterizes pixels with these primitives.

### Markdown

`visor.markdown` is the widget, `Markdown`, on `visor` and datapad.

`Markdown.Rows.init(&document, cols, measure)` iterates the exact rows used
by drawing and `rowCount`. Each row carries `start`/`end` ranges into
`document.text()`, borrowed `text` and overlapping `spans`, `block_index`,
`first`, and a `block` value describing its kind, quote `depth`, list
`marker`, `indent`, `task`, heading level, `table` and optional opening
`fence` (character, count and info string). Borrows live until the Document is deinitialized;
iteration allocates nothing. Code rows remain verbatim and unwrapped.

`Markdown.Document` reads text once and owns its source and runs. Its
`source()`, `text()`, `spans()` and `blocks()` return const slices borrowed
until `deinit`; span and block ranges index `text()`. `init` fails with
`Document.InitError`: memory, or one of datapad's limits on what a document
may hold, each named; `TooManyCells` is a document whose short table rows,
filled out to their headers' columns, take more than 524,288 empty cells. A widget borrows the document, takes a
`Theme`, and draws to the window's width. `rowCount(cols, measure)` uses the
same rows as `draw`, without allocation. Keep the document until its widgets
are finished, then call `deinit`. Drawing can allocate for screen links and
long graphemes, but never for parsing or layout.

`Markdown.Quoted.init(source)` reads a source line by line by quote and fence
rules of its own, for a program that shows it line by line: `next()` gives
each line's `text`, its `body` with the quote markers off, its quote `depth`,
and whether it is `code` in a fenced block (with the `fence`, and whether the
line `opens` or `closes` it). It borrows the source and allocates nothing.

<!-- BEGIN GENERATED zig build docs -- markdown -->
```zig
const Markdown = @import("visor.markdown").Markdown;

var document = try Markdown.Document.init(
    gpa,
    "# Notes\n> A **strong** point, a ~~struck~~ one and [a link](https://ziglang.org).\n" ++
        "\n- first item\n- second item\n\n```zig\nconst x = 1;\n```",
);
defer document.deinit();
const markdown: Markdown = .{
    .document = &document,
    .theme = .{
        .heading = @splat(.{ .bold = true }),
        .strong = .{ .bold = true },
        .emphasis = .{ .italic = true },
        .strikethrough = .{ .strikethrough = true },
        .code = .{ .dim = true },
        .inline_code = .{ .reverse = true },
        .link = .{ .underline = .single },
        .quote = .{ .dim = true },
    },
    .scroll = 0,
};
try markdown.draw(window);
const rows = markdown.rowCount(window.cols(), screen.measure);
```
<!-- END GENERATED -->

Code is drawn in the theme's `code` style. For a language's colours, give it a
`highlighter`: a function that is handed a whole run of code and its fence's info
string, and returns the spans that have a style of their own.

<!-- BEGIN GENERATED zig build docs -- highlighter -->
```zig
fn colours(context: ?*anyopaque, code: []const u8, info: []const u8) []const Markdown.CodeSpan {
    const mine: *Highlighting = @ptrCast(@alignCast(context.?));
    return mine.spansOf(code, info); // kept between frames
}

fn coloured(document: *const Markdown.Document, highlighting: *Highlighting) Markdown {
    return .{
        .document = document,
        .theme = .{},
        .highlighter = .{ .context = highlighting, .spans = &colours },
    };
}
```
<!-- END GENERATED -->

The document is GitHub Flavored Markdown as datapad reads it: CommonMark,
with GitHub's tables, task lists, strikethrough and autolinks. The widget
shows it this way:

- A paragraph's lines join with a space and wrap at words, splitting long
  words only between grapheme clusters. A hard line break starts a row of its
  own under the text it breaks. A blank line of the source keeps a blank row.
- ATX and setext headings draw in the style of their level.
- Each block quote draws a bar and a space, on wrapped rows too. At narrow
  widths bars clip and leave no room for text.
- A list item's marker keeps its spelling (`-`, `+`, `*`, or the number and
  its `.` or `)`), and its text and the blocks after it in the item hang under
  the text. A nested item is indented by the markers of the items it is in.
- Fenced and indented code, HTML blocks among them, is verbatim and clipped,
  never wrapped. Fence lines and info strings are hidden; the block's `fence`
  keeps them. Tabs draw to four-column stops. `scroll_columns` scrolls code
  by the column: a tab or a wide character that goes only in part leaves its
  columns still in view blank, so lines stand under each other as they did.
- Emphasis, strong emphasis, strikethrough and code spans take the
  `emphasis`, `strong`, `strikethrough` and `inline_code` roles, nested as
  the source nests them. Escapes and character references show the character
  they mean; inline HTML shows as written.
- Links, reference links, autolinks and GitHub's bare `www.` and `http://`
  addresses become OSC 8 links through `Screen.link`, to the URL the
  destination means. An image shows its description, linked to the image.
  Targets with terminal control bytes remain unlinked text.
- A thematic break draws a horizontal rule.
- A task item's mark draws as `[ ]` or `[x]` in the `task` or `task_done`
  style, the block's `task` saying whether it is done, wrapped text hanging
  under the item's text.
- A table keeps its cells in `Document.cells()` and its alignments in
  `Document.alignments()`; a `table` block says where its own begin, and every
  row has as many cells as the header. `\|` is a pipe in a cell, in a code
  span too. The spec's table and task list examples (GFM 0.29, 198–205 and
  279–280) are part of the suite.
- A table draws its columns side by side, `│` between them and a `─┼─` rule
  under the header, in the `table_header` and `table_border` styles. Each
  column is as wide as its widest cell when they all fit; otherwise columns
  narrower than an even share keep their width and the rest share what is
  left, their cells wrapped at words and every row as tall as its tallest
  cell. Rows carry a `table` line saying which row and which of its lines
  they are, and `Rows.columns()` the widths. The first `table_columns` (64)
  columns are drawn.

There is no syntax highlighting, no picture for an image, and no filesystem
link resolution. The caller supplies every style; the default roles are
neutral. Inline roles add enabled attributes to their block's style and
replace colours they set. Quote, marker and rule roles style their own
structural marks. `examples/gallery.zig` includes a themed document.

## Scope

- **No widgets in the base.** They are `visor.widgets`, in the same module, and no file of the base imports them.
- **No event loop and no threads.** A base layer that owns the loop cannot be used by a program that already has one. `Terminal` does what it is called for, and its `next` and `read` are reads, not a loop: the program decides where they run, what waits on a queue and what an event means.
- **No widget whose substance is handling keys, focus or a clock.** Those are three quarters event handling, and the program has the loop. `Keys` shows which keys work and handles none; `TextInput` says where the cursor lands, and `TextInput.Buffer` does the edit a key asks for (insert, delete by a motion, select, undo, redo, on whole clusters), but which key asks for which is the program's.
- **No constraint solver.** Fixed, percent, floor, ceiling and share cover what a screen layer owes.
- **No colour guessed from the environment.** Every colour is fitted to the profile the caller or the probe chose (`Caps.colorProfile`); one already in that form is written as given.
- **Pictures without decoding.** Kitty placements, sixel pixels and iTerm2 encoded image files share `Layers`; cell pictures use the widgets. Visor decodes no image file; `visor.pictures` encodes the two forms sixel and iTerm2 take, through aperture. iTerm2 source cropping and pixel offsets must be applied by the caller before storage; inline protocols paint in the order `Layer.order` gives, then as declared, and do not offer kitty's independent text-underlay placements.
- **Two places for a screen.** The alternate screen, or inline at the prompt, with rows printed above it into the scrollback. Inline mode knows no row of the terminal by number: it has no scroll detection, and after the terminal itself is resized its origin is wherever the terminal put the saved cursor.
- **No 32-bit targets.**

## Platforms

| Platform | Tested |
| --- | --- |
| Linux | `ubuntu-latest` in CI, every tier; `ubuntu-24.04-arm`, musl, riscv64 under QEMU and FreeBSD under KVM nightly |
| macOS | `macos-latest` in CI, every tier |
| Windows | `windows-latest` in CI, every tier; `windows-11-arm` nightly |

Everything but the terminal and shared memory is arithmetic and bytes, so the
same source builds wherever Zig does; `bay check -Dtarget=...` compiles the
suites and the examples without running them, and the release tier does that for
`x86_64-linux-gnu`, `aarch64-linux-gnu`, `x86_64-linux-musl`,
`x86_64-windows-gnu`, `aarch64-windows-gnu`, `x86_64-macos` and `aarch64-macos`.

The memory a picture is shared through is made in `src/layer/shm.zig`. `Tty`
reaches the terminal through `conduit.tty`, which owns the terminal's calls for
this package and for programs that run a child on a pseudo-terminal alike. It is
compiled on all three platforms in CI, and on Linux and macOS the suite runs it
against a pseudo-terminal conduit opens: the size with its pixels, entering and
leaving, the panic path's way back, and a resize waking `Input`. On Windows the
suite runs what needs only the console it was started in: raw mode and the way
back, and a changed window waking `Input`. Drawing to a console and reading keys
from one are compiled there and not run.

## Built with

- [Zig](https://ziglang.org) 0.17.1 and its standard library.
- [morse](https://github.com/pedronaugusto/morse) writes every escape sequence and
  parses every reply; [conduit](https://github.com/pedronaugusto/conduit)'s
  `conduit.tty` makes the terminal's own calls;
  [xenoglyph](https://github.com/pedronaugusto/xenoglyph) segments and measures clusters;
  [datapad](https://github.com/pedronaugusto/datapad) reads Markdown for `visor.markdown`;
  [aperture](https://github.com/pedronaugusto/aperture) makes PNG files and sixel palettes for `visor.pictures`.
- [preflight](https://github.com/pedronaugusto/preflight) runs the source checks,
  the tests and CI, and [shakedown](https://github.com/pedronaugusto/shakedown) holds the
  tests' clocks and fault plans. Both are dev dependencies, which
  [bay](https://github.com/pedronaugusto/bay) gives visor's own development and a project
  that depends on visor never sees.
- [Ghostty](https://github.com/ghostty-org/ghostty)'s `libghostty-vt` is the
  emulator the conformance build compares against, fetched only for that build.

## Testing

Development runs through bay.

`bay check-consumer`, part of the lint `bay ci` runs first,
builds a project that depends on visor with only visor's own dependencies
present, so nothing visor fetches for its CI is needed to build on it. The
project takes `visor.markdown` and `visor.pictures` from the functions that make
them, asking each twice for its one module. A second project imports `visor`
and nothing else, and builds with neither datapad nor aperture there to fetch.

`bay test` runs the suites of `visor`, `visor.markdown` and `visor.pictures`,
and the examples. The suites run under `std.testing.allocator`, so a leak or an
invalid free fails the test rather than the process.

[CI](.github/workflows/ci.yml) runs in tiers. A pull request, a push to a
`land/` branch and a weekly run on `main` take the `ci` tier: the source checks
on Ubuntu, the suites in Debug on Ubuntu, macOS and Windows, and the conformance
build on Ubuntu and macOS. A push that changes only documentation runs nothing.
The release tier runs before a tag: the source checks, the suites in Debug on
Ubuntu, in ReleaseSafe on all three and in ReleaseFast on Ubuntu, the cross
builds, and `bay hardened`, the suites with safety on and
`std.testing.allocator` on shakedown's quarantine. A nightly run adds arm64
Linux and Windows, musl, riscv64 Linux under QEMU, FreeBSD in a virtual machine,
coverage, the suites under ThreadSanitizer (`bay hardened-tsan`) and the
properties under Zig's fuzzer (`bay hardened-fuzz`).

`bay bench` builds visor's own benchmarks in `bench/` in ReleaseFast and
runs them: every drawing-core workload and every public operation, checked by
an independent decoder before they are timed. `bay test` checks and runs
each once on the smallest grid, and runs the decoder's own tests.
[`bench/README.md`](bench/README.md) says how to run them by hand.

The headline test is a round trip. Random grid operations are drawn, the bytes
are fed to the emulator this package ships, and the grid it rebuilt is
compared with the one that was drawn — cell by cell, covered columns included,
because a grid compared as a string is exactly where a covered column goes
missing — and the cursor with it, whether it shows, where and in what shape.
Four properties come out of the one generator: the terminal shows the
screen, a second draw writes nothing at all, a repaint recovers from a
previous frame corrupted on purpose, and a terminal given one repaint of the
final screen agrees with the terminal given every frame. All four run three
times: against a terminal measuring by codepoint, a terminal measuring by
cluster, and a terminal measuring by codepoint that is told every width,
because the rule that repaints a drifting row exists for the case where the
two disagree, and the protocol is the other way to settle it. The first three
run again for an inline screen, taken at a cursor the prompt left somewhere
down a taller terminal and growing and shrinking between frames, with the
rows above it checked after every frame and the cursor below it at the end. And once more
across resizes: the terminal takes a new size first and keeps what fitted,
frames drawn at the old size land after it, a drag passes through sizes the
program never hears of, and the next frame at the size the program was told
must leave the terminal showing exactly the screen.

`bay conformance` runs the same four properties again, over the same
inputs, against a terminal emulator that is not this one's. `Term` ships with
this package, so a property that compares the renderer with it compares two
readings of the same specifications by the same hand; the conformance build
compares the renderer with the terminal inside a shipping emulator, read
through its own grid — every column's grapheme, its width, its style and its
link, with two links that differ only by their `id` being two links. It is a
build of its own under `conformance/`, with its own manifest pinning that
emulator by commit, so no build of a program on this package fetches or
compiles one. The resize property runs there too, against the emulator's own resize,
with pictures placed and moved across it and checked where the emulator has
them; and the probe's questions go to the emulator and its answers back. CI
runs it on Linux and macOS.

Every widget is tested the same way round: drawn into a grid, rendered to
bytes, fed to the emulator, and the picture the terminal shows compared with
the picture it should be — then drawn again, which must write nothing. A test
that asserts on the cells a widget wrote has proved half of what a program
runs.

The pictures get the same treatment: random placements, moves, deletions,
stacking changes and acknowledgements over the layers, with text drawn beside
them, checking that a frame with nothing new writes nothing, that the text
pass is whole before the first graphics command, and that a deletion happens
only for a picture that left and names it alone.

`Terminal` is tested over a pseudo-terminal: what the far end is sent, and the
mode the near end is left in, when `open` fails at any allocation or its first
write, when the program panics before its first frame, when a frame's write
stops half way, and when answers come late or keys come early.

Input and typed text are fuzzed as well: random streams, pushed through a
pipe and read in pieces of every size, must come out of `Input` as the events
the parser makes of the whole stream; and random text — wide and combined
clusters, both kinds of line end, bytes that are not UTF-8 — must lay out in
`TextInput` with every byte in exactly one row and every cluster boundary a
place that leads back to it, or to the first of the clusters before it that
take no columns. Random edits to a `TextInput.Buffer` must undo back through
texts it held, in order, to the first, and redo to the last; trees
of random shape, opened at random, must walk as a slow reading of the same
nodes says; random Markdown sources of pipes, delimiter cells, task marks and
inline markup must keep every range in bounds and draw the rows they count.
Text no one cleaned — marks that begin a segment, C1 controls, bytes that
are not UTF-8, zero-width and joining clusters — is drawn through the text
widgets under every width method and must round-trip like any other frame,
and arbitrary bytes fed to `Term` must leave its grid's invariants whole. Text
cut at every byte and fed to it in pieces must leave the screen it leaves whole.

Rows printed above an inline screen are fuzzed against the emulator — any rows
on any screen at any place in the terminal read back above it — and run once
more against the second emulator with its scrollback on, where every row
printed must be found, in order, above the screen. The reader's tables and task
lists are held to the GFM spec's own examples, written back as the HTML
cmark-gfm writes.

Beside it: byte-exact tests on what each mechanism writes, a grid fuzz that
checks the invariants and the damage map after every operation, a
`checkAllAllocationFailures` pass on `init`, `resize`, `intern` and
`compactPool`, and budgets — a full repaint at 120×40 writes fewer than 8 100
bytes, a frame in which one cell changed fewer than 64, and a frame in which
nothing changed writes nothing. The round trips are shakedown `check`
properties: on every run each takes 256 seeded cases, a failure shrinks to a
minimal tape, and `bay test --fuzz` keeps searching. Each property has a
test beside it that counts its draws and fails unless they cover every size,
every operation and every grapheme it can ask for.

What a frame costs, measured here on a 200 by 50 grid of 10,000 cells, ReleaseFast
on an Apple M3 Max, best of five passes of a thousand frames each:

| Frame | Time | Bytes |
|---|---|---|
| The whole grid repainted | 170 µs | 43,404 |
| 100 cells changed at random | 69 µs | 4,047 |
| The grid scrolled one row, repainted | 267 µs | 43,304 |
| The same, with `Caps.scroll_detection` | 154 µs | 878 |
| A page of widgets drawn into a blank grid | 257 µs | 2,445 |
| Nothing changed | 0 | 0 |

## Licence

MIT. See [LICENSE](LICENSE).
