const std = @import("std");
const NoResize = @import("shakedown").alloc.NoResize;
const widgets = @import("markdown.zig");
const visor = @import("visor");
const Harness = @import("harness.zig").Harness;
const t = std.testing;
const expect = @import("shakedown").expect;

test "markdown wrapping keeps nested quote bars and list hanging indents" {
    if (comptime !@hasDecl(widgets, "Markdown")) return t.expect(false);
    var doc = try widgets.Markdown.Document.init(t.allocator, "> one two three\n> > four five six\n\n- alpha beta gamma\n  continuation\n  - nested item");
    defer doc.deinit();
    const md: widgets.Markdown = .{ .document = &doc, .theme = .{} };
    var h = try Harness.init(t.allocator, 12, 10);
    defer h.deinit();
    try md.draw(h.window());
    try h.expectFrame("│ one two\n│ three\n│ │ four\n│ │ five six\n\n- alpha beta\n  gamma cont\n  inuation\n  - nested\n    item\n");
    try expect.equal(@as(usize, 10), md.rowCount(12, .unicode));
    h.screen.clear();
    try (widgets.Markdown{ .document = &doc, .theme = .{}, .scroll = 8 }).draw(h.window());
    try t.expectEqualStrings("  - nested", std.mem.trimEnd(u8, (try h.frame())[0..12], " "));
}

test "markdown fences and indented code stay verbatim and never wrap" {
    if (comptime !@hasDecl(widgets, "Markdown")) return t.expect(false);
    var doc = try widgets.Markdown.Document.init(t.allocator, "~~~zig\n> **literal** long\n```\n~~~~\n    x  y\n> ```\n> > prompt\n> ```\nafter");
    defer doc.deinit();
    var h = try Harness.init(t.allocator, 12, 5);
    defer h.deinit();
    const md: widgets.Markdown = .{ .document = &doc, .theme = .{ .code = .{ .dim = true } } };
    try md.draw(h.window());
    try h.expectFrame("> **literal*\n```\nx  y\n│ > prompt\nafter\n");
    try expect.equal(@as(usize, 5), md.rowCount(12, .unicode));
    try t.expect(h.styleAt(0, 0).dim);
}

test "markdown inline styles and links survive wide character wrapping" {
    if (comptime !@hasDecl(widgets, "Markdown")) return t.expect(false);
    // `***`, as `---` under a paragraph's line would make it a heading.
    var doc = try widgets.Markdown.Document.init(t.allocator, "# Title\n**bold** *slant* `x * y` [中中 ok](https://example.org/a)\n***");
    defer doc.deinit();
    var h = try Harness.init(t.allocator, 10, 6);
    defer h.deinit();
    const md: widgets.Markdown = .{ .document = &doc, .theme = .{ .heading = @splat(.{ .bold = true }), .strong = .{ .bold = true }, .emphasis = .{ .italic = true }, .inline_code = .{ .reverse = true }, .link = .{ .underline = .single } } };
    try md.draw(h.window());
    try h.expectFrame("Title\nbold slant\nx * y 中中\nok\n──────────\n\n");
    try t.expect(h.styleAt(0, 0).bold);
    try t.expect(h.styleAt(0, 1).bold);
    try t.expect(h.styleAt(5, 1).italic);
    try t.expect(h.styleAt(0, 2).reverse);
    const cell = h.term.screen().readCell(6, 2).?;
    try t.expectEqualStrings("https://example.org/a", h.term.screen().target(cell.link).?.uri);
    try t.expectEqualStrings("https://example.org/a", h.term.screen().target(h.term.screen().readCell(0, 3).?.link).?.uri);
}

test "markdown edges handle empty widths literal delimiters and unsafe targets" {
    if (comptime !@hasDecl(widgets, "Markdown")) return t.expect(false);
    var doc = try widgets.Markdown.Document.init(t.allocator, "> > > 中\n[ok](https://x/\x1b)\n*open `span\n\\*escaped\\*\n````\n~~~\n");
    defer doc.deinit();
    const md: widgets.Markdown = .{ .document = &doc, .theme = .{} };
    try expect.equal(@as(usize, 0), md.rowCount(0, .unicode));
    var h = try Harness.init(t.allocator, 1, 8);
    defer h.deinit();
    try md.draw(h.window());
    _ = try h.frame();
    try t.expectEqualStrings("│", h.screen.textAt(0, 0));
    for (0..h.screen.dimensions().rows) |row| {
        const cells = h.screen.rowAt(@intCast(row));
        for (0..cells.len()) |col| try expect.equal(visor.Link.none, cells.get(col).?.link);
    }
    var empty = try widgets.Markdown.Document.init(t.allocator, "");
    defer empty.deinit();
    try expect.equal(@as(usize, 0), (widgets.Markdown{ .document = &empty, .theme = .{} }).rowCount(10, .unicode));
}

test "markdown owns its input and releases every failed parse allocation" {
    if (comptime !@hasDecl(widgets, "Markdown")) return t.expect(false);
    const Check = struct {
        fn parse(a: std.mem.Allocator) !void {
            const source = try a.dupe(u8, "# heading\n> [**label**](https://x/(a))\n\n- item\n  more\n~~~\n\tcode\n~~~");
            defer a.free(source);
            var doc = try widgets.Markdown.Document.init(a, source);
            defer doc.deinit();
            @memset(source, 'x');
            const md: widgets.Markdown = .{ .document = &doc, .theme = .{} };
            try t.expect(md.rowCount(20, .unicode) > 0);
            try t.expect(std.mem.startsWith(u8, doc.source(), "# heading"));
        }
    };
    var no_resize: NoResize = .init(t.allocator);
    try t.checkAllAllocationFailures(no_resize.allocator(), Check.parse, .{});
}

test "markdown inline nesting escapes and exact code delimiters" {
    if (comptime !@hasDecl(widgets, "Markdown")) return t.expect(false);
    var doc = try widgets.Markdown.Document.init(t.allocator, "**bold *both*** and snake_case_here\n``a ` b`` and `open\n\\*plain\\* [*label*](https://x/(a))");
    defer doc.deinit();
    var h = try Harness.init(t.allocator, 40, 3);
    defer h.deinit();
    try (widgets.Markdown{ .document = &doc, .theme = .{ .strong = .{ .bold = true }, .emphasis = .{ .italic = true } } }).draw(h.window());
    try h.expectFrame("bold both and snake_case_here a ` b and\n`open *plain* label\n\n");
    try t.expect(h.styleAt(5, 0).bold and h.styleAt(5, 0).italic);
    const cell = h.term.screen().readCell(14, 1).?;
    try t.expectEqualStrings("https://x/(a)", h.term.screen().target(cell.link).?.uri);
}

test "markdown code scrolling tabs and clipped windows agree with row counts" {
    if (comptime !@hasDecl(widgets, "Markdown")) return t.expect(false);
    var doc = try widgets.Markdown.Document.init(t.allocator, "    \t中x\n\n> > > > > words\n1. 中 中\n2) tail");
    defer doc.deinit();
    var h = try Harness.init(t.allocator, 8, 5);
    defer h.deinit();
    const md: widgets.Markdown = .{ .document = &doc, .theme = .{}, .scroll_columns = 5 };
    try md.draw(h.window().child(.{ .col = 1, .cols = 6 }));
    // Half of the wide character is scrolled away, and the other is blank.
    try h.expectFrame("  x\n\n │ │ │\n 1. 中\n    中\n");
    try expect.equal(@as(usize, 7), md.rowCount(6, .unicode));
}

test "markdown code scrolled sideways keeps under each other what stood so" {
    var doc = try widgets.Markdown.Document.init(t.allocator, "~~~\n\tx\n    x\na\tx\n中 x\n~~~");
    defer doc.deinit();
    const frames = [_][]const u8{
        "    x\n    x\na   x\n中 x\n",
        "   x\n   x\n   x\n  x\n",
        "  x\n  x\n  x\n x\n",
        " x\n x\n x\nx\n",
        "x\nx\nx\n\n",
        "\n\n\n\n",
    };
    for (frames, 0..) |want, n| {
        var h = try Harness.init(t.allocator, 6, 4);
        defer h.deinit();
        try (widgets.Markdown{ .document = &doc, .theme = .{ .code = .{ .bg = .ansi(.red) } }, .scroll_columns = @intCast(n) }).draw(h.window());
        try h.expectFrame(want);
        // The blanks are the code's.
        if (n == 1) for (0..4) |row| try expect.equal(visor.Color.ansi(.red), h.styleAt(0, @intCast(row)).bg);
    }
}

test "markdown document exposes only borrowed const parsing ranges" {
    const Document = widgets.Markdown.Document;
    var doc = try Document.init(t.allocator, "**label** [link](https://x)");
    defer doc.deinit();
    const source: []const u8 = doc.source();
    const text: []const u8 = doc.text();
    try t.expectEqualStrings("**label** [link](https://x)", source);
    try t.expectEqualStrings("label link", text);
    try expect.equal(@as(usize, 1), doc.blocks().len);
    for (doc.spans()) |span| try t.expect(span.end <= text.len);
}

test "markdown borrowed rows match drawing and preserve block structure" {
    var doc = try widgets.Markdown.Document.init(t.allocator, "# title\n\n> - one two three four\n> ~~~zig\n> a\tb\n> ~~~\n    code\n---\n中 中 中");
    defer doc.deinit();
    for ([_]visor.Measure{ .unicode, .wcwidth }) |measure| {
        for ([_]u16{ 0, 1, 4, 9, 20 }) |cols| {
            const md: widgets.Markdown = .{ .document = &doc, .theme = .{} };
            var rows = widgets.Markdown.Rows.init(&doc, cols, measure);
            var whole = try Harness.init(t.allocator, cols, @intCast(md.rowCount(cols, measure)));
            defer whole.deinit();
            whole.screen.measure = measure;
            try md.draw(whole.window());
            var count: usize = 0;
            while (rows.next()) |row| : (count += 1) {
                try t.expectEqualStrings(doc.text()[row.start..row.end], row.text);
                try expect.equal(@intFromPtr(doc.text().ptr) + row.start, @intFromPtr(row.text.ptr)); // safe: addresses are compared, never dereferenced, to show the row borrows the document text
                try expect.equalDeep(doc.blocks()[row.block_index], row.block);
                if (row.block.fence) |f| {
                    try expect.equal(@as(u8, '~'), f.char);
                    try expect.equal(@as(usize, 3), f.count);
                    try t.expectEqualStrings("zig", f.info);
                }
                var one = try Harness.init(t.allocator, cols, 1);
                defer one.deinit();
                one.screen.measure = measure;
                // An application renders the borrowed row with its own annotations.
                const b = row.block;
                const prefix: u16 = @intCast(@min(@as(u32, b.depth) * 2 + b.indent, cols));
                var bar: u32 = 0;
                while (bar < b.depth and bar * 2 < cols) : (bar += 1) try one.window().write(@intCast(bar * 2), 0, "│", .{}, .none);
                if (b.kind == .rule) {
                    for (prefix..cols) |x| try one.window().write(@intCast(x), 0, "─", .{}, .none);
                } else {
                    if (row.first) _ = try one.window().printSegment(.{ .text = b.marker }, .{ .col = prefix });
                    var x: u32 = @intCast(@min(@as(usize, prefix) + b.marker.len, cols));
                    var column: u32 = 0;
                    var glyphs = visor.Graphemes.init(row.text);
                    while (glyphs.next()) |g| {
                        const tab = b.kind == .code and std.mem.eql(u8, g, "\t");
                        const width: u32 = if (tab) 4 - column % 4 else visor.graphemeWidth(g, measure);
                        column += width;
                        if (x + width > cols) break;
                        if (tab) {
                            for (0..width) |offset| try one.window().write(@intCast(x + offset), 0, " ", .{}, .none);
                        } else try one.window().write(@intCast(x), 0, g, .{}, .none);
                        x += width;
                    }
                }
                for (0..cols) |x| try expect.equalDeep(whole.screen.readCell(@intCast(x), @intCast(count)), one.screen.readCell(@intCast(x), 0));
            }
            try expect.equal(md.rowCount(cols, measure), count);
            try expect.equal(null, rows.next());
        }
    }
}

/// Every line `Quoted` reads off `source`, as `depth|body|code`.
fn quotedLines(source: []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(t.allocator);
    errdefer out.deinit();
    var lines: widgets.Markdown.Quoted = .init(source);
    while (lines.next()) |line| try out.writer.print("{d}|{s}|{}\n", .{ line.depth, line.body, line.code });
    return out.toOwnedSlice();
}

test "quoted lines take the quotation off and keep a fence's own markers" {
    const got = try quotedLines("say\n> one\n  > >  two\n> ```\n> > prompt\n> ```\n>\n    > code\r\nend\n");
    defer t.allocator.free(got);
    try t.expectEqualStrings(
        \\0|say|false
        \\1|one|false
        \\2| two|false
        \\1|```|true
        \\1|> prompt|true
        \\1|```|true
        \\1||false
        \\0|    > code|false
        \\0|end|false
        \\0||false
        \\
    , got);
}

test "quoted lines close a fence only with its own character, at least as long, at its depth" {
    const got = try quotedLines("````\n```\n~~~~\n```` x\n> ````\n`````\n    ```\n```\n~~~\n");
    defer t.allocator.free(got);
    try t.expectEqualStrings(
        \\0|````|true
        \\0|```|true
        \\0|~~~~|true
        \\0|```` x|true
        \\0|> ````|true
        \\0|`````|true
        \\0|    ```|false
        \\0|```|true
        \\0|~~~|true
        \\0||true
        \\
    , got);
}

test "quoted lines open no fence at a code span, and end one with its quote" {
    const got = try quotedLines("```ls -la``` lists\nplain\n~~~ a`b\n    ~~~\nx\n   ~~~\n> ```\n> code\nafter\n> ```\n\n> > ```\n> ~~~\n> y");
    defer t.allocator.free(got);
    try t.expectEqualStrings(
        \\0|```ls -la``` lists|false
        \\0|plain|false
        \\0|~~~ a`b|true
        \\0|    ~~~|true
        \\0|x|true
        \\0|   ~~~|true
        \\1|```|true
        \\1|code|true
        \\0|after|false
        \\1|```|true
        \\0||false
        \\2|```|true
        \\1|~~~|true
        \\1|y|true
        \\
    , got);
}

test "quoted lines say which line opens and which closes, and the fence's info" {
    var lines: widgets.Markdown.Quoted = .init("   ~~~ zig \nx\n~~~");
    const open = lines.next().?;
    try t.expect(open.opens and !open.closes);
    try t.expectEqualStrings("zig", open.fence.?.info);
    try expect.equal(@as(u8, '~'), open.fence.?.char);
    const inside = lines.next().?;
    try t.expect(inside.code and !inside.opens and !inside.closes);
    try t.expectEqualStrings("x", inside.text);
    const close = lines.next().?;
    try t.expect(close.closes);
    try t.expect(lines.next() == null);
}

test "a document's fenced blocks are the ones quoted lines find" {
    const source = "> ```\n> > prompt\n> ```\n    ```\n> x\n~~~\n```\n> y\n~~~\nz";
    var doc = try widgets.Markdown.Document.init(t.allocator, source);
    defer doc.deinit();
    var at: usize = 0;
    var matched: usize = 0;
    var lines: widgets.Markdown.Quoted = .init(source);
    while (lines.next()) |line| {
        if (!line.code or line.opens or line.closes) continue;
        while (doc.blocks()[at].fence == null) at += 1;
        const block = doc.blocks()[at];
        try expect.equal(line.depth, block.depth);
        try t.expectEqualStrings(line.body, doc.text()[block.start..block.end]);
        at += 1;
        matched += 1;
    }
    try expect.equal(@as(usize, 3), matched);
    for (doc.blocks()[at..]) |block| try t.expect(block.fence == null);
}

test "markdown reads GitHub Flavored Markdown: strikethrough struck, breaks, setext headings, references and bare addresses" {
    var doc = try widgets.Markdown.Document.init(t.allocator, "Head\n====\n~~gone~~ a\\\nb &amp; [r][1] www.x.org ![pic](p.png)\n\n[1]: https://e.org/r\n");
    defer doc.deinit();
    var h = try Harness.init(t.allocator, 30, 4);
    defer h.deinit();
    const md: widgets.Markdown = .{ .document = &doc, .theme = .{ .heading = @splat(.{ .bold = true }), .strikethrough = .{ .strikethrough = true } } };
    try md.draw(h.window());
    // The definition shows nothing; the hard break starts a row of its own.
    try h.expectFrame("Head\ngone a\nb & r www.x.org pic\n\n");
    try t.expect(h.styleAt(0, 0).bold);
    try t.expect(h.styleAt(0, 1).strikethrough);
    try t.expect(!h.styleAt(5, 1).strikethrough);
    const screen = h.term.screen();
    try t.expectEqualStrings("https://e.org/r", screen.target(screen.readCell(4, 2).?.link).?.uri);
    try t.expectEqualStrings("http://www.x.org", screen.target(screen.readCell(6, 2).?.link).?.uri);
    try t.expectEqualStrings("p.png", screen.target(screen.readCell(16, 2).?.link).?.uri);
    try expect.equal(@as(u3, 1), doc.blocks()[0].heading);
}

test "markdown items nest by their parents' markers and an empty item is its marker" {
    var doc = try widgets.Markdown.Document.init(t.allocator, "1. one\n\n   more\n   - two\n-\n");
    defer doc.deinit();
    var h = try Harness.init(t.allocator, 12, 6);
    defer h.deinit();
    try (widgets.Markdown{ .document = &doc, .theme = .{} }).draw(h.window());
    try h.expectFrame("1. one\n\n   more\n   - two\n-\n\n");
}

test "the type a row iterator's public field holds is named from visor.markdown" {
    try t.expect(?widgets.RowIterator.TableState == @FieldType(widgets.RowIterator, "table"));
}

test "markdown's own lines take one column, narrow and wide" {
    var doc = try widgets.Markdown.Document.init(t.allocator, "> q\n\n***\n\n| a | b |\n|---|---|\n| c | d |");
    defer doc.deinit();
    const md: widgets.Markdown = .{ .document = &doc, .theme = .{} };
    for ([_]visor.Ambiguous{ .narrow, .wide }, [_][]const u8{
        "\u{2502} q\n\n\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\u{2500}\n\na \u{2502} b\n\u{2500}\u{2500}\u{253c}\u{2500}\u{2500}\nc \u{2502} d\n",
        "| q\n\n------\n\na | b\n--+--\nc | d\n",
    }) |ambiguous, want| {
        var h = try Harness.initMeasured(t.allocator, 6, 7, .{ .method = .unicode, .ambiguous = ambiguous });
        defer h.deinit();
        try md.draw(h.window());
        try h.expectFrame(want);
    }
}

/// A highlighter that knows one word, and counts what it is asked.
const Words = struct {
    asked: usize = 0,
    code: []const u8 = "",
    info: []const u8 = "",
    spans: [8]widgets.Markdown.CodeSpan = undefined,

    fn find(context: ?*anyopaque, code: []const u8, info: []const u8) []const widgets.Markdown.CodeSpan {
        const w: *Words = @ptrCast(@alignCast(context.?)); // safe: `context` is the `Words` the test gave
        w.asked += 1;
        w.code = code;
        w.info = info;
        var n: usize = 0;
        var at: usize = 0;
        while (std.mem.findPos(u8, code, at, "var\nx")) |found| : (n += 1) {
            at = found + 5;
            w.spans[n] = .{ .start = found, .end = at, .style = .{ .bold = true } };
        }
        return w.spans[0..n];
    }
};

test "code has the styles of the program's highlighter, across its lines" {
    var doc = try widgets.Markdown.Document.init(t.allocator, "var\nx\n\n> ```zig one\n> a var\n> x\tb\n>\n> var\n> ```\n\n    var\n    x");
    defer doc.deinit();
    var words: Words = .{};
    var md: widgets.Markdown = .{ .document = &doc, .theme = .{ .code = .{ .dim = true } }, .highlighter = .{ .context = &words, .spans = &Words.find } };
    var h = try Harness.init(t.allocator, 10, 6);
    defer h.deinit();
    try md.draw(h.window());
    try h.expectFrame("var x\n\n│ a var\n│ x   b\n│\n│ var\n");
    // Asked once for the run, with all of it, and not for prose.
    try expect.equal(@as(usize, 1), words.asked);
    try t.expectEqualStrings("a var\nx\tb\n\nvar", words.code);
    try t.expectEqualStrings("zig one", words.info);
    // `var`, then `x`, over the theme's own style and nothing else.
    for ([_]bool{ false, false, false, false, true, true, true }, 0..) |want, col| try expect.equal(want, h.styleAt(@intCast(col), 2).bold);
    for ([_]bool{ false, false, true, false, false }, 0..) |want, col| try expect.equal(want, h.styleAt(@intCast(col), 3).bold);
    try t.expect(h.styleAt(2, 3).dim and !h.styleAt(2, 5).bold);

    // From part way down a run, and on to the next.
    md.scroll = 3;
    h.screen.clear();
    words.asked = 0;
    try md.draw(h.window());
    try h.expectFrame("│ x   b\n│\n│ var\n\nvar\nx\n");
    try t.expect(h.styleAt(2, 0).bold);
    try expect.equal(@as(usize, 2), words.asked);
    try t.expectEqualStrings("var\nx", words.code);
    try t.expectEqualStrings("", words.info);
}

test "spans out of a highlighter's own order or past the code do no harm" {
    var doc = try widgets.Markdown.Document.init(t.allocator, "```\nabc\nd\n```");
    defer doc.deinit();
    const Wrong = struct {
        const spans = [_]widgets.Markdown.CodeSpan{
            .{ .start = 90, .end = 99, .style = .{ .bold = true } },
            .{ .start = 3, .end = 1, .style = .{ .bold = true } },
            .{ .start = 0, .end = std.math.maxInt(usize), .style = .{ .bold = true } },
        };
        fn all(_: ?*anyopaque, _: []const u8, _: []const u8) []const widgets.Markdown.CodeSpan {
            return &spans;
        }
    };
    var h = try Harness.init(t.allocator, 4, 2);
    defer h.deinit();
    try (widgets.Markdown{ .document = &doc, .theme = .{}, .highlighter = .{ .spans = &Wrong.all } }).draw(h.window());
    try h.expectFrame("abc\nd\n");
}
