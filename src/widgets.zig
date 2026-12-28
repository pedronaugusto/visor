//! Widgets on `visor`.
//!
//! A widget is a value built where it is drawn, handed a window, and gone by
//! the end of the call. There is no retained tree, no callback, no focus
//! model and no loop: a program drawing a frame already has all four, and a
//! widget set that brings its own takes the program's away.
//!
//! Anything that has to survive the frame is a second struct the caller
//! owns and passes by pointer — a list's selection and scroll, a table's,
//! a scrollbar's position. The widget reads it, may move it to keep the
//! selection on screen, and forgets it.
//!
//! Retained buffers take an allocator when initialized. Drawing into cells
//! can allocate when the screen interns a long grapheme or a link; picture
//! transmission allocates through the allocator supplied by the caller.
//!
//! These are `visor.widgets`, a namespace of the same module as the base:
//! one import, one fetch. The widgets build on the base's files and the
//! base's files never import them; `visor.zig` only names this file, as the
//! last thing it exports. Zig compiles what a program uses, so a program
//! that never touches a widget builds none of them.

const visor = @import("widgets/base.zig");

/// What every widget's `draw` can fail with, `visor.DrawError`.
pub const DrawError = visor.DrawError;

const layout_mod = @import("widgets/layout.zig");

//=========================================================================
// Layout.
//=========================================================================

/// A rectangle split into parts along one axis.
pub const Layout = layout_mod.Layout;
/// How much of an axis one part of a split takes.
pub const Constraint = layout_mod.Constraint;
/// Which way a split runs.
pub const Direction = layout_mod.Direction;
/// Cells taken off the four sides of a rectangle.
pub const Padding = layout_mod.Padding;
/// Where something sits in the space it was given.
pub const Align = layout_mod.Align;
/// A rectangle of a given size placed in an area, aligned along both axes.
pub const place = layout_mod.place;
/// How far into an outer length something of an inner length starts.
pub const offset = layout_mod.offset;

//=========================================================================
// The widgets.
//=========================================================================

/// A frame, a title and padding around a window.
pub const Block = @import("widgets/block.zig").Block;
/// Lines of text, wrapped, aligned and scrolled.
pub const Paragraph = @import("widgets/paragraph.zig").Paragraph;
/// Styled items at the left and right edges of one row.
pub const Edges = @import("widgets/edges.zig").Edges;
/// Items in a column, with a selection that scrolls itself into view.
pub const List = @import("widgets/list.zig").List;
/// Nodes under nodes, opened and closed by the program, with a selection.
pub const Tree = @import("widgets/tree.zig").Tree;
/// Rows in columns, with a header and a selection.
pub const Table = @import("widgets/table.zig").Table;
/// Titles in a row, one of them chosen.
pub const Tabs = @import("widgets/tabs.zig").Tabs;
/// A proportion, as a bar across a rectangle.
pub const Gauge = @import("widgets/gauge.zig").Gauge;
/// A proportion, as a line one row tall.
pub const LineGauge = @import("widgets/gauge.zig").LineGauge;
/// A series as one row of blocks.
pub const Sparkline = @import("widgets/sparkline.zig").Sparkline;
/// Named values as bars.
pub const BarChart = @import("widgets/barchart.zig").BarChart;
/// Datasets on axes, as lines or as points.
pub const Chart = @import("widgets/chart.zig").Chart;
/// Where a viewport is in something longer.
pub const Scrollbar = @import("widgets/scrollbar.zig").Scrollbar;
/// A plane to draw shapes on, in the caller's own coordinates.
pub const Canvas = @import("widgets/canvas.zig").Canvas;
/// One month, as weeks in rows.
pub const Calendar = @import("widgets/calendar.zig").Calendar;
/// Text being typed, laid out as rows, with the cursor as a place in them.
pub const TextInput = @import("widgets/text_input.zig").TextInput;
/// Text being typed on one row, scrolled sideways, with a mask, a placeholder
/// and a suggestion.
pub const LineInput = @import("widgets/line_input.zig").LineInput;
/// A number three rows tall.
pub const Digits = @import("widgets/digits.zig").Digits;
/// A mark that turns while something is under way, a frame for each step.
pub const Spinner = @import("widgets/spinner.zig").Spinner;
/// Which rows of something longer a view shows, held still while it grows.
pub const Scroll = @import("widgets/scroll.zig").Scroll;
/// The keys that work here, each beside what it does.
pub const Keys = @import("widgets/keys.zig").Keys;
/// Every key that works here, a group a column.
pub const KeyHelp = @import("widgets/keys.zig").KeyHelp;
/// A line across a window or down it.
pub const Rule = @import("widgets/rule.zig").Rule;
/// A picture drawn in cells, two by three pixels a cell.
pub const Sextants = @import("widgets/sextants.zig").Sextants;
/// The block sextant for a pattern of six lit pixels.
pub const sextant = @import("widgets/sextants.zig").sextant;

/// The marks a canvas can draw with, and how many of them fit in a cell.
pub const Marker = @import("widgets/canvas.zig").Marker;
/// A dataset on a chart, and how it is drawn.
pub const Dataset = @import("widgets/chart.zig").Dataset;
/// One side of a chart: its bounds, its title and its labels.
pub const Axis = @import("widgets/chart.zig").Axis;
/// One bar of a bar chart.
pub const Bar = @import("widgets/barchart.zig").Bar;
/// One line of a paragraph.
pub const Line = @import("widgets/paragraph.zig").Line;
/// One item of a list.
pub const Item = @import("widgets/list.zig").Item;
/// A day, as a calendar counts them.
pub const Date = @import("widgets/calendar.zig").Date;
