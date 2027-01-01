# Changelog

All notable changes to this project are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project
adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [0.10.0] - 2027-01-01

### Breaking

- visor is on reactor 0.14, conduit 0.15 and datapad 0.4: a program that uses one of them beside it moves to it.

### Changed

- Pins reactor 0.14.0 and datapad 0.4.0; developed on preflight 0.28.1.

## [0.9.0] - 2026-12-31

### Breaking

- visor is on morse 0.12.0 and aperture 0.5.0, each a new breaking line: a program that uses either beside visor needs that one.

### Added

- `Caps.program_status`: the terminal takes the Program Status Protocol's reports (`morse.program_status`), as it
  answered `Caps.Probe`.

### Changed

- Pins reactor 0.13.2 and conduit 0.14.1; developed on preflight 0.28.0.

## [0.8.0] - 2026-12-29

### Added

- `widgets.Line.segments`, a paragraph's line as runs in styles and links of their own, in place of `text`. The runs wrap, scroll and align as the one text they make: a word that goes on in the next run is not broken where they meet.
- `widgets.Table.Row.segments`, a row's cells as runs in styles and links of their own, in place of `cells`, which may be left out.
- `widgets.Table.footer` and `footer_style`, a row under the others that does not scroll; `aligns`, an alignment for each column.
- `widgets.Table.State.column` with `nextColumn` and `previousColumn`, and `widgets.Table.column_style` and `cell_style`, how the selected column and the cell in it and the selected row show.
- `EscapedText`, text with escape sequences in it, such as another program's coloured output. It reads SGR and OSC 8 and passes over every other sequence. `width`, `fit`, `skip` and `rows` measure and cut it as the text without its sequences, each part beginning in the style and link the whole has there; `segments` gives its runs for a window; `write` spells it again for a terminal with nothing but styles, links and text.
- `RowsOf`, `TextClusters` and `Cluster`, the rows of a wrap one at a time over a source of clusters.
- `widgets.LineInput`, a `TextInput` on one row that scrolls sideways to keep the cursor in it, with a `mask` for a password, a `placeholder` while it is empty and a `suggestion` past its end. `at` gives the byte offset under a click.
- `Terminal.lend` gives the terminal to another program, such as an editor, as this one found it, and `Terminal.takeBack` takes it again: raw, the screen and the modes last asked for, what the other program left on turned off, the next frame drawn whole at the size it has by then. `Terminal.stop` is the two around SIGTSTP, for Ctrl+Z; it is `error.Unexpected` where the system refuses the signal and the program was not stopped.
- `widgets.Spinner`, a mark that turns while something is under way. The program gives the step, so it has no clock; the frames are `Spinner.dots`, `Spinner.line` or the program's own.
- `widgets.List.margin`, `widgets.Table.margin` and `widgets.Tree.margin`, rows kept in view on both sides of the selection.
- `widgets.List.from_bottom`, a list whose first item is on the window's last row, the others going up from it.
- `widgets.Keys.ellipsis`: keys that do not fit are left out whole, from the last, and it is drawn after the ones that do.
- `widgets.KeyHelp`, every key in columns, a group a column, dropped to fit in the same way.
- `Markdown.highlighter`, a `Markdown.Highlighter`: a function of the program's that gives the styled spans, each a `Markdown.CodeSpan`, of a run of code from its text and its fence's info string. `Markdown.Document.Block.code`, a `Markdown.Document.Code`, is the run a line of code is in.
- `widgets.Chart.legend_place`, the corner or the side of the plot the legend is on.
- `widgets.BarChart.groups`, bars in groups with names of their own, on one scale, `group_gap` between them. `bars` has a default, for a chart that has groups.
- `Window.Border.join` and `widgets.Block.join`: boxes that overlap by a row or a column share the line, and a corner on another box's side is drawn as a tee, by the box-drawing lines already on the grid.
- `widgets.Block.titles` and `titles_bottom`, more titles on an edge, side by side; `widgets.Block.Title.segments`, a title as runs in styles of their own.
- `widgets.Digits`, a number three rows tall in half blocks, for a clock or a total. Where the window has no room for all of it, it is the text as it is.

### Changed

- `wrap` by word, and with it `wrapClusters`, `RowsOf`, `EscapedText.rows`, `widgets.Paragraph` and `Markdown`, begins a word longer than the whole row where it stands, beside the word before it, as `Window.print` does: `a bcdef` in four columns is `a bc` and `def`, where it was `a`, `bcde` and `f`. This changes what is drawn for such text, in as many rows or fewer. The rows `wrap` counts are the rows `Window.print` fills at every width of at least one column.
- `Markdown.Document.text()` has a newline after each line of code, outside every block and span, so that a run of code is one range of it.
- Pins aegis 0.7.0, morse 0.11.0, conduit 0.14.0, reactor 0.13.0, warp 0.8.0, xenoglyph 0.8.0, datapad 0.3.0 and aperture 0.3.0.

### Breaking

- `widgets.Paragraph.Rows` holds the base's row iterator in one private field, `own_rows`, in place of the private fields `widgets.Paragraph.Rows.own_text`, `widgets.Paragraph.Rows.cols`, `widgets.Paragraph.Rows.mode`, `widgets.Paragraph.Rows.measure`, `widgets.Paragraph.Rows.base`, `widgets.Paragraph.Rows.buf`, `widgets.Paragraph.Rows.have`, `widgets.Paragraph.Rows.own_at` and `widgets.Paragraph.Rows.last`. `init` and `next` are as they were.
- `Terminal`, which `Terminal.open` makes, holds two more private fields, `Terminal.own_mode` and `Terminal.held`; the second is in place of the private field `Terminal.left`.
- `Terminal.Options.file` is gone: a terminal that is open already is given to `Terminal.adopt(gpa, io, file, options)`, which is `Terminal.open` for it. It is owned from the moment `adopt` succeeds, and still the caller's when it fails, as before.
- `Layers`, which `Layers.init` makes, holds two more private fields, `Layers.departed` and `Layers.cut`.
- `Renderer`, which `Renderer.init` makes, holds four more private fields, `Renderer.cut`, `Renderer.linked`, `Renderer.switched` and `Renderer.wrapping`.
- `Term`, which `Term.init` makes, holds one more private field, `Term.text_open`.

### Fixed

- `restoreGlobal`, `Panic`, `Tty.restore`, and `Terminal.leave`, `lend` and `close` after a write that failed give the screen and the input back when the terminal got only a part of a picture or another control string: the string is ended first, and a link that was open is closed.
- `Terminal.close` leaves a cancel that comes while it writes to its task, which sees it at its next wait.
- `Terminal.takeBack` ends a control string and closes a link that the other program left unfinished.
- `Renderer.leave`, `Session.leave` and the next frame, after a frame or a `leave` whose write failed, first end the control string and the link it may have been cut in. After a picture whose write failed, the next command or frame ends that. So do `Renderer.enter`, `setModes` and `setCaps`, and those of `Session`.
- A link and mode 2027 that a frame was cut in are put right by the next frame and by `Renderer.leave` also where `Renderer.setCaps` has turned links off or changed the width method since.
- Mode 2027, which is off around some clusters while they are written, is on again for the next frame after one whose write failed there, and after `Renderer.leave` as it was found.
- A row with a cluster the terminal may count wider than the measure it is drawn by, such as U+26A0 U+FE0F measured by codepoint, is written with wrapping off (mode 7), in a frame and above it by `Renderer.printAbove`: what the terminal has no room for goes over the last column, and no other row changes or scrolls. Wrapping is on again after the row, for the next frame after one whose write failed there, and after `Renderer.leave`, `Terminal.lend` and `restoreGlobal`. A frame with no such row writes what it wrote.
- A frame, a picture sent and a picture freed that find no memory leave nothing of themselves in the writer when it is an `Io.Writer.Allocating`, as `Terminal.writer` is. A frame that failed so takes no rows for an inline screen and prints none above it.
- A character of two columns with the text selector, such as U+231A U+FE0E, is drawn in its one column on a terminal that prints codepoint by codepoint: in the last column it does not wrap to the next row, and anywhere else the cell on its right stays. In a row that is nothing but such characters, or on a screen one column wide, the terminal has no room to narrow the last one, and its column is blank.
- A run of one character whose width the terminal is told (`Caps.explicit_width`) is written out in full, each copy with its width, and not with `REP`, whose effect after a control string no standard gives.
- Cells side by side that a terminal measuring clusters would each join to the one before, such as three pieces of an emoji cut after its joiners, are each in the cell they were given.
- Measured by cluster, a Hangul vowel or final with a spacing mark after it, which no terminal gives a cell, takes no column and is not drawn, and what follows it is in the column it was given.
- Text fed to a `Term` in pieces leaves the screen and the cursor it leaves fed whole, wherever it is cut, under every width method: a mark, a joiner, a selector or the second half of a flag that arrives later goes into the cell of the cluster it goes on from.
- `Term.feed` that finds no memory holds nothing back for the next one, and its doc says what was acted on.
- `Term` with wrapping off (mode 7) writes a character past the last column over that column, as terminals do. A wide character has no room there and is not drawn.
- `Term` prints codepoint by codepoint, as terminals do. A flag printed beside a cell that holds one regional indicator gives that cell its first half and keeps the second in a cell of its own, and a mark after bytes that are not UTF-8 stays with the replacement character.
- `Window.print` gives a cluster wider than the window the row `wrap` gives it, with no empty row before it, and `overflow` is true. In `wrap`, characters that take no column before such a cluster are on its row.
- `Layout.fitCount` of parts of no cells along the longest axis is 65535, the most there are.
- A reported size of no columns or no rows is a size not known, wherever it comes from: `Winsize.update` and `Session.handle` keep the one they have, and `Input.next` gives no `resize` event for it.
- `widgets.Paragraph.scroll_columns` and `Markdown.scroll_columns` keep under each other what stands so unscrolled: a wide character, or a tab in code, that is only partly scrolled away leaves its columns still in view blank, in its style.
- `Layers.clear` takes pictures off by the protocol they were placed with, where the capabilities it is given have changed since.
- A picture on the screen under an id whose next picture could not be sent, by `Layers.transmit` or `transmitPrepared`, is deleted by the next frame when it is no longer declared, and placed again when it is.
- `Layers.deleteImage` before the terminal has answered for the picture: the answer, when it comes, says nothing about a picture sent since under the same id, nor about shared memory. Each picture is settled by its own.
- Every motion of a `TextInput.Buffer` lands on a cluster boundary, also from a cursor that an edit left inside a cluster: after a space between two halves of a flag is deleted, a step right goes to the end of that flag, and `delete(.right)` takes nothing of the next one. A step off a selection does so too. `TextInput.next` and `wordEnd` read the clusters from the line's start, as `prev` and `wordStart` do, and `lineEnd` from between a carriage return and its newline is before both.
- `TextInput.Buffer.replaceAll("")` on an empty text is no edit: there is nothing more to undo after it, and what was undone can still be redone.

## [0.7.1] - 2026-12-27

### Changed

- The README opens its usage with a short whole program, `examples/quickstart.zig`, which the tests run.
- Every name a module exports has a doc comment.
- Pins reactor 0.11.3, conduit 0.13.1, warp 0.7.0 and aperture 0.2.2.

## [0.7.0] - 2026-12-26

### Added

- `Terminal`, this program's terminal whole: `open` takes it, asks what it can do and fits the input modes to the answers; `begin`, `present` and `next` are a program's loop; `close` gives it back as it was found. Events that arrive while it is asked are kept and come first, in order. A program with a loop of its own calls `read` on a reading task and `handle` on the loop's.
- `examples/queue.zig`, a reading task and another source of messages on one queue. `examples/live.zig` is written on `Terminal`.
- `markdown(dep)` and `pictures(dep)` in `build.zig`, which make `visor.markdown` and `visor.pictures` on the first ask.
- `Measure`, how text is measured: the `Method`, and how wide an ambiguous character is (`Ambiguous`, `.narrow` or `.wide`). `Measure.wcwidth`, `Measure.unicode` and `Measure.explicit` are the methods with ambiguous characters narrow.
- `Caps.ambiguous`, how many columns the terminal gives an ambiguous character, `.narrow` by default. The probe leaves it alone, so a late answer about mode 2027 keeps the program's `.wide`.
- `Caps.measure()`, the `Measure` a screen drawn for these capabilities holds.
- `Renderer.capabilities()`, what every frame is drawn for. The renderer holds the only copy, so a frame cannot be drawn for others than were entered.
- Widgets keep their shape on a terminal whose ambiguous characters are wide: a default glyph that is wider than its place there is drawn in ASCII (`|`, `-` and `+` for lines and corners, `#` and `.` for full and empty blocks, `*` for a bullet), and a canvas, a chart and `Sextants` draw braille in place of blocks. A glyph the program gives is drawn as given.
- `Session.setRows(rows)`, how many rows an inline screen takes, at most the terminal's; null is all of them. The next `resize` applies it.
- `Session.mousePixels()`, whether the terminal was asked for mouse reports in pixels: `parser.mouse_pixels = session.mousePixels()` for a program that feeds its own `morse.KeyParser`.
- `Input.Options.escape` is 20 ms unless the program says otherwise.
- `visor.reactor`, whose `Wake` `Tty.resizeWake` returns, and `visor.pictures`'s `aperture`, whose `View` `storeSixel` and `storeIterm` take.
- A limit on the size a terminal may report: `Session.max_cells`, 1048576 cells, set by `Session.setMaxCells` or `Terminal.Options.max_cells`. A larger size is left out and the grids stay as they are; before, twenty bytes from the other end of a connection could ask for some 275 GB.

### Breaking

- `Markdown.Document.InitError` gains `TooManyCells`, datapad's limit on the empty cells short table rows are filled out with, 524,288 in a document: the cells a document holds are bounded by its size. A switch over its errors names it.
- `Screen.method` is `Screen.measure`, a `Measure`. Write `screen.measure = caps.measure();` for `screen.method = caps.width_method;`.
- `Term.setMethod` is `Term.setMeasure`.
- `width`, `graphemeWidth`, `wrap`, `fit` and `fitEnd` take a `Measure` in place of a `Method`. A literal such as `.unicode` still compiles.
- `disagrees(grapheme, ambiguous)` and `Parts.init(grapheme, ambiguous)` take how wide an ambiguous character is, which `Parts` holds as `ambiguous`.
- Widget calls that took a `Method` take a `Measure`: `widgets.Keys.width`, `widgets.Tabs.spanOf`, `widgets.Tabs.indexAt`, `widgets.Tabs.width`, `widgets.Edges.width`, `widgets.Paragraph.rowCount`, `widgets.Paragraph.Rows.init`, `widgets.TextInput.rows`, `widgets.TextInput.rowCount`, `widgets.TextInput.place`, `widgets.TextInput.at`, `widgets.TextInput.Buffer.moveRows`, and in `visor.markdown` `Markdown.rowCount` and `Markdown.Rows.init`, which is `RowIterator.init`. The `method` field of the row iterators, `widgets.Paragraph.Rows`, `widgets.TextInput.Rows` and `Markdown.Rows`, which is `RowIterator`, is `measure` (`widgets.Paragraph.Rows.method`, `widgets.TextInput.Rows.method`, `Markdown.Rows.method`, `RowIterator.method`).
- `Renderer.init` takes the capabilities: `init(gpa, size, caps)`.
- `Renderer.enter(w, mode, modes)`: no `caps`.
- `Renderer.draw(w, screen, layers)`: no `caps`.
- `Renderer.printAbove(w, lines, screen, layers)`: no `caps`.
- `Renderer.setCaps` works before entering, where it writes nothing, and no longer returns `NotEntered`. When its write fails the capabilities stay as they were, and the same call again writes what is missing.
- `Renderer.Entered.caps` is gone; use `Renderer.capabilities()`. The private field `Session.caps` is gone too; use `Session.capabilities()`.
- `Renderer.Error` has `MeasureMismatch`: `draw` and `printAbove` refuse a screen measured otherwise than the renderer's capabilities, before writing anything. `Renderer.PrintError` and `Session.Error` have it with them, so a switch over what `Renderer.leave`, `Session.draw`, `Session.handle`, `Session.resize`, `Session.setCaps` or `Session.leave` fails with names it.
- `Input.next(io, timeout)` returns an optional: null when the timeout passes before an event is framed, and never null with `.none`. Write `(try input.next(io, .none)).?` for `try input.next(io)`.
- `Input.nextWithin` is gone; use `next`.
- `Session.enter` and `Session.setModes` take a `?*Input` in place of a `*morse.KeyParser`, and set the unit it reads the mouse in. Pass null when the program feeds its own parser, and set `parser.mouse_pixels = session.mousePixels()` after the call.
- `Session.enter` and `Session.setModes` ask the terminal only for modes it has: keyboard flags need `Caps.kitty_keyboard`, and `.sgr_pixels` needs `Caps.sgr_pixels` and a known cell size and is `.sgr` otherwise. Call `setModes` with the same modes once more is known.
- `Input.setMousePixels` and `Input.mousePixels` are gone; `Session.enter` and `Session.setModes` set the unit.
- `dep.module("visor.markdown")` is `@import("visor").markdown(dep)` in `build.zig`. It is null while datapad is not fetched, which Zig then does, and configures again. A program that asks for neither module fetches neither datapad nor aperture.
- `dep.module("visor.pictures")` is `@import("visor").pictures(dep)`, the same way.
- `Tty.enter` is gone; use `Terminal.open`.
- `Tty.leave` is gone; use `Terminal.leave` or `Terminal.close`.
- `Tty.EnterError` is gone with `Tty.enter`.
- `visor.morse` is morse 0.10.0, whose CHANGELOG lists its new names: the graphics names are in `morse.graphics` and the Windows console's in `morse.console`, and `cursorTo` and `cost.cursorTo` take a `Position`. Here `ImageIds.init` takes a `morse.graphics.QueryImageId`, `Layer.source` is a `morse.graphics.Rect`, `Transmit.format` a `morse.graphics.Format`, and `Layers.ack` takes a `morse.graphics.Response`.
- The rest changed in its written type alone, and is used as before. Picture ids, placement ids and pixel sizes are `morse.graphics.ImageId`, `morse.graphics.PlacementId` and `morse.graphics.Pixels` (`ImageId`, `PlacementId`; `Image.id`, `Image.width`, `Image.height`, `Layer.image`, `Layer.placement`, `Layer.x_offset`, `Layer.y_offset`, `SharedObject.id`, `Prepared.id`, `Transmit.width`, `Transmit.height`, `ImageIds.first`, `ImageIds.last`, `ImageIds.next`, `ImageIds.graphics_id`, `ImageIds.acquire`, `Replacement.current`, `Replacement.pending`, `Replacement.own_current`, `Replacement.own_pending`, `Replacement.Sent.id`, `Layers.storeSixel`, `Layers.storeIterm`, `Layers.image`, `Layers.transmit`, `Layers.prepare`, `Layers.ready`, `Layers.retire`, `Layers.retired`, `Layers.deleteImage`, `Layers.undeclare`, `widgets.Canvas.Picture.image`, `widgets.Canvas.Picture.placement`, and `storeSixel` and `storeIterm` of `visor.pictures`). Of the private fields, `Graphemes.ascii_at`, `Renderer.drifted` and `Renderer.method` are gone, and `Tty.saved` holds no second mode where one handle is both input and output.

### Changed

- Pins aegis 0.6.0, morse 0.10.0, conduit 0.13.0, reactor 0.11.1, warp 0.6.0, xenoglyph 0.7.0, datapad 0.2.0 and aperture 0.2.1.
- `check-consumer` is the one check of what a consumer builds: preflight's builds a project on `visor` alone from a store that holds neither datapad nor aperture, and asks `markdown` and `pictures` twice for one module. The development build's `check-markdown-consumer` and `check-pictures-consumer`, which held the same, are gone.
- An unwrapped `Paragraph` reads only the rows it draws, as far as the window's edge: a row above `scroll` costs the search for its newline, and `rowCount` counts newlines, so a long log costs the same wherever it is scrolled to but for that search. `wrap` under `.none` passes over what it drops the same way.
- `Screen.write`, `Window.write`, `Window.print`, `writeScaled` and a cell handed to a screen check a grapheme that is not ASCII once and measure it once by each width model; `Term` measures what it prints once as well.
- A border checks each of its glyphs once, however long its sides are, and `Window.fill` its cell once where it lays wide or scaled cells or draws in an ink.
- `Rule`, `Gauge`, `LineGauge`, `BarChart`, `Sparkline`, `Scrollbar`, a chart's axes and the rules of a Markdown document check a glyph once for each run of it they draw, and a `Gauge` writes each cell under its label once: one that has no label and has not moved marks no damage, and an ink sees a cell of the bar as the bar alone, not as a blank before it.
- A frame cleared and drawn the same writes nothing on a sixel or iTerm2 terminal, as on any other: the declared pictures and the text go out again only when a cell or a placement changed.
- A scroll of the screen's whole width repairs only the rows beside its edges, where a glyph can be torn, so its repair costs the same however tall the screen is.
- `Screen.scroll`, `Window.scroll` and `Screen.clear` store and mark each row they change in one piece, from its first changed cell to its last.
- `fit` reads a string only as far as the columns it has, however long the string is.
- `List` and `Tree` read a run and an aside, `Table` a cell and `Block` a title, only as far as the columns they are drawn in, however long the text is.
- `Markdown` reads a wrapped table cell once more to draw it, each line from where the one above it ended, so a table row costs its lines and not their square.
- `TextInput.draw` reads the text once, and from the first row it shows, where it read the whole text three times; `TextInput.place` stops at the cursor's row and `Buffer.moveRows` at the row it moves to.
- A `Canvas` circle or disc drawn in cells tests the marks around it, where it tested every mark of the window.
- `Canvas` lines and polylines whose points are inside the plane are drawn from the points as they are, with no clipping arithmetic.
- A line on a `Canvas` pixel surface visits in each row the pixels beside it, where it visited the whole box around it: a slanted line costs its length and not its area.
- A sixel picture stored as indexed pixels is sent in the registers its pixels name, with no color looked up a pixel; one with more registers than the terminal has finds the nearest of each once.
- `Layers` keeps one buffer to cut sixel pictures in, as long as the largest one's pixels, where it kept one of four bytes a pixel for every picture.
- Under mode 2027 a frame holds each cluster that is not ASCII against the cell on its left once, where it did so twice.
- With `Caps.scroll_detection`, a frame in which fewer than two rows changed is not searched for a scroll, however many rows were cleared and drawn the same.

### Fixed

- The mouse's unit can change while another task is in `Input.next`: it is atomic, and the reports parsed after the change are read in it.
- `Input.next` settles a lone `ESC` (or `ESC [`, `ESC O`) once `Options.escape` has passed since it was held, however many calls that takes: a program that polls at a frame's deadline, shorter than the escape timeout, gets the Escape key. A resize or a console record that is no key does not start the timeout again. Bytes already waiting are read first, so a sequence whose rest came between two calls is still that sequence.
- A frame written as a scroll (`Caps.scroll_detection`) places every kitty picture again after it: the terminal moves its pictures with the rows, and each stays where the program declared it.
- `Caps.su`, `Caps.decstbm`, `Caps.ech` and `Caps.hpa` decide what a frame is made of, as their docs say: without `su` no frame is written as a scroll, and without `decstbm` only one of the whole screen; without `ech` a run of blanks inside a row, and the cells `Layers.clear` blanks, are written as blanks; without `hpa` a move is relative or names the row as well. `su` and `decstbm` are off until the program sets them, so a program that turns `scroll_detection` on sets them too, for a terminal that has the sequences.
- On Linux a picture's shared memory is had whole before any of it is written: one that `/dev/shm` has no room for goes in the escape code, from `Layers.transmit` and `Layers.prepare` alike, and leaves no object behind.
- `Window.print` and `printSegment` under `.word` break where a word ends at the window's edge: the spaces after it are the break, as in `visor.wrap`, and take no cell of the next row, no row of their own, and are not an overflow.
- `Term` passes over a device control string (a sixel, `ESC P ... ST`), and the two other strings it does not act on (`ESC X`, `ESC ^`), whole, where it is fed: a frame with a sixel picture reads back equal to the screen it drew.
- `TextInput.at` answers with a place in the row it is asked for: past the end of a row that ends on a soft break it is the row's last cluster, where it was the next row's start. `TextInput.Buffer.moveRows` moves up past a wrapped row shorter than the column it keeps to, and down onto it; a click right of such a row lands on it.
- `Graphemes` reads its string as it is walked, where `init` read all of it, so laying out one long line of ASCII costs its length: `TextInput` (its rows, `place`, `at`, `moveRows` and `draw`) and `Paragraph.Rows` read the rest of the text again for every row, or every 32 rows, they broke.
- `Paragraph.scroll_columns` comes off every row, the ones a newline inside a `Line` begins included, where it came off the line's first row alone and could take whole rows with it; `rowCount` is the same however far the paragraph is scrolled sideways.
- `Canvas.draw` draws cells on a sixel terminal when its `Picture` has no `sixel_palette`, as it does on an iTerm2 one, where it failed with `InvalidImage`.
- `Chart` draws both axes' titles, with labels or without: the x axis's at the end of its line, the y axis's on a row of its own above the plot. The x title was never drawn, and the y title was drawn over the top label, or not at all without labels.
- `TextInput.Buffer.reset` and `replaceAll` change nothing when their allocation fails: the text, the cursor, the selection and the history stay as they were. Undoing a `replaceAll` puts back the selection it replaced, as undoing any other edit does.
- A border glyph the screen's width method gives three columns or more is skipped like any other a cell cannot hold, where it stopped the program.
- `wrap` gives no empty row for spaces past a row's edge that end a line or the string: "hello " in five columns is one row, and so are a `Paragraph`'s and a Markdown table cell's. The slice that holds every row is `str.len + 1` long, as its doc now says.
- `Window.print` under `.none` drops the rest of a line that does not fit and goes on at the next newline, as `wrap` does, where it dropped every line after it. The segments that continue a line cut short are part of what is dropped.
- `Window.print` and `printSegment` under `.word` keep the spaces that begin a line, as `wrap` and `Paragraph` do, where they dropped a line's indentation.
- `BarChart` draws a value and a label inside their bar: a decimal that does not fit whole is left out, and a label or a `Bar.text` is cut at the bar's width, where neighbouring numbers and names ran together. A lying bar's label and text take its own row alone.
- Pictures on an inline screen are placed on the screen's own rows. They were placed at absolute rows of the terminal, over what the shell had written before, in every picture protocol; `Layers.clear` blanked cells there too. After `Layers.clear` the next frame's text lands in its place and its style.
- A picture keeps its place above the others after `Layers.deleteImage` takes one from under it. A new picture declared above it could be drawn below it.
- Sixel and iTerm2 pictures declared in another order are drawn again in it. A frame that only swapped two overlapping pictures wrote nothing.
- A kitty picture that begins outside the grid is not placed, as with sixel and iTerm2 pictures, and one that was on the grid is taken down when it leaves it. The terminal drew such a picture at its nearest edge.
- A picture sent again under one id before the terminal answered for the first keeps shared memory on, and the first answer is no longer taken for the second picture's. The replacement goes in the escape code while the medium is on trial.
- `Replacement.sendPrepared` returns `Busy` while another picture of the same replacement is in flight, and keeps the prepared one. It forgot the id of the one in flight, which was then never freed.
- After a frame whose write failed, the next one writes the cursor's visibility and shape again. The renderer took both for delivered, so a cursor that frame hid stayed visible.
- `Screen.pointer` is drawn: a frame writes the mouse pointer's shape (OSC 22) when it changed, null puts the terminal's own back, and so does leaving, a panic's way out included. Nothing read the field.
- An inline screen shrunk to no rows gives its old ones back blank. They stayed on the terminal, under the prompt that came after.
- A mode `Terminal` turned off is off after a panic too, when the frame that carries the change was never sent, and after a `leave` whose first write failed. The mouse, paste, focus or keyboard flags stayed on for the shell.
- `Tty.resized`, `Tty.drainResize` and `Input.next` keep a cancellation that arrives as a resize is taken: the task's next wait ends with `error.Canceled`. It was lost, and cancelling the reading task could then wait forever.
- On Windows an adopted `Tty` gives its console handle back in the mode it was found in. The one handle was saved twice, the second time already raw, and that mode was the one put back.
- On Windows a changed window is a `resize` event, so `Terminal.begin` gives the grid at the window's size without mode 2048. `Tty.watchResize` did nothing there; now `Input.next` looks at the size four times a second while it waits, and `Tty.resized` when it is asked. A modifier pressed alone no longer holds `Input.next` past its timeout.
- A `Session`'s screen is measured again when its capabilities change how text is measured, by `Session.setCaps` or by an answer such as mode 2027's. What was painted before kept the columns of the old measure, and the rest of its row was drawn out of place until it was painted again.
- A Markdown table in a list item is laid out in the room it is drawn in, so its last column is wrapped and not cut off. An item that begins with a table or a thematic break shows its marker.
- A `Canvas` or `Chart` whose first bound is the larger is drawn that way round, on cells and on a picture: `.y_bounds = .{ 10, 0 }` puts nought at the top. The order of the two was dropped, and the plot came out upside down or mirrored.
- `TextInput.Buffer` takes a part of its own text in `insert`, `replaceAll` and `reset`: `b.insert(b.text())` doubles a line. The text growing or moving under the slice it was given put freed or overwritten bytes in the text and in the history.
- `Term` moves wide characters whole when a row's cells are deleted (DCH), and reads DCH and ICH on a grid of no rows. The character after the cursor came out blank, and the empty grid panicked.
- A `List` or `Tree` aside whose runs set `cols` or `at` stands against the right edge and takes only those columns from the text; its runs were measured uncut.
- A `List` or `Tree` ellipsis wider than the columns a run has is cut to them.
- `Tabs` draws on the window's first row alone; a newline in a title or in the divider went on to the second.
- A `Tree` with no style of its own blanks the marker's columns of a row that is not selected, as `blank_marker` says and `List` does; the marker stayed beside the node selected before.
- `TextInput` keeps a word that ends exactly at the width in its row when a space follows it; the word went down a row as the space was typed, and a row as narrow as one word had a blank one under it. The spaces after such a word stay in its row past the width, so `TextInput.Place.col` may be more than the width.
- `Markdown.Quoted` reads fences as `Document` does: three backticks with more after them on the line are a code span and open nothing, a line quoted less deep ends the fence, and a run indented by four spaces is code and closes nothing.
- A `Chart` too small for all its axis labels leaves out the ones that would touch another; they were drawn over each other and read as numbers that were none of them.
- A newline in a label of a `Keys`, `Gauge`, `LineGauge` or `Chart`, or in a `Chart`'s title or a dataset's name, ends it; the rest was drawn on the row below.
- `Caps.legacy_sgr` does what it is for: no underline style past the plain one and no underline colour is written, since those are the parameters spelled with colons. The field was read by nothing.

## [0.6.1] - 2026-12-20

### Changed

- Pins morse 0.9.1 and conduit 0.11.3 and reactor 0.10.3 and warp 0.5.2 and xenoglyph 0.6.3 and datapad 0.1.1 and aperture 0.1.2 and aegis 0.5.1.
- Development on preflight 0.23.1, the workflow generated for it; `site` in ci/preflight.json says what the package
  is in a release's `site.json`.
- Development on preflight 0.21.1, the workflow generated for it. ci/workflow.json gives the Linux release legs' measured seconds (`legs_seconds`, from the latest nightly) in place of `release_legs`, which preflight 0.21 refuses; each tier folds the legs into the fewest jobs they fit.

## [0.6.0] - 2026-12-20

### Added

- `visor.markdown`, the Markdown widget's module, on `visor` and datapad.
- `Markdown.Theme.strikethrough`, the style struck-through text (`~~so~~`) takes: `.{ .strikethrough = true }` draws the line (SGR 9).
- `Markdown.Document.InitError`, what `Markdown.Document.init` fails with.
- `visor.pictures`, on `visor` and aperture (437817b, a lazy dependency like datapad): `pictures.storeSixel` quantizes an `aperture.View` into a sixel's palette and registers, a pixel whose register is less than half opaque left undrawn, and `pictures.storeIterm` encodes it as a PNG, each stored through `Layers`.
- Pictures through shared memory on Windows (the kitty protocol's `t=s`): the object is a named file mapping in the session's namespace, as the protocol names it there, made with `CreateFileMappingW`, filled where it is mapped (`Layers.prepare`) or copied in (`transmit`), and its name sent. The terminal opens, reads and closes it; `Layers` keeps the handle that made it until the terminal has answered, or the picture is replaced or deleted, and closing it then takes the mapping away. The terminal's answer decides the medium as on POSIX: an error or no answer sends that picture again in the escape code. `SharedObject.held` is that handle (nothing on POSIX).

### Breaking

- `Tty.raw(io)` and `Tty.size(io)` take the `std.Io`, as conduit's terminal calls now do, and `Tty.restore` puts the mode back through the process's own `Io`, as a mode is saved only once raw mode was had from the system: under `conduit.testing`'s `Io` the size is a simulated pair's and raw mode is `error.Unsupported`, which `Tty.ModeError` names, as `Input.Error` does on Windows for the console's input: `Input.next` and `Input.nextWithin` return `Input.Error`, where they returned `Io.File.ReadStreamingError`. Migration: pass the `Io` the program holds.
- The Markdown widget is the module `visor.markdown`, where it was `visor.widgets.Markdown`: a program imports `visor.markdown` and names `Markdown` in it. The module brings datapad, which `visor` does not import, so a program on `visor` alone compiles nothing of it. Every declaration moves with the widget: `visor.widgets.Markdown`, `visor.widgets.Markdown.document`, `visor.widgets.Markdown.Document`, `visor.widgets.Markdown.Document.Align`, `visor.widgets.Markdown.Document.Align.center`, `visor.widgets.Markdown.Document.Align.left`, `visor.widgets.Markdown.Document.Align.none`, `visor.widgets.Markdown.Document.Align.right`, `visor.widgets.Markdown.Document.alignments`, `visor.widgets.Markdown.Document.aligns`, `visor.widgets.Markdown.Document.Block`, `visor.widgets.Markdown.Document.Block.depth`, `visor.widgets.Markdown.Document.Block.end`, `visor.widgets.Markdown.Document.Block.end_span`, `visor.widgets.Markdown.Document.Block.fence`, `visor.widgets.Markdown.Document.Block.first_span`, `visor.widgets.Markdown.Document.Block.heading`, `visor.widgets.Markdown.Document.Block.indent`, `visor.widgets.Markdown.Document.Block.kind`, `visor.widgets.Markdown.Document.Block.marker`, `visor.widgets.Markdown.Document.Block.start`, `visor.widgets.Markdown.Document.Block.table`, `visor.widgets.Markdown.Document.Block.task`, `visor.widgets.Markdown.Document.blocks`, `visor.widgets.Markdown.Document.cells`, `visor.widgets.Markdown.Document.deinit`, `visor.widgets.Markdown.Document.Fence`, `visor.widgets.Markdown.Document.Fence.char`, `visor.widgets.Markdown.Document.Fence.count`, `visor.widgets.Markdown.Document.Fence.info`, `visor.widgets.Markdown.Document.gpa`, `visor.widgets.Markdown.Document.in_cell`, `visor.widgets.Markdown.Document.init`, `visor.widgets.Markdown.Document.own_blocks`, `visor.widgets.Markdown.Document.own_cells`, `visor.widgets.Markdown.Document.own_source`, `visor.widgets.Markdown.Document.own_spans`, `visor.widgets.Markdown.Document.own_text`, `visor.widgets.Markdown.Document.source`, `visor.widgets.Markdown.Document.Span`, `visor.widgets.Markdown.Document.Span.end`, `visor.widgets.Markdown.Document.Span.flags`, `visor.widgets.Markdown.Document.Span.start`, `visor.widgets.Markdown.Document.Span.uri`, `visor.widgets.Markdown.Document.spans`, `visor.widgets.Markdown.Document.Table`, `visor.widgets.Markdown.Document.Table.columns`, `visor.widgets.Markdown.Document.Table.first_align`, `visor.widgets.Markdown.Document.Table.first_cell`, `visor.widgets.Markdown.Document.Table.rows`, `visor.widgets.Markdown.Document.TableCell`, `visor.widgets.Markdown.Document.TableCell.end`, `visor.widgets.Markdown.Document.TableCell.end_span`, `visor.widgets.Markdown.Document.TableCell.first_span`, `visor.widgets.Markdown.Document.TableCell.start`, `visor.widgets.Markdown.Document.text`, `visor.widgets.Markdown.Document.unescaped`, `visor.widgets.Markdown.draw`, `visor.widgets.Markdown.Quoted`, `visor.widgets.Markdown.Quoted.init`, `visor.widgets.Markdown.Quoted.Line`, `visor.widgets.Markdown.Quoted.Line.body`, `visor.widgets.Markdown.Quoted.Line.closes`, `visor.widgets.Markdown.Quoted.Line.code`, `visor.widgets.Markdown.Quoted.Line.depth`, `visor.widgets.Markdown.Quoted.Line.fence`, `visor.widgets.Markdown.Quoted.Line.opens`, `visor.widgets.Markdown.Quoted.Line.text`, `visor.widgets.Markdown.Quoted.lines`, `visor.widgets.Markdown.Quoted.next`, `visor.widgets.Markdown.Quoted.own_fence`, `visor.widgets.Markdown.Row`, `visor.widgets.Markdown.Row.block`, `visor.widgets.Markdown.Row.block_index`, `visor.widgets.Markdown.Row.end`, `visor.widgets.Markdown.Row.first`, `visor.widgets.Markdown.Row.spans`, `visor.widgets.Markdown.Row.start`, `visor.widgets.Markdown.Row.table`, `visor.widgets.Markdown.Row.text`, `visor.widgets.Markdown.rowCount`, `visor.widgets.Markdown.Rows`, `visor.widgets.Markdown.Rows.block`, `visor.widgets.Markdown.Rows.cols`, `visor.widgets.Markdown.Rows.columns`, `visor.widgets.Markdown.Rows.document`, `visor.widgets.Markdown.Rows.first`, `visor.widgets.Markdown.Rows.init`, `visor.widgets.Markdown.Rows.method`, `visor.widgets.Markdown.Rows.next`, `visor.widgets.Markdown.Rows.prose`, `visor.widgets.Markdown.Rows.table`, `visor.widgets.Markdown.scroll`, `visor.widgets.Markdown.scroll_columns`, `visor.widgets.Markdown.table_columns`, `visor.widgets.Markdown.TableLine`, `visor.widgets.Markdown.TableLine.line`, `visor.widgets.Markdown.TableLine.row`, `visor.widgets.Markdown.TableLine.rule`, `visor.widgets.Markdown.theme`, `visor.widgets.Markdown.Theme`, `visor.widgets.Markdown.Theme.code`, `visor.widgets.Markdown.Theme.emphasis`, `visor.widgets.Markdown.Theme.heading`, `visor.widgets.Markdown.Theme.inline_code`, `visor.widgets.Markdown.Theme.link`, `visor.widgets.Markdown.Theme.list`, `visor.widgets.Markdown.Theme.prose`, `visor.widgets.Markdown.Theme.quote`, `visor.widgets.Markdown.Theme.rule`, `visor.widgets.Markdown.Theme.strong`, `visor.widgets.Markdown.Theme.table_border`, `visor.widgets.Markdown.Theme.table_header`, `visor.widgets.Markdown.Theme.task`, `visor.widgets.Markdown.Theme.task_done`.
- `Markdown.Document.init` fails with `Markdown.Document.InitError`, datapad's limits on a document named beside memory (`InputTooLong`, `TooDeep`, `TooManyBlocks`, `TooManyReferences`, `ExpansionTooLarge`), where it failed with memory alone. A switch over its errors names them.
- `Markdown.Document.Span.flags` gains `strikethrough`: the flags are a `packed struct(u4)`, where they were `u3`.
- `Tty.restore` returns `Tty.Restored`, what it put back step by step (the terminal's own mode; the modes a renderer entered, every byte written), where it returned nothing and dropped each failure. Each step is still tried whatever the one before did. `Tty.close` and `restoreGlobal` pass the record over: a caller that wants it calls `restore` first.
- `Tty.ModeError` names `InputLeftRaw`: on Windows, the output would not go raw and the input, made raw before it, would not come back, which `raw` dropped while reporting the output's failure. `Tty.raw`, `Tty.enter` and `Tty.EnterError` carry it; a switch over their errors names it.
- `Tty.file` and `Tty.input`, private, are one `Tty.adopted`, an `aegis.own.OwnedIo` of the adopted terminal that `close` releases once; Windows' second handle was always the same file.
- `Tty.inputFile` takes `*Tty`, where it took `*const Tty`: a terminal `open` made borrows its files from the console's owner at each use, which needs the owner mutable. A caller holding `*Tty` changes nothing.
- `ProbeWait.end` and `ProbeWait.quiet` are aegis spans (`aegis.units.Duration(.nanosecond, i96)`), where they were an `Io.Timestamp` and an `Io.Duration`: `init` still takes std's, and `remaining` answers in std's.
- `Tty.saved`, private as its doc says, spells its Windows handles `system.Handle`, the same `HANDLE`, where it named `windows.HANDLE`.
- The type each public field holds is public, where it was private and a caller could not name what the field holds (glint Z012): `Renderer.style_sequences` holds `visor.StyleSequenceCache` (its `Entry` public), `Renderer.colors` `visor.ColorFit`, `Renderer.cleanup` `visor.ModeCleanup`, `Renderer.own_written` `visor.ModeWrites`, `Layers.shared_memory` `visor.SharedMemory`, `Layers.prepared` `visor.Prepared` (its `shared` a `visor.SharedObject.Created`), `Layers.shared_objects` a list of `visor.SharedObject`, and `markdown.RowIterator.table` `markdown.RowIterator.TableState`. Each field stays private as its doc says; no field or behaviour changed.
- An `Image`'s state is read with `Image.state()`; the field it was is private, an aegis `state.Machine` from loading to ready or failed, so nothing outside `Layers` can move a refused picture back to ready. A refused picture still stays refused until it is sent again.

### Changed

- Requires Zig 0.17.1 (`minimum_zig_version`), the family's Zig.
- visor's own development holds it to the family's policy: `"policy": "family"` in ci/preflight.json, beside the hardened profile ci/workflow.json declares; the hardened and hardened-tsan legs pass.
- Pins conduit 0.11.0, reactor 0.10.0, warp 0.5.1 and aperture 0.1.1, with aegis 0.5.0, morse 0.9.0, xenoglyph 0.6.2 and datapad 0.1.0, the family's released lines, so a program on visor and aperture links one warp and one aegis; development on preflight 0.20.1 and shakedown 0.8.0, and the workflow generated for that preflight's ci, release and nightly tiers.
- Development: each round-trip property's test calls `shakedown.check` in its own body, where preflight 0.20's fuzz lint asks for it and a fuzzing build's first pass finds the property; a helper still builds the run and its options.
- The development build adds `check-pictures-consumer`: no module aperture's build made is in the module graph of a program on `visor` alone.
- `Markdown.Document` reads GitHub Flavored Markdown as datapad reads it (datapad 0.1.0, a lazy dependency, fetched with visor and compiled only in a program that imports `visor.markdown`), where it read a subset by rules of its own: CommonMark's blocks and inlines, with GitHub's tables, task lists, strikethrough and autolinks. Setext headings, link reference definitions, character references, images (their text, linked to the image), inline HTML as written, and a hard line break as a row of its own under the text it breaks. A list's continuation paragraphs hang under the item's text. `Markdown.Quoted` keeps its own rules.
- The development build adds `check-markdown-consumer`: no module datapad's build made is in the module graph of a program on `visor` alone.
- No `glint-ignore` is left in visor: every error the code holds impossible is an `aegis.assert.never` with its reason, checked in every build; a terminal's capability answers that do not decode are passed over as absent values; a picture's state is stepped only from a state that takes the step; and the exported cell and link carry a pool generation through the id's own bytes, its 48-bit bound checked there.
- Development: the conformance step pins ghostty's main (f54340a), where its Zig 0.17 port landed (ghostty-org/ghostty#14519), instead of the port's branch.

### Fixed

- `Input.next` and `Input.nextWithin` return `error.Unexpected` from a wait for input that failed, where they fell back to a read that blocks, dropping the timeout and the resize wake (POSIX: the terminal and resize wait; Windows: the console wait and the look at its queued records). A system that cannot have the wait (`Unsupported`) still reads.
- visor builds on warp 0.5.1, with 79a4611, the zstd decoder's out-of-bounds read fix (GHSA-9r52-p7vw-225m). visor uses warp's zlib compressor alone, so no visor path reached the read.
- A terminal `Tty.open` made, moved before its first use and closed, stopped the program in aegis's owner check (Windows, where the runner has a console): `open` borrowed the console's output into the `Tty` it then returned by value. It borrows nothing now; the files are borrowed at each use, so the `Tty` binds where the caller keeps it.

## [0.5.9] - 2026-10-21

### Added

- A picture written where it is sent from: `Layers.prepare(id, len, how)` returns `len` bytes to fill and `Layers.transmitPrepared(w)` sends them as `transmit` sends a copy, and `discardPrepared` takes them back unsent. Through shared memory the bytes are the object's, mapped, so a frame is copied once (into the object) instead of twice; in the escape code they are a buffer kept and reused. `Replacement.prepare` and `Replacement.sendPrepared` do the same for a replacement, and `Replacement.Sent` names what `send` returns. A prepared picture's id is taken: `ImageIds.acquire` skips it.

### Changed

- Development: the suites run under the release tier's hardened profile (`bay hardened`, `bay hardened-fuzz`, `bay hardened-tsan`), which takes the place of the `thread-sanitizer` build option and its declared ThreadSanitizer job.
- Development: the tests that count what `check` draws stay off the fuzzer with `.fuzz = false` instead of skipping in a fuzzing build: found as fuzz tests in the unfuzzed run, they never called the fuzzer in the fuzzing one, which selected them forever.
- Development: the widgets' tests run in the suite's binary. A binary of their own held every base test the widgets reach a second time (294 of its 516), which ran twice, and under the fuzzer two binaries fuzzing one test by name contend for its corpus.

## [0.5.8] - 2026-10-20

### Fixed

- A build that links libc compiles for Windows again. Shared memory for pictures is offered only where the build can put a picture there (Linux, and macOS or a BSD with libc): elsewhere `Layers.configureSharedMemory(true)` leaves it off and pictures go in the escape code. 0.5.7 named its objects with the process id even where it makes none, and on Windows with libc `getpid` is a handle.

### Changed

- Development: `check` compiles the suite a second time with libc, so every target is held to what a consumer that links it reaches.

## [0.5.7] - 2026-10-20

### Changed

- Pins the family's newest lines, so visor forms one graph with the packages that build on them: conduit 0.9.3 (the two-way channel), reactor 0.7.1 (on shuttle 0.3), xenoglyph 0.4.1, aegis 0.1.14 and morse 0.8.5; preflight 0.11.0 and shakedown 0.4.13 for development.

## [0.5.6] - 2026-10-17

### Changed

- Pins warp 0.4.1: its AVX2 checksum kernels faulted in a Debug build on x86-64 Linux, which crashed visor's compressed image transfer there.

## [0.5.5] - 2026-10-14

### Changed

- Pins conduit 0.8.0 and warp 0.4.0.

## [0.5.4] - 2026-10-14

### Changed

- Pins aegis 0.1.6, conduit 0.7.1, morse 0.8.4, reactor 0.4.0, warp 0.3.1, xenoglyph 0.3.1.

## [0.5.3] - 2026-10-13

### Changed

- Grapheme clusters and widths come from [xenoglyph](https://github.com/pedronaugusto/xenoglyph) 0.2.0, whose Unicode 18 tables are source in its package, in place of uucode, which is no longer a dependency: nothing is generated at build time, and a program that configured uucode's fields for visor no longer needs to. Pins xenoglyph 0.2.0, conduit 0.7.0 and aegis 0.1.3.
- Segmentation is unchanged: printed text is cut by UAX #29 with a skin tone joining only an emoji modifier base (xenoglyph's `.after_base`), and `joinsCell` reads the terminal's rules (`Rules.terminal`). Both agree with what visor did before on every one of two million random sequences of the code points the rules treat specially.
- Measured by codepoint, widths are unchanged but for U+2E3A TWO-EM DASH and U+2E3B THREE-EM DASH, one column each as East_Asian_Width (Neutral) has them and terminals that measure by `wcwidth` draw them, where they were two and three. The conformance emulator draws both in two columns, as visor measured U+2E3A before; the corpus holds neither.
- Measured whole (mode 2027), a cluster is the width a terminal in that mode gives it, xenoglyph's model: its first code point's columns, two where a later code point has columns of its own or a skin tone or VS16 asks for emoji presentation, one where VS15 asks for text. Where this differs from before, visor now agrees with the conformance emulator's own measure, which it disagreed with before: an emoji zwj sequence whose first emoji is text by default (U+1F590 U+200D U+2764) is two columns, was one; a prepended mark with what it joins (U+0600 or U+0D4E and a letter or digit) is two, was one; a lone Hangul vowel or final (U+1161) takes no column, as a terminal measuring clusters draws it over the cell to its left, where it took one, so a cell holding one is valid only under `.explicit`. Over four million random clusters the measure disagreed with the emulator's on 576,051 before and on 272,352 now. Of those, 258,798 hold one of the two dashes, one column now where the emulator and visor before gave two; 6,901 are a skin tone after an emoji that is text by default, two columns as before (UTS #51 gives a modifier sequence emoji presentation) where the emulator gives one; and 6,653 are two prepended marks in a row, two columns where the emulator gives one.
- Told the width (`.explicit`), a lone combining or enclosing mark, or a lone Hangul vowel or final, is still one column, so the terminal gives it a cell of its own: one code point that measures none whole but is drawn. A lone U+20E3 is now one column there, two before.
- conduit 0.7 builds visor as before; nothing in visor used `aegis(dependency)`.
- The README's Design opens with what the renderer, the width model, the capability probe and the picture layers do, and `Date.init` and the style-ID notes move to API.

## [0.5.2] - 2026-10-13

### Changed

- The tests take shakedown as bay gives it, with no `.aegis = .consumer` or `useAegis` binding: bay gives a graph one aegis, so shakedown's is this package's.

## [0.5.1] - 2026-10-12

### Changed

- Pins aegis 0.1.1, reactor 0.2.2, preflight 0.3.4 and shakedown 0.2.6.

## [0.5.0] - 2026-10-12

### Breaking

- visor is developed with [bay](https://github.com/pedronaugusto/bay): preflight and shakedown are dev dependencies, and the tests, examples, conformance run, checks and benchmarks are the development build's (`bay test`, `bay check`, `bay conformance`, `bay bench`). visor ships with aegis, morse, conduit, uucode, reactor and warp; what a project that depends on it builds is unchanged. conduit is pinned to the revision developed with bay.
- The panic restore writes to the Windows console through std's `NtWriteFile`, no longer through conduit's exported `WriteFile` binding.
- Pictures are compressed with warp's level-1 `Compressor` over the whole buffer, where `std.compress.flate` ran over a 64 KiB window kept in `Layers` and every compressor failure came back as `OutOfMemory`: now only the compressor's one allocation can fail, and it fails as `OutOfMemory`. warp is a dependency of visor.
- Resizes come through reactor's `Signals`, which owns the process's `SIGWINCH` handler: visor no longer installs a handler of its own, so a program's or reactor's other listeners keep hearing the signal while a `Tty` watches. `Tty.watchResize`, `unwatchResize`, `resized` and `drainResize` take the `Io`, and `resizeFile` is `resizeWake`, a reactor `Wake` that `Input` waits on beside the terminal. reactor is a dependency of visor, at the revision conduit waits through.
- Checked arithmetic and conversions in the terminal parser and the picture layer go through aegis (`int.cast`, `int.Checked`) where they used `std.math`.
- Pictures use morse's ids and sizes: `Image.id`, `Layer.image`, `Layers.transmit`, `ready`, `retire`, `deleteImage`, `undeclare`, `Replacement.current`/`pending`/`send`'s id and `ImageIds` take `ImageId` (`visor.ImageId`), a layer's `placement` is a `PlacementId`, and `Transmit`'s and `Image`'s `width` and `height` and a layer's `x_offset` and `y_offset` are `Pixels`. `ImageIds.init` takes the probe's `QueryImageId`. `Canvas.Picture.image` and `.placement` follow. Build values with `.fromRaw`.
- `Caps.Probe`'s `graphics_id` is morse's `QueryImageId` (nonzero, built with `fromRaw`, which refuses zero), and a graphics answer's `id` is morse's `ImageId`. The layers keep their own `u32` ids and turn them into morse's at the point they write.
- CI gates glint's A004 and Z026 with the whole default rule set (it ran A004 alone); the retired exception files are gone. `Graphemes.holds` and `Links.contains` answer, with typed arithmetic, what the pools' tests and `get` computed from raw numbers. The consumer check also fetches reactor, which conduit waits through.
- `visor.widgets` is no longer a module of its own: it is a namespace of `visor`, and `@import("visor").widgets` replaces `@import("visor.widgets")`. Anyone who added `visor_dep.module("visor.widgets")` as an import drops that line; `visor_dep.module("visor.widgets")` is gone. The widgets bring no dependency and link nothing the base does not, and Zig compiles only what a program names, so a second module bought nothing. `widgets.visor`, the base re-exported, is gone with it: `@import("visor")` is the base already.
- `Cell.Text.offset()` returns `?GraphemeOffset`, `length()` returns `ByteLength`, and `Cell.Text.generation()` and `Link.generation()` return `PoolGeneration`; `Link.index()` returns `?LinkIndex`. These are aegis scalar domains: use `fromRaw` for an explicit import and `raw()` only at an indexing or encoding boundary. Cell sizes and packed handle bytes are unchanged.

- Requires Zig 0.17.0; Zig 0.16 no longer builds visor. morse, conduit and uucode are pinned at their Zig 0.17 commits.
- `build.zig` no longer exports `needsLlvm`: Zig 0.17's x86_64 backend compiles uucode's tables, so nothing built on visor in Debug on x86_64 Linux has to ask for LLVM.
- `Tty` keeps no `std.Io`: `adopt(file)` takes only the file, and `close(io)`, `enter(io, …)`, `leave(io)`, `writer(io, buffer)` and `read(io, buffer)` take the caller's, as `Input.next(io)` and `Input.nextWithin(io, timeout)` do. `Tty.ioContext` is gone.
- Time is a `std.Io.Timestamp` on the caller's clock and a span a `std.Io.Duration`, not milliseconds: `Caps.Probe.feed(event, now)`, `settled(now, quiet)` and `lastAnswer()` (was `lastAnswerMs`), `ProbeWait.init(now, timeout, quiet)` and `remaining(probe, now)`, which returns a `Duration`, `Session.handle(w, event, now)`, `Layers.ready(id, now, grace)`, `Replacement.settle` and `declare(…, now, grace)`, `Transmit.now` (was `now_ms`) and `Image.sent` (was `sent_ms`).
- `dumpScreenWith` folds into `dumpScreen(screen, writer, options)`; `dumpScreen(screen, writer, .{})` is the old `dumpScreen`.
- `Layers.free` and `freeAll` are `deleteImage` and `deleteAll`, morse's word for the same command.
- `Damage` keeps the allocator `init` was given: `deinit()` and `resize(rows)` take none.
- `visor.version` and `visor.widgets.version` are gone: no other package in the family exports one, and the manifest says it.
- visor no longer publishes a `corpus` module. The round trips count their draws with `src/testing/spread.zig`, test support rather than API; the conformance build makes its own module from it.
- `Screen.intern` returns `TooLong` for more than 65535 bytes, and `Screen.link` for a target or parameters that long (`Screen.LinkError`); both returned `OutOfMemory`. `Term` and `Markdown` leave such a link out, and `Markdown` interns a span's link once rather than once a cluster.
- Input.init returns error.EmptyReadBuffer for empty read storage; callers must handle its error union.
- Renderer.enter and Session.enter refuse a second live or partial entry with AlreadyEntered; Error and Session.Error include it, and leave is required before re-entry.
- Window keeps its clipped screen, rectangle and ink internal; screen() borrows the owner, rect() returns a copy, ink() borrows the drawing policy, and child, sub and inked construct views.
- TextInput.Rows keeps borrowed text and iteration progress internal; construct through TextInput.rows and advance with next.
- Markdown.Rows keeps document, wrapping configuration and block progress internal; use init and next.
- Paragraph.Rows keeps borrowed text, wrapping configuration and refill state internal; use init and next.
- Graphemes and Parts keep borrowed source and iteration progress internal; construct with init and advance through next or nextAt.
- Damage row storage is internal; rowCount() returns its extent and marking, clearing and resize own its mutations.
- OwnedTarget keeps its allocator and retained slices internal; init owns copying and target() lends the target read-only.
- ImageIds keeps its validated range, excluded probe id and allocation cursor internal; use init and acquire.
- Replacement picture ownership and refusal state are internal; current() and pending() return copied ids.
- Caps.Probe owns its questions and answer progress internally; init and const queries replace literals and mutable fields.
- Input framing, parser and buffer state are internal; use mousePixels() and setMousePixels() to match requested mouse encoding.
- Tty descriptors, saved modes, renderer association and resize watcher are internal.
- Canvas.Surface owns allocation and geometry internally; dimensions() copies its size, pixels() and pixelsMut() borrow its bytes, and resize commits cleared storage atomically.
- Term allocation, grid and stream state are internal; screen(), position(), savedCursor() and graphics() provide const views or values.
- Session allocation and coordinated state are internal; screen(), renderer() and layers() borrow components, while windowSize(), capabilities() and probe() query state.
- Renderer terminal state is internal; entered() returns the requested configuration by value, and mutations go through its methods.
- Screen pools, allocation, geometry, pool identity and damage, and Renderer allocation, geometry, work buffers and baseline/link storage are internal; use dimensions(), resize and checked cell access.
- Canvas.Picture borrows Surface and Layers without a redundant allocator field.
- Markdown.Document owns internal parsing storage and exposes source, text, spans and blocks as borrowed const slices.
- Screen.cell, placement, copying, printing and widget drawing check glyphs and shapes with InvalidCell; terminal bridges use explicitly unchecked placement while pool handles remain checked.
- Date uses checked init(year, month, day) construction and component accessors instead of mutable calendar literals.
- Style dumps use as many padded base-62 digits per cell as their legend needs, including more than two beyond 3,844 styles.
- Layers requires init(allocator); deinit, transmit, declare and retire, and Replacement.send, declare and retire, take no allocator, and mutable lists and metadata give way to images(), declarations(), placements(), answerPolicy() and fallbackCount().
- Cell is forty-eight bytes while grids store thirty-two-byte cells; Screen.cells and rowAtMut are replaced by readCell, rowAt().len()/get() and checked placement operations.
- `Layers.configureSharedMemory(allowed)` replaces mutable shared-memory configuration and the SharedMemory export, and takes a bool, not an Io: nothing in `Layers` keeps a `std.Io`. An object is put and unlinked as `shm_open` and `shm_unlink` do, on Linux without libc too, so `deinit` unlinks what is left without one. Names use a process-wide namespace.
- Pooled Text and Link handles carry their pool generation; placement, copying, printing, widget drawing and textOf can return InvalidHandle, Link.at, Text.atOffset and Text.slice are removed, and inlineSlice resolves inline text.
- `Screen.deinit`, `resize`, `compactPool`, `intern` and `link`, and `Renderer.deinit` and `resize`, use their captured allocator without another allocator argument.
- Image transmission can return `PayloadTooLarge`; shared memory reserves its owner and checks the protocol size before creating an object.
- Tty.leave() releases its own renderer without an argument; Tty.enter can return AlreadyEntered, and raw terminals must stay at a stable address until restored, with their renderer alive.

### Added

- Distinct aegis pool generations, grapheme and link byte offsets, link-table indices and byte lengths; pool growth rejects an unaddressable byte extent before allocation or mutation in every build mode.

- Every public function that returned an unnamed or inferred error set returns a named one: `Input.InitError`, `ImageIds.InitError` and `AcquireError`, `Layers.StoreSixelError` and `TransmitError`, `Screen.HandleError`, `InternError`, `DupeTextError` and `PrintableError`, `Tty.WatchResizeError`, `Date.InitError`, `Canvas.Surface.InitError` and `ResizeError`, `Canvas.DrawError` and `ExpectError`, and `Term.DumpStylesError` for `Term.dumpStyles` and `dumpScreenStyles`. `Canvas.Painter`'s `points`, `map`, `circle` and `disc` return `visor.DrawError`.
- `zig build bench` runs visor's own benchmarks, in `bench/`; `zig build check`, and so CI, compiles them and never runs them.
- `Caps.Probe` learns `colors` from morse's `Co` question, counting answers and refusals in the same waiting window as the other capabilities.
- Pictures choose kitty, iTerm2, sixel, then cells, with a caller override: the probe reads DA1, XTSMGRAPHICS and XTVERSION, and callers can supply TERM_PROGRAM. `Layers.storeSixel` and `storeIterm` retain pictures for redraw after damage, movement, scrolling and removal, clipped to their cell rectangle; morse writes the bytes. Canvas can retain its raster as sixel pixels with a caller palette.
- `TextInput.Buffer` owns text being edited, with no key bound: insertion, deletion by the motions the cursor moves by (a cluster, a word, to the line's ends, to the text's ends), up and down rows keeping their column, a selection that typing replaces, and undo and redo a word of typing or a run of deletions at a time, within a byte limit. `TextInput` draws a selection in `selected_style`. `TextInput.wordEnd` is new, and `wordStart` now lands on a cluster boundary where a mark on a space used to put it inside the cluster.
- `Markdown` reads GFM tables and task lists. A table draws its columns side by side with a rule under the header, each cell aligned by its delimiter row; a table wider than the window shares the room out and wraps its cells. A task item draws its `[ ]` or `[x]` mark in its own style. The GFM spec's table and task list examples are in the suite.
- `Renderer.printAbove` prints the rows of a grid above an inline screen and draws the screen under them in one frame: rows that reach the bottom of the terminal scroll it into its scrollback, and the screen is drawn against the blank rows it moved to, priced as any frame. `Renderer.Stats.printed` counts the rows; outside inline mode it returns `NotInline`.
- `Tree` draws nodes under nodes from a slice in reading order, each with its depth and whether it is open as the program keeps it: guides joining a node to its parent and siblings, a symbol for open, closed and leaf, each row drawn as a list item, and a `State` with the selection and the scroll that walks only the rows shown.
- `Markdown.Quoted` reads a source line by line by the reader's own quote and fence rules: each line's body with its quote markers off, its depth, and whether it belongs to a fenced block. `Markdown.Document` reads its fences through it.
- Replacement.settle advances acknowledgements and grace without creating a placement.
- visor.Transmit names the transmission options accepted by Layers and Replacement.
- Markdown.Rows exposes the same borrowed visual ranges as drawing, with inline spans, block structure and opening fence metadata.
- Markdown reads a documented subset into an owned document and renders themed prose, quotes, lists, verbatim code and screen links to width.
- Canvas draws shared plotting shapes into antialiased RGBA pictures with normal or additive blending, or into terminal cells.
- Borrowed text and target slices state their pool lifetime; `dupeTextAt`, `dupeTextOf` and `dupeTarget` make independent copies for retention.
- `zig build test -Dtest-filter=…` runs only matching tests.

### Changed

- The Smith fuzz tests are shakedown `check` properties; `corpus.Dice` and the generated corpus are gone.
- The benchmarks measure with shakedown's `bench` and print its JSON rows, one for each workload and size, `<task>/<cols>x<rows>`, every sample in nanoseconds a frame. Each workload keeps its name and what its clock reads; its fixture is built once for the row and kept for all its samples, outside the clock; `style_heavy`, which restyles every cell before each draw, is a row of one-frame samples that restage outside the clock. `visor-bench` takes `--row <name prefix>` and `--samples <n>` in place of `--only` and `--runs`, prints what it checked to standard error, and no longer prints the bytes a frame wrote. Each workload is still checked and measured in a process of its own.
- Test the silent input deadline with shakedown 1bb13e7: a stalled counted read and an automatic clock replace the local batch Io layer.
- morse is pinned at a commit whose manifest no longer names the terminal emulator its conformance build feeds, so a program that depends on visor never fetches or compiles that emulator, with `--fetch=all` too, and a Zig the emulator's build script refuses no longer fails its build once the emulator is in the package cache.
- Fields that belong to their owner drop their leading `_` and say `Private:` in their doc comments, as the standard library's do; one whose name an accessor takes is `own_` and the name.
- Styles and stored cells compare as unaligned words in line. Under Zig 0.17 `std.mem.eql` over a style became a call the renderer made for every cell it styled: a 200 by 60 frame that restyles every cell took 686 µs where Zig 0.16 took 444, and takes 442 now.
- `Input` waits on the Windows console through conduit's `console.waitInput(io, handle, timeout)`, which rounds the time left up itself and is a cancelation point: a cancelled wait returns `Canceled`.
- `Screen.write`, `writeScaled`, `Window.write`, `print` and every widget draw text as a terminal would instead of refusing it: a control (C0, DEL or C1) and a cluster that takes no column are drawn as nothing, and bytes that are not UTF-8 or a cluster longer than 65535 bytes are the replacement character. `InvalidCell` from text now means only more than one cluster in one `write`. A hand-built cell is checked against the screen's own width method, where it was always checked by codepoint. Markdown, Paragraph, List and TextInput no longer fail on a combining mark that begins a segment, U+0085, or a Hangul vowel.
- The renderer's style cache is on the heap, so `Renderer` is a few hundred bytes instead of 176 KiB, and `resize` keeps the cache.
- `CellError` and `DrawError` name what checked cells and drawing fail with, in `Screen`, `visor` and `widgets`, and every signature uses them. `Markdown.draw` returns `DrawError` where its error set was inferred.
- `Screen.index` asserts its column and row are on the grid, and the grid, renderer, pools, emulator, damage map, layout and `TextInput.Buffer` assert the invariants they rely on: storage sized to the grid, pool handles that read back what was written, the emulator's cursor and scrolling region on the grid, and an undo history whose bytes are its edits' own, in order.
- `expectScreensEqual` reports the cell that differs and both grids through `std.log` at the error level under the `visor` scope, which the program's log handler writes or drops, instead of printing to standard error. The examples write their output to standard output.
- `Renderer.Error` names what `draw`, `enter` and `leave` fail with, and `Session.draw` and `Tty.leave` return it. The set was declared beside `Renderer` rather than in it, where no caller of `visor` could name it.
- The renderer draws every colour in what the terminal shows, `Caps.colorProfile`: direct colour with `truecolor`, the 256-colour palette or the sixteen slots by the `Co` count, none under `no_color`, or the caller's `color_profile`; with nothing known, the 256-colour palette, where it drew direct colour before. Each colour is fitted with `morse.Color.fit` before the diff, so colours the terminal shows alike are no change, and against the slots `slot_colors` points at, which `Palette.slots` gives from the terminal's answers. `Caps.guessColor` reads `COLORTERM` and `NO_COLOR` values the caller passes in, and a `Co` answer the program asked for is folded in.
- `Markdown.Document` reserves its text once, at the source's length, which it never exceeds, and reads a table cell's escaped pipes in place instead of copying the cell.
- A row whose diff is one run up to its trailing blanks, over a tail the terminal already shows, is written as the diff without pricing the paint: the paint would write the same run and erase the rest. The bytes are unchanged; a screen redrawn over blank rows, as after `printAbove`, takes about half the time.
- `Tty.open` takes the pollable macOS terminal from conduit's `openControlling` instead of finding the device itself.
- `Term` reads the bodies of OSC 8 and OSC 66 with `morse.parseHyperlink` and `morse.parseTextSize`, and its own parsing of them is gone. Sized text whose metadata morse does not read (a key twice, a value out of its range, a pair outside the grammar) is now dropped like any other sequence `Term` does not recognise, instead of drawn with the pairs it could read.
- `Tty.open` opens the terminal with `conduit.tty.openControlling`, and panic restoration writes to a Windows console through `conduit.tty.console.WriteFile`; the console declarations here are gone. The resize signal handler stays here.
- `Palette.resolve` takes the colour cube and grey ramp from `morse.paletteRgb`.
- `Winsize.locate` places a mouse report with `morse.toCellsAt` rather than its own division; the cell and fraction are unchanged.
- `Input` waits under the escape timeout while `morse.KeyParser.undecided` says so, instead of restating the parser's rule for which pending bytes are a key.
- `Term` reads sequences with morse: control sequences and strings are framed by `morse.parseCsi` and `morse.parseControlString`, style changes are applied by `morse.applySgr`, and modes and cursor shapes are matched by morse's numbers. Superscript and subscript (SGR 73, 74, 75) now survive the round trip, the round-trip generator draws them, and `dumpScreenStyles` names them; a cursor shape morse does not name leaves the cursor as it was.
- Price style changes, cursor moves, repeats, erases, links, sized text and mode brackets with `morse.cost` instead of renderer copies of morse spellings, and price a rejoined cluster by its actual moves; the bytes written are unchanged.
- Keep recurring style transitions together in the SGR cache so RGB frames need less formatting.
- Compare screens and rows through borrowed changed-position iterators without exporting checked cells.
- Skip the text pass when a frame only updates pictures or the cursor.
- Keep dirty row counts with their spans so clean frames need no damage scan or clear.
- Copy checked cell payloads in contiguous ranges and compare their words without dropping pool identities.
- List selection finds its visible suffix in one backward height scan instead of repeatedly rescanning the range.
- The conformance build is assembled under the cache and run there, its manifest written from visor's own pins (preflight's `addNestedBuild`), so it pins shakedown as visor does; its `build.zig.zon` is no longer kept in the tree.
- Pins aegis 0.1.0, morse 0.8.0, conduit 0.6.0, reactor 0.2.0 and warp 0.2.0; developed with preflight 0.3.0 and shakedown 0.2.0.

### Fixed

- A fetched visor carries its `LICENSE`, `README.md` and `CHANGELOG.md`: the manifest's `.paths` left all three out.
- `Tty.watchResize` makes its pipe with conduit's `pipe`, close-on-exec in one call where the system has `pipe2`, and on macOS under the lock conduit's spawns take. A child that conduit started at that moment could inherit both ends; on Linux a fork anywhere could. A program gets the macOS half only while it builds the same conduit visor pins.
- On Windows, `Input.nextWithin`, and the wait `Input.next` gives a lone `ESC`, wait on the console for the time left rounded up to a whole millisecond. They rounded down, so a wait with less than a millisecond left ended at once and `nextWithin` could report its timeout passed while it was still ahead.
- Measured whole (`Method.unicode`), a cluster that begins with a combining mark takes no column: a terminal measuring clusters puts it in the cell to its left, and no order of writing keeps it apart. `graphemeWidth`, `width`, wrapping and every widget measure it so.
- `Term.feed` takes any bytes: a byte that is not UTF-8 is a replacement character, where it panicked, and a C1 control draws nothing. `REP` with a count past a screenful prints only as many copies as change the result, so `ESC [ 4294967295 b` no longer hangs it.
- `Screen.fill` and `Window.fill` with a wide or scaled cell lay whole blocks side by side; each head used to clear the one before it, leaving one glyph.
- `Session.handle` folds a probe answer into the current policy field by field, so overrides set through `setCaps` (`osc8`, `rep`, a colour guess) survive a late answer. It used to replace the whole policy with the probe's.
- A project that depends on visor builds: `build.zig` reaches preflight through `lazyImport`, in visor's own tree only.
- `wrap`, and so `Paragraph.Rows`, no longer ends a row before it starts when a break swallows spaces the scan had not reached: indentation wider than the width is a row of the spaces that fit, and the first word starts the next. A word that does not fit beside a wide cluster after a break is broken again instead of overflowing its row; a space a mark combines with is no longer split by the spaces a break swallows.
- Session retains size reports and graphics acknowledgements before retrying capability output that can fail.
- Winsize owns cell-pixel invalidation for changed geometry from size replies as well as resize events.
- Resize handlers preserve the interrupted thread's errno when a libc pipe write fails.
- Resize watching withdraws handler borrows before closing either pipe end so teardown cannot write to a closed or reused descriptor.
- Block titles keep whole glyphs between the frame sides, including when clipped.
- Late graphics replies cannot make failed images ready before retransmission.
- Session retains learned capabilities across failed output and retries them on the next event until accepted or superseded by caller policy.
- Retrying failed Renderer mode or capability changes resumes commands not yet accepted without repeating an accepted keyboard push.
- Terminal mode cleanup remembers partially written changes and avoids repeating an accepted keyboard pop.
- Failed image transmissions remain refused and freeable instead of becoming ready through silence or grace.
- Custom border drawing refuses malformed glyphs through checked placement instead of treating caller input as unreachable.
- Screen fills and Window placement share whole-cell clipping so a wide or scaled fill stays inside its requested rectangle.
- List and Table bound visible ranges even when the viewport has no body rows.
- Wrapping and Window printing treat CRLF as one hard line break, including when clipping the rest of a line.
- ASCII batching checks its first cell against the Unicode neighbour so a prepend cannot join across grid cells.
- Codepoint measurement gives Unicode prepend characters their standalone column rather than dropping them as combining marks.
- Terminal scroll margins share zero-default parsing and check their order after clipping to the grid.
- Calendar measurement and drawing both leave invalid months empty.
- List and Table share bounded navigation so moving backward also clamps selections after items disappear.
- Resize rebuilds pools from the clipped and repaired grid so discarded cells retain no text or links.
- Raster strokes and ellipses keep finite extreme coordinates and tiny radii through their distance calculations.
- Window checks complete text and cell extents before placement, copying or multi-cell fills can cross a child boundary.
- Sextants weights RGBA brightness and cell colour by alpha so transparent pixels leave cells alone.
- Restoring the terminal emulator's saved cursor clamps it to the resized grid.
- Growing terminal clusters and scaled text compare wide extents before narrowing at the u16 edge.
- The terminal emulator normalizes zero coordinates and clips line counts before narrowing them.
- POSIX restoration restores raw mode before best-effort output and never waits for output space.
- Canvas coordinates reject nonfinite input and keep finite extremes through normalization and line clipping.
- Probe quiet time and picture grace time saturate elapsed time across the signed clock range.
- Tabs share wide span arithmetic between measurement, drawing and hit testing.
- Bar charts check their label gutter and centred labels before narrowing coordinates.
- Wide rules stop before their last glyph crosses the coordinate edge.
- A line gauge whose label fills the row leaves no room for its gap.
- Sextant pictures check that their pixels exist before multiplying dimensions.
- Key strips saturate their widths and spacing without overflowing intermediate sums.
- Navigation and anchored scrolling clamp state without overflowing at the usize edge.
- Paragraph scrolling skips whole wide clusters at the u16 column edge.
- Charts check label and legend margins before narrowing their dimensions.
- Layout clips areas before padding, placement or repetition, and divides part counts without narrowing their totals.
- Picture placements convert to one-based terminal coordinates in u32 at the u16 edge.
- A failed session resize preserves both grids, pool handles and borrowed content until their new storage is ready.
- Silence to a direct image transmission never makes an unread shared-memory picture ready.
- Resizing the terminal emulator retains its open OSC 8 target, including before a cell uses it.
- Probe replies to disabled questions leave capabilities and the quiet period unchanged.
- Cell placement and printing compare wide extents before narrowing at the u16 coordinate edge.
- A failed terminal leave or flush keeps the mode intent for restoration through the saved descriptor.
- Rendering a different screen repaints even when its pooled cell IDs coincide, including when a screen address is reused.
- A failed resize preserves the screen, its pool identities, borrowed slices and damage.
- Pool compaction repaints text and pictures, including when resize compacts the pools.

## [0.4.0] - 2026-09-30

### Changed

- On morse 0.7.0.
- `Screen.link` refuses C0 controls and DEL in the URI and its params
  before interning them.
- Re-entering a renderer that was used repaints its text and pictures.

### Added

- `Session` holds the screen, renderer, size, caps, probe and layers,
  coalesces resizes and keeps mouse parsing in step; `ProbeWait` runs on
  caller-supplied time. A live-loop example runs on POSIX and Windows.
- `Renderer.setCaps` changes capabilities without leaving the screen.
- `Replacement` keeps one picture in flight and swaps it on
  acknowledgement or after a grace, with ids from an `ImageIds` range;
  `commitFrame(w, caps)` frees retired pictures, including in a frame with
  nothing else to draw.
- `Renderer.untrustCursor` forgets a cursor moved between frames; the
  renderer and the README state what a caller's one-off writes may change.
- `Winsize.locate` maps a mouse report to its cell and the fraction within
  it, from the fractional cell size.
- `fitEnd` keeps a text's end on a grapheme boundary beside a leading
  ellipsis.

## [0.3.0] - 2026-09-29

### Added

- **`Edges`: items at both edges of one line.** The right items keep their
  width; the left are clipped a `gap` before them. `Edges.width` measures a
  run of items the way the row does.
- **`Paragraph.Rows`**, the iterator `Paragraph` draws and counts with, so a
  caller that lays out wrapped text can keep its own data per row without
  wrapping it a second time.
- **`Table` has List's marker style and window.** `Table.marker_style`
  draws the marker, and the blank beside every other row, in a style of its
  own; `Table.visible(rows, &state)` says which rows a window that tall
  shows under its header, and how many it does not, with the offset moved
  as `draw` moves it. A table drawn by hand at worked-out columns and the
  same table drawn by `Table` are held to the same cells.
- **Pictures through shared memory.** `Layers.shared_memory`, set by a
  program whose terminal may be on the same machine, puts each picture in a
  POSIX shared memory object (`shm_open`, or `/dev/shm` on Linux without
  libc) and sends its name (`t=s`) instead of the pixels: no deflate and no
  base64 on the program's thread. The medium is tried on the first picture and
  turned off for good on an error or silence, that picture refused so it is
  sent again in the escape code; an object the terminal did not read is
  unlinked.
- **`Caps.sgr_pixels` is answered.** The probe asks for mode 1016 with the
  other modes, and a terminal that has it (set or reset) sets the field, so a
  program knows before it asks for the mouse in pixels.
- `Winsize`, `Pixels` and `CellSize`: the terminal's grid, its text area in
  pixels, and one cell in pixels, kept apart. `Winsize.update` folds a resize
  event (from the signal or in band) and the answers to `CSI 14 t`, `16 t` and
  `18 t`; `cellSize` returns the cell the terminal reported, or the text area
  divided by the grid flagged as not reported, because a terminal that pads
  its text area makes the division too large. A resize forgets a reported
  cell: it is also what a change of font looks like.
- `Tty.adopt`, a `Tty` over a file the program already has open.
- `Modes`: the input a program asks for on the way in — kitty keyboard flags,
  mouse reports, focus, bracketed paste and colour-scheme reports.
  `Renderer.enter` takes them and `leave` undoes exactly those, in reverse:
  the keyboard flags are pushed after the switch to the alternate screen and
  popped before the switch back, because the stack is per screen. The mouse
  is a `?morse.Mouse`, one motion and one encoding as the terminal keeps
  them: `enter` puts the terminal's mouse in exactly that state whatever was
  on, and the way out turns that motion and that encoding off. Focus is a
  field of its own, mode 1004. `Renderer.setModes` changes them mid-session,
  writing only what differs — for the mouse, the old motion or encoding off
  before the new one on — and `leave` undoes what is on at the time.
- `Input`: the terminal's input, read. `next` reads the `Tty`, frames the
  bytes with `morse.KeyParser` and hands back morse's own events one at a
  time — the mouse as `mouse` and every answer to a question as a typed
  `reply`, so a program parses nothing twice and keeps values rather than
  bytes copied under a cap. A lone `ESC`, `ESC [` or `ESC O` waits the caller's
  timeout for the rest of a sequence and is then the key it also is; the end
  of the stream settles whatever was pending before it reports
  `EndOfStream`. It starts no thread: `next` blocks on the caller's `std.Io`
  and is stopped by cancelling the task it runs in, so nothing has to be
  written to the terminal to wake it. A property test feeds random streams
  through a pipe in reads of one to thirty-two bytes and checks the events
  are the parser's over the whole stream.
- `Tty.watchResize`, `unwatchResize`, `resized` and `resizeFile`: a
  `SIGWINCH` handler that writes one byte into a pipe. `Input` waits on the
  pipe beside the terminal and turns a wake into the same `resize` event an
  in-band report is, with the size and pixels the operating system has when
  it is read; a burst of signals is one event. `resized` is the same wake,
  asked without blocking, for a program with a loop of its own.
- `Tty.inputFile`, the file keys and replies arrive on.
- Each `Tty` that watches for a resize owns its pipe (`resizeFile`,
  `drainResize`), so two terminals watching each hear the signal and one
  stopping does not take the other's wake away; the handler goes in with the
  first watcher and the one it replaced comes back with the last.
- `Layers.repaint`: the next frame places every declared picture again, as
  though the terminal could have moved or dropped any of them. `Renderer`
  calls it on every repaint.
- The dump format is pinned byte for byte in the suite, on a screen that
  uses a bright ANSI name, a palette background, a truecolour foreground, a
  curly underline in a palette colour, a link, every attribute and a wide
  cluster's covered column; and the ids past sixty-two are pinned in order.
  A program keeping its goldens in the dump need not test the format
  itself.
- The conformance build replays the corpus through the same generator as
  the package's suite, proves that it explores, and draws every grapheme
  across resizes too.
- Round-trip properties across resizes, in the package's own suite and
  against the second emulator: the terminal resized first and keeping what
  fitted, frames at the old size landing after it, drags through sizes the
  program never hears of, and pictures placed across them. The conformance
  build also puts the probe's questions to the emulator.
- `Layers` owns an image's whole life, so a program writes no graphics
  command itself. `transmit` sends pixels under an id, chunked, deflated when
  that makes them smaller, and quiet unless an answer is asked for; `ready`
  says whether a layer can show it — at once when sent quietly, on the
  terminal's word when an answer was asked for, or when the caller's grace
  period runs out, after which a terminal that has never answered is not
  waited for again; `free` takes the pixels and every placement away, and
  `freeAll` does it for every image on the way out. `Image.State`,
  `Layers.answers` and `Layers.fallbacks` say where things stand. The layer
  fuzz sends, answers and frees between frames.
- `Palette`, `mix` and `Rgb`: what the terminal's colours look like.
  `Palette.ask` writes the questions for the foreground, the background and
  the sixteen slots; `update` folds the answers in; `resolve` turns any
  colour into the RGB it is drawn in, or null while its slot is unanswered,
  with the standard cube and grey ramp above the sixteen. `mix` is the step
  between two colours, which is what a tint toward the background is.
- `dumpScreenWith` and `DumpOptions`: the grid as text with a filler written
  for a wide cluster's covered column, so every line is as many characters as
  the grid has columns, for a program that reads a column back by its place
  in the line. `dumpScreen`'s documentation said it wrote such a filler, which
  it never did; it holds each cluster once, as before, and now says so.
- `Rule.gap`: cells left as they are between two glyphs, a spaced rule that
  reads as broken rather than drawn.
- `Window.sub`: the child over a rectangle of the window's own cells, the
  shape `Layout.split` and `Layout.repeat` hand back, clipped to the window.
- `Window.ink`, `Window.inked` and `Window.Ink`: a program's look applied to
  every cell a window writes. The ink is a function the program owns, given
  each stroke -- where on the screen it lands, how many columns it covers,
  what it holds and the style it was written in -- and answering the style
  it is drawn in; it may also watch the strokes, to light what is drawn in a
  bright style. Children inherit it, and a widget drawn through an inked
  window is the widget drawn plain with the look applied after, with no
  scratch screen. With no ink a write pays one branch; on a page of widgets
  the difference is below what the same code moved within the binary costs.
- `Window.linkAt`, the OSC 8 target under a cell — what a click there opens,
  with no table of where links were drawn, because a cell carries its link —
  and `Window.copyText`, one row's text between two columns as the terminal
  shows it, for a selection.
- In `visor.widgets`:
  - `TextInput`, text being typed laid out as rows with the cursor as a place
    in them. The layout is public — `rows`, `rowCount`, `place`, `at`,
    `prev`, `next`, `wordStart`, `lineStart`, `lineEnd` — because the program
    moving the cursor and the widget drawing it must agree on every break.
    Every byte belongs to exactly one row; widths are by cluster, so a wide
    or combined character moves as one. `draw` keeps the cursor's row in
    view through `TextInput.State`. Fuzzed.
  - `Scroll`, which rows of something longer a view shows: anchored at the
    bottom it follows the live end, and scrolled back it holds the rows on
    screen still while more arrive; anchored at the top it is a document.
    `Scroll.State` is the offset and the length it was taken against.
  - `Keys`, the keys that work here beside what they do, in one row, with
    `width` for a program deciding what to drop on a short row.
  - `Rule`, a line across a window or down it, in the glyph and style given.
  - `Sextants` and `sextant`: a picture in cells, two by three pixels a cell,
    for a terminal that draws no pictures; and `Marker.sextant` for `Canvas`.
  - `Block.corners`: corner marks with no lines between them, which take no
    room from the inside.
  - `List` draws the row a person picks from. An `Item` may be runs in
    styles of their own (`segments`, each a `List.Segment` that may start at
    a column and take at most so many), text against the right edge
    (`aside`), and rows under the first (`below`). The list has a
    `marker_style` for both markers, a `gap` after them, an `ellipsis` for
    what is cut, an `aside_gap`, and `text_min`, how far the text gives way
    to the aside before the aside is cut instead. `selected_style` may be
    null, for a program that styles the chosen item's runs itself, and so
    may `style`, which leaves the rows as they are and writes only the
    markers and the runs: a list laid over a panel whose ground is not the
    list's to set.
    `List.visible` says which items a window shows and how many it does not,
    for a head that says "N more". A test draws a picker by hand at
    worked-out columns and through the list and finds the same cells, and
    the conformance build reads a list back from the second emulator.
  - `Layout.repeat`, parts of one size with the spacing between them and the
    cells that do not divide left at the end, so a grid of columns lines up
    whatever their number; and `Layout.fitCount`, how many parts of at least
    a width fit.
  - `Tabs.divider_style` may be null, which spaces the titles apart by the
    divider's columns without drawing over what is there.
  - `Sparkline.mode = .level`: each point the nearest of the eight heights,
    never nothing, which is the sparkline a line of text wants.
- `Input.nextWithin`: the next event, or null when the caller's timeout
  passes first. What is buffered is handed over even past the deadline, and a
  lone `ESC` still waiting at it stays held for the next read, so a wait that
  ends on silence — a probe's quiet period after the device attributes —
  needs no second task and loses nothing to a cancelled read.
- `Tty.enter` and `Tty.leave`: raw mode and a renderer's `enter` in one call,
  and the way back. A screen entered this way is undone by `Tty.restore`,
  `Tty.close`, `restoreGlobal` and `Panic` too — modes, alternate screen and
  cursor before the terminal's mode — through a buffer on the stack and a
  write that cannot fail. `Renderer.deinit` takes a renderer off that path.

### Changed

- **A cell of printable ASCII beside another is known to stay apart
  without the break tables.** `text.joinsCell`, which the renderer asks for
  every cell it writes or prices on a terminal measuring clusters, answers
  that case at once: printable ASCII is Grapheme_Cluster_Break Other on both
  sides, which always breaks. The answer is the one the rules give, checked
  for every printable pair after every kind of cluster before it. A frame of
  a scrolled 200x50 grid takes 23% less time.
- **The scroll detector hashes a row in stretches of cells.** On a terminal
  without OSC 8 or scaled text, what it shows was fed to the hash one cell
  at a time, and the hash's streaming state cost more than the hashing. The
  hashes are the same; a scrolled 200x50 frame with detection on takes 19%
  less time.
- **A row the diff would write as one run is painted without being
  priced.** Where a changed row keeps a few cells, the renderer priced the
  diff and the paint in full before writing either. When the first cell
  changed and the run planner bridges every unchanged gap after it, the
  diff is the paint byte for byte, so it is painted at once; the bytes are
  the same as before on every frame. A frame of a scrolled 200x50 grid
  takes 20% less time.
- `Tty` builds on conduit's terminal primitives (`conduit.tty`) for raw
  mode, the way back, the size and the device's name, instead of its own
  copies of the same calls, and the suite's pseudo-terminal is conduit's.
  The dependency is pinned by commit until conduit's next release; the
  module visor imports links no C library on Linux. On Windows the input handle
  no longer asks for window-size records, which a terminal-sequence read
  never returns.
- **Breaking:** `Screen` no longer holds the pictures. The grid is text,
  and a program that shows pictures keeps a `Layers` beside its screen and
  passes it to `Renderer.draw(w, screen, layers, caps)`, null when it shows
  none, since the renderer is what orders the text pass before the first
  graphics command.
- **Breaking:** a table's row is `Table.Row`; `widgets.Row` is gone, so the
  one `Row` a program meets is `visor.Row`, the row a wrap produced. The
  renderer's scroll detection lives in `moved_rows.zig`, which leaves
  `Scroll` meaning one thing: the widget.
- **Breaking:** the renderer's own steps -- `prevRow`, `shiftPrev`,
  `hideForWrite`, `price`, `setStyle`, `setLink` -- are no longer public
  methods of `Renderer`. They were public only so the scroll detection in
  another file could call them, which made them part of the API by accident.
- **Breaking:** `Palette.update`, `Winsize.update` and `Caps.Probe.feed`
  take the typed replies `Input` hands back (`Event.reply`) rather than
  bytes to parse; `Caps.Probe.feed` takes a `morse.Event`.
- **Breaking:** `graphemeWidth` returns a `u16`. Measured by codepoint a
  cluster is the sum of its codepoints' widths, no longer clamped at two,
  because a terminal that measures that way gives each codepoint that takes
  columns cells of its own. `Parts` names those cells and `combinesOnly`
  says whether a cluster is one of them.
- **Breaking:** `Tabs.spanOf`, `Tabs.indexAt` and `Tabs.width` take the
  width method, so the spans a program hit-tests are the ones drawn on its
  screen.
- **Breaking:** `Tty.size` returns a `Winsize`, with the text area in pixels
  where the operating system has it, instead of a `Size`.
- **Breaking:** `Renderer.enter(w, caps, mode, modes)` takes the input modes
  as a fourth argument; `.{}` asks for none, as before.
- **Breaking:** `Tty.onResize` is gone. `watchResize` replaces it: a
  handler that only writes to a pipe, which a program reads through `Input`
  or asks with `resized`, rather than a function of the program's run in a
  signal context.
- **Breaking:** an image is named by the id the program chooses (`i=`),
  not by a number the terminal turns into an id. A program that picks its
  ids needs no answer to name a picture, sending new pixels to an id
  replaces them rather than leaving the old ones behind, and freeing one is
  exact. `Image.number`, `Image.acked` and `Image.handle` are gone, and so is
  `Layers.declareImage`: `transmit` records the image. `Layers.ack` matches
  by id and ignores an answer about any other.
- `dumpScreenStyles` names any number of styles. Past sixty-two every id is
  two characters, in the legend and the grid alike, where before the
  sixty-third style printed `?`. A cell's OSC 8 link is part of its style and
  is printed last as ` link=<uri>`, and the column a wide grapheme covers
  prints the id of the cell that covers it. The format is written out in the
  function's documentation, for programs that write the same dump from
  another renderer. **Breaking:** it and `Term.dumpStyles` can fail with
  `error.OutOfMemory`, on the screen's own allocator.
- A layer's placement is written before a departed layer's deletion, so a
  picture replaced by one under another id is covered before it goes.
- **Breaking:** `Caps.Probe` asks `morse.Probe`'s questions, in morse's
  order, and settles the way morse says a probe must: the device
  attributes answer proves the input path works and is not the end of the
  answers, because a multiplexer can give it while a question it forwarded
  is still on its way. `Caps.Probe.questions` is the `morse.Probe` asked
  (so the same write asks the colours and sizes for `Palette` and
  `Winsize`); `feed(event, now_ms)` records when the last answer came;
  `complete()` says every question asked has been answered; and
  `settled(now_ms, quiet_ms)` is complete, or the device attributes
  answered and quiet since the last answer for the caller's quiet period,
  on the caller's clock. The probe's own set of questions and its settling
  on DA1 are gone.
- **Breaking:** `Caps.Probe` has a `graphics_id` with no default, carried by
  the graphics question in place of the fixed 31, and only an answer carrying
  it sets `kitty_graphics`: an answer about one of the program's pictures is
  not an answer to the question.
- `Tty.open` on macOS opens the terminal under its device name when a
  standard stream is on it, rather than as `/dev/tty`, which the kernel's
  `poll` there cannot wait on.

### Fixed

- **The test emulator repeats what the pinned emulator repeats.** `REP`
  after a cluster printed the cluster's last codepoint again, a mark
  alone; libghostty-vt repeats the codepoint that began the cell (`e` +
  U+0301 then `CSI 2 b` is two more `e`), and joins the copies as it would
  any codepoint printed. The renderer repeats no cluster, so no output
  moves; `Term` is what the tests read a frame through.

- **A cluster that would join the cell on its left reaches a clustering
  terminal in a cell of its own, where mode 2027 off cannot keep it there.**
  A flag beside a lone regional indicator went out as it was, and a
  terminal measuring clusters joined the flag's first indicator to the
  lone one; measured by codepoint the flag takes four columns, so turning
  the mode off would not do. The left cell's columns are written blank,
  the cluster after them, then the left cell again, which joins nothing to
  its right (`Renderer.Stats.rejoined` counts them). A cluster that would
  join a blank as well is written as before.

- **Cells a clustering terminal would join stay apart.** A terminal in mode
  2027 joins a codepoint to the cell on the left of the cursor wherever the
  break rules find no break, so two regional indicators, a thumb and a skin
  tone, or anything and a spacing mark, drawn in cells of their own, showed
  as one cell. Such a cell now goes out with mode 2027 off around it, and a
  codepoint that would join its own copy is never repeated with `REP`.
  `Term`, the package's own emulator, joins the way the conformance build's
  emulator does, and the round trip draws these clusters in both.
- **A frame past 1024 bytes is bracketed.** The synchronised-output bracket
  was kept only for a frame larger than 8 KiB, on the reasoning that a
  smaller one reaches the terminal in one read. It does not: macOS's
  pseudo-terminal hands the terminal a write 1024 bytes at a time, so a
  frame of a few kilobytes arrived in pieces a terminal could draw between.
  `sync_gate` is 1024.
- **The properties had been testing almost nothing.** `std.testing.Smith`
  reads eight bytes for every value and answers the lowest in range when
  those bytes are out of it, and it ends a loop at the first byte that is not
  zero, so every replayed entry drew a one-by-one grid and not one frame,
  and the input pump drew an empty stream.
  Every property -- the round trips, the pump, the text input's layout and
  the split -- now reads through `corpus.Dice`, which answers a replayed
  entry from a generator the entry seeds and hands every question to the
  fuzzer under `--fuzz`, and a test beside each one fails unless the corpus
  draws the whole of every range. The resize property draws everything the
  others do, scaled text and clusters the width models disagree about
  included. What that found is below.
- Text drawn at a scale could be left torn in the grid after a scroll. When
  a scroll moved one block's head beside another block, clearing the torn
  block blanked the other block's cells inside its rectangle. `heal` now
  decides heads in reading order, a cell belongs to the first head that
  keeps it, and a cleared head gives back only its own cells.
- Scroll detection could choose a region whose edge ran through text drawn
  more than one row tall. The rows inside moved and the rest of the block
  did not, and the terminal cleared the block it no longer held whole. Such
  a region is now refused and the frame drawn the ordinary way.
- Bytes that are not UTF-8 could swallow the text after them. `Graphemes`
  decoded an ill-formed sequence through the byte that ended it, so a
  sequence cut short before a flag took the flag's first byte and left three
  stray continuation bytes. It now decodes the way a terminal does, one
  replacement character for each maximal subpart, and the next codepoint is
  whole. Found by the text input's fuzz.
- **Measured by codepoint, a cluster of several wide codepoints was drawn
  over the cells after it.** The grid held the astronaut (a woman, a joiner
  and a rocket) as one cell two columns wide; a terminal measuring by
  codepoint shows the woman in two columns and the rocket in the next two,
  over whatever the grid had there. `Screen.write` now puts such a cluster in
  the cells the terminal gives it, and `Term` prints it the same way. Found
  by the conformance round trip once its generator explored.
- On a screen one column wide measuring clusters, a mark after its base was
  lost: the second emulator joins a codepoint to the cell under a cursor
  waiting to wrap only past the first column. A base and its marks in that
  one column now go out with mode 2027 off around them, and a terminal
  measuring by codepoint joins the marks to the base there.
- Tabs, List, Table, Gauge, BarChart, Chart and Calendar measured their
  text by cluster whatever the screen measured by, so on a terminal
  measuring by codepoint a marker, a label or an alignment could be off by a
  column for every cluster the two measures disagree about. Every widget now
  measures the way the window's screen does.
- On Windows a lone `ESC` waited for the next key: the wait was the read,
  with no timeout. It now waits on the console's input handle for the
  caller's timeout first, passing over input records a read would not
  return, and settles the key as it does elsewhere.
- `Layers.transmit` allocated a buffer to deflate into on every call. The
  buffer is kept with the layers and reused, so sending pictures frame
  after frame allocates nothing once it has grown to the largest.
- `visor.version` was a literal kept equal to the manifest by a test. It is
  read from `build.zig.zon` at build time and documented as what it is:
  the last release the source is or descends from, with what has changed
  since under `[Unreleased]`.
- **Text was left on the screen after a resize.** A resize or a repaint gave
  the renderer a blank previous frame, and a row the new frame held blank was
  skipped as already blank, so whatever the terminal still showed there -- a
  label on the row it moved from, a frame drawn at the old size landing after
  the terminal changed -- stayed. The previous frame is now forgotten on a
  repaint (and on `repaintRow` for that row), so every row is written, a
  blank one erased to the end of the line. `Term.resize` keeps what fits, as
  a terminal's alternate screen does, instead of clearing, which is what hid
  this from the suite. A failed frame's retry now erases its blank rows too.
- **A picture could be left where a resize put it.** The terminal moves a
  placement with its row, or drops it with the row; the renderer took the
  placement to be where it had put it. Every declared picture is placed again
  on a repaint.
- **`Caps.Probe` read a terminal that has synchronised output or in-band
  resize reports as one without them.** Both are off when the probe asks, so
  such a terminal answers reset, and the probe took reset for no. Set, reset
  and permanently set now all mean the terminal has the mode. With it,
  `enter` turns in-band resize reports on where the terminal has them, and
  frames are bracketed where they are large enough.
- A wide grapheme moved beside another's covered column (a scroll whose
  rectangle holds the head and not the column) left that column carrying the
  other grapheme's text and style. The column is now the new head's.
- Bytes that are not UTF-8, written into the grid, reached the terminal as
  they were and were measured as something they were not. `Screen.write` and
  `writeScaled` now store the replacement character for them, which is what
  a terminal would have drawn. Found by the text input's fuzz.
- The way out (`Tty.restore`, `restoreGlobal`, the panic handler) put the
  terminal's mode back only after all output had been read, so a program
  exiting or panicking on a terminal that had stopped reading waited for
  ever. The mode now goes back at once, and unread input is thrown away
  first, so a late answer to a probe does not land in the shell.
- `wrap` by word broke a row one word early when the space that crossed the
  edge was itself the break: "ab cd efg" at five columns came out "ab",
  "cd ef", "g" instead of "ab cd", "efg".
- Measured by codepoint (`.wcwidth`), a nonspacing or enclosing mark, a
  variation selector and a joiner counted a column each; `wcwidth(3)` counts
  them as nothing, so "e" and a combining acute measured two.
- Entering with mouse modes, or changing them with `setModes`, could leave
  the terminal reporting no mouse at all: the modes went out in ascending
  order, and a terminal resets the motion it reports when any of 1000, 1002
  and 1003 goes off after another went on. `Modes.mouse` is now morse's
  `Mouse`, one motion and one encoding, and nothing written after an `h` can
  reset its setting.
- **A disagreement the conformance build reports fails it.** The build
  printed a disagreement with `std.debug.print` and returned an error, so a
  test that expected the error -- the link test provoking one on purpose --
  printed "link disagrees" and passed, and a report could sit beside a pass.
  Reports now go through `std.log.err`, which fails the test that logged
  them whatever it returns; a test that provokes a disagreement asks where
  it is without reporting it.
- `wrap` left an empty row before a cluster wider than the whole row; the
  cluster now takes a row of its own.
- `Tty.open` did not compile on macOS: Zig's libc bindings there have no
  `tcgetpgrp`. The foreground group is asked by ioctl, and a test now calls
  `open` so a platform it fails to compile on is caught by the suite.

## [0.2.1] - 2026-09-20

### Fixed

- `visor.version` said `0.1.0` in 0.2.0. It now says what the manifest says, and the test that checks it reads the manifest instead of a literal beside the constant.

## [0.2.0] - 2026-09-20

Inline mode, `REP`, explicit widths and scaled text, the render pass priced
arithmetically instead of emitted twice, and a fuzz over the image layers.

### Added

- `Caps.rep` is read: on a terminal with `REP`, a run of one narrow
  single-codepoint glyph in one style is written as the glyph and a repeat
  count, and `Stats.repeated` counts the cells it stood for. The emulator
  understands the sequence.
- `Caps.explicit_width` is read: a cluster the two width models disagree
  about is written with its width stated through OSC 66, and its row is
  diffed rather than repainted whole; under `Method.explicit` every cluster
  but ASCII is. `Stats.told` counts them. The emulator takes the width it is
  told, and the round trip runs a third time against a terminal measuring by
  codepoint that is told every width.
- `Caps.scaled_text` is read, and there is text to read it for:
  `Screen.writeScaled` and `Window.writeScaled` draw a grapheme at a scale of
  up to seven, as a head and a block of covered cells that `Cell.Shape.scale`
  and `Cell.rows` describe and `Screen.headOf` finds. Writing into any cell
  of the block clears it whole. The renderer writes the head as one OSC 66
  and never touches the block, `Stats.scaled` counts them, and without the
  capability the grapheme is drawn at its own size with the block blank. The
  emulator draws the block, and the round trip's generator writes scaled
  text. `Cell.width` now returns the columns a cell covers at its scale, as a
  `u4`; `Cell.glyphWidth` is the width before scaling.
- Inline mode. `Renderer.enter` with `Mode.inline` takes the screen's rows
  from the row the cursor is on, the terminal scrolling for the ones that do
  not fit, and saves an origin there; every move after that is relative to
  the cursor or to the restored origin, whichever is cheaper. `resize` takes
  more rows or gives them back blank on the next draw, a repaint starts from
  a blank screen at the origin, and `leave` puts the cursor on the row below
  with the last frame still showing. Scroll detection is off inline. The
  round trip runs for inline screens, and `examples/progress.zig` is one.
- The conformance build compares every column's link with the second
  emulator's, URI and `id` both, where before it compared the grapheme, the
  width and the style and let a link go unchecked.
- The image layers are fuzzed: random placements, moves, deletions, stacking
  changes and acknowledgements over the layers, with the checks that a frame
  with nothing new writes nothing, that the text pass is whole before the
  first graphics command, and that a deletion happens only for a picture that
  left and names it alone.

### Changed

- Built on morse 0.5.0.

### Removed

- `error.InlineModeUnsupported`, which `Renderer.enter` no longer returns.

### Fixed

- Row and run planning counts the exact output arithmetically instead of
  emitting candidates into counting writers, removing repeated render passes
  from changed frames without changing their bytes. Safe damage spans,
  printable ASCII measurement, and repeated SGR transitions reuse facts the
  renderer already knows as well.
- A failed frame write is retried as a complete repaint without losing text,
  damage, or image-layer changes.
- `Screen.writeCell` and `Window.writeCell` are replaced by `copyCell`, which
  names the source screen and safely re-interns pooled graphemes and links.
- Interning text or link targets borrowed from the same pool remains valid
  when growing that pool moves its backing allocation.
- Windows raw-mode setup restores the input console mode when configuring the
  output console fails.
- `Renderer.leave` unwinds terminal modes even when `Renderer.enter` stopped
  on a partial output write.
- Inserting an image layer re-places unchanged layers whose sorted z-position
  moved, preserving the declared stacking order.
- Word wrapping keeps the measured width of a word prefix consumed after an
  earlier break.
- The terminal emulator clamps large CSI scroll counts to the active region
  instead of trapping during signed conversion.
- Capability probing uses `Tc` and `RGB` for truecolour instead of treating a
  256-colour palette as direct RGB support.
- Capability probing sends a harmless kitty graphics query, allowing image
  layers to be enabled from the terminal's reply.
- Paragraph wrapping, alignment, horizontal scrolling, and row counts use the
  screen's configured width method; `rowCount` now takes that method.
- Canvas lines are clipped to the mark grid before rasterization, so distant
  off-canvas endpoints cannot leave gaps in the visible segment.
- Sparkline and bar-chart scaling handles the full `u64` value range without
  intermediate overflow.
- The terminal emulator reports OSC 8 allocation failures without consuming
  the link or silently writing following cells as unlinked text.
- Windows terminal opening closes the input console handle when opening the
  output console fails.
- Text fitting and wrapping compare exact internal widths, so strings beyond
  65,535 columns neither pass a saturated fit check nor overflow arithmetic.
- Scrollbar thumb sizing and positioning accepts the full public `usize`
  state range without intermediate overflow.
- Calendar weekday calculation covers the complete public `i32` year range.
- Layout splitting clips rectangles that cross the `u16` coordinate edge
  instead of trapping while narrowing their endpoints.
- The exported package version reports `0.1.0`, matching the manifest and
  released changelog.
- Damage is documented as a conservative change hint; restoring a cell before
  drawing is filtered against the renderer's previous-frame baseline.
- Diff runs bridge unchanged cells only when their actual text, style, and
  link bytes cost no more than moving the cursor over them.

## [0.1.0] - 2026-09-19

The first cut: a cell grid, a diff renderer, the terminal emulator the suite
checks them with, and a second module of widgets drawn on the grid.

### Added

- **The cell, the grid and the damage map.** A thirty-two byte `Cell`
  compared as memory: the grapheme in the cell up to six bytes and in a pool
  the screen owns beyond, the style `morse.Style`, the link an index into a
  table where the parameters are part of the identity. `Screen` keeps its own
  invariants — a wide cluster is a head and a covered column, overwriting
  either repairs the other, and one with a single column left becomes a
  spacer — so the widths across a row always sum to the row. Damage is marked
  only where a write changed a cell.

- **`Renderer.draw`**, a function of the previous frame, the screen and the
  capabilities to bytes: runs rather than cells, the cheaper of the diff and
  a whole row priced by emitting both into a writer that counts, the shortest
  cursor move by byte count, `EL` and `ECH` where a blank run is longer than
  the sequence that erases it, and no diff at all across a cluster the
  terminal may measure differently. `Renderer.Stats` counts what a frame
  cost.

- **`Window`**, a clipped view with `child`, `print`, `printSegment`,
  `writeCell`, `readCell`, `fill`, `clear`, `scroll`, `width`, `hit`,
  `showCursor`, `hideCursor` and `setCursorShape`. Printing never allocates.

- **`Layers`**, the kitty graphics protocol as an ordered stack the text pass
  never touches: a picture that moves is re-placed rather than deleted, one
  that leaves is deleted by name, and nothing waits for an acknowledgement.

- **`Caps`**, every field defaulting to what is safe on the oldest terminal,
  and `Caps.Probe`, which writes the questions and folds the answers in
  without reading an environment variable.

- **`Tty`**, this program's own terminal: raw mode, the alternate screen, the
  size, an opt-in resize signal, and `restoreGlobal` for a panic handler.

- **`Term`**, a terminal emulator as complete as the renderer's output,
  public because a program built on this package needs the same check.
  `expectScreensEqual` compares two grids cell by cell; `dumpScreen` and
  `dumpScreenStyles` write them out for a golden file.

- **`visor.widgets`**, the second module the base never imports. Immediate
  mode: a widget is a value built where it is drawn, handed a window, and
  gone by the end of the call; anything that survives the frame is a struct
  the caller owns and passes by pointer. `Layout` splits a rectangle by
  `fixed`, `percent`, `min`, `max` and `fill`, nested as deep as wanted, in
  one pass and with no solver. Then `Block`, `Paragraph`, `List`, `Table`,
  `Tabs`, `Gauge`, `LineGauge`, `Sparkline`, `BarChart`, `Chart`,
  `Scrollbar`, `Canvas` and `Calendar`. Every one of them is tested by
  drawing it into a grid, rendering the frame, feeding the bytes to the
  emulator and comparing the picture the terminal shows, so the suite proves
  the widget and the renderer together.

- **`zig build conformance`**, the round trip run a second time against a
  terminal emulator that is not this one's. The same four properties over the
  same committed corpus, read by column — every column's grapheme, width and
  style, the covered column of a wide cluster included — and twice, once with
  the terminal measuring by codepoint and once with it in mode 2027. It is a
  build of its own under `conformance/`, with its own manifest, so nothing
  that builds a program on this package ever fetches a terminal emulator. CI
  runs it on Linux and macOS.

- **`src/testing/corpus.zig`**, the generated inputs both round trips replay, as a
  module of its own so the suite inside the package and the conformance build
  outside it are given the same bytes.

- **Two more examples**, both built and run by `zig build examples`:
  `examples/viewer.zig`, a file viewer with a sidebar, a scrollbar, a status
  line and a resize, and `examples/gallery.zig`, every widget drawn once.

- **`zig build test --fuzz` builds and runs.** Zig 0.16.0's test runner
  cannot compile a fuzzing binary with error tracing on, so the test modules
  turn it off; the ordinary suite is unaffected. Two real failures came out
  of the first search beyond the committed corpus, both fixed below.

### Fixed

- **A frame that had nothing to write wrote twelve bytes.** The cursor was
  hidden before the text pass and shown again after it, so a frame whose
  damage map named rows that had not really changed — which is every frame of
  a program that marks what it redrew rather than what it changed — cost the
  two mode sequences. The cursor is now hidden before the first byte the pass
  writes and not before, and a row is compared as the terminal would see it,
  so a link on a terminal with no OSC 8 is not a difference either.

- **A split whose spacing did not fit put parts outside the area.** Four
  parts with three cells between them in a rectangle two cells tall charged
  the spacing anyway and placed the later parts past the edge. Positions are
  clamped to the area, and a part with no room left is empty.

[Unreleased]: https://github.com/pedronaugusto/visor/compare/v0.10.0...HEAD
[0.10.0]: https://github.com/pedronaugusto/visor/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/pedronaugusto/visor/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/pedronaugusto/visor/compare/v0.7.1...v0.8.0
[0.6.0]: https://github.com/pedronaugusto/visor/compare/v0.5.9...v0.6.0
[0.5.9]: https://github.com/pedronaugusto/visor/compare/v0.5.8...v0.5.9
[0.5.8]: https://github.com/pedronaugusto/visor/compare/v0.5.7...v0.5.8
[0.5.7]: https://github.com/pedronaugusto/visor/compare/v0.5.6...v0.5.7
[0.5.6]: https://github.com/pedronaugusto/visor/compare/v0.5.5...v0.5.6
[0.5.5]: https://github.com/pedronaugusto/visor/compare/v0.5.4...v0.5.5
[0.5.4]: https://github.com/pedronaugusto/visor/compare/v0.5.3...v0.5.4
[0.5.3]: https://github.com/pedronaugusto/visor/compare/v0.5.2...v0.5.3
[0.5.2]: https://github.com/pedronaugusto/visor/compare/v0.5.1...v0.5.2
[0.5.1]: https://github.com/pedronaugusto/visor/compare/v0.5.0...v0.5.1
[0.5.0]: https://github.com/pedronaugusto/visor/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/pedronaugusto/visor/releases/tag/v0.4.0
[0.3.0]: https://github.com/pedronaugusto/visor/releases/tag/v0.3.0
[0.2.1]: https://github.com/pedronaugusto/visor/releases/tag/v0.2.1
[0.2.0]: https://github.com/pedronaugusto/visor/releases/tag/v0.2.0
[0.1.0]: https://github.com/pedronaugusto/visor/releases/tag/v0.1.0
