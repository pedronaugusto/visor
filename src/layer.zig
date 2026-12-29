//! Pictures under and over the text, from the bytes sent to the placement
//! taken away.
//!
//! An image is pixels the terminal was sent under an id the program chose; a
//! layer is one placement of one image, at a rectangle of cells, in a stack.
//! `Layers` owns the whole of an image's life — sending it, placing it,
//! moving it, taking it away and freeing it — so a program never writes a
//! graphics command itself.
//!
//! The text pass never writes a graphics command and never deletes a
//! placement: that is a rule of this package, not an implementation detail,
//! and it has a test. It exists because the usual answer — delete every
//! placement at the start of every frame that changed a cell — makes a
//! picture flicker or vanish whenever anything near it is redrawn.
//!
//! A layer that moves or resizes is **re-placed**, not deleted and placed
//! again: the protocol says a second placement with the same image and
//! placement id replaces the first without flicker. A layer that leaves is
//! deleted by name, and after the frame's placements, so a picture swapped
//! for another is never a gap.
//!
//! Nothing here waits for the terminal. An image sent quietly is ready at
//! once; one sent asking for an answer is ready when the answer comes, or
//! when the caller's grace period runs out, and a terminal that has never
//! answered is not waited for again. The time is always the caller's.
//!
//! What this file will never hold: an image decoder, a file format, or a
//! clock. Sixel pixels and iTerm2 file bytes are retained for redraws;
//! their writers are morse's. The diff renderer owns their damage because
//! neither protocol has a placement id.

const std = @import("std");
const builtin = @import("builtin");
const morse = @import("dependencies.zig").morse;
const warp = @import("dependencies.zig").warp;
const aegis = @import("dependencies.zig").aegis;
/// A reading of the caller's clock, the one its timestamps are taken on.
const Reading = aegis.units.Instant(.caller, .nanosecond, i96);

const geom = @import("geom.zig");
const Caps = @import("caps.zig").Caps;
const shm = @import("layer/shm.zig");
const Winsize = @import("winsize.zig").Winsize;

const Allocator = std.mem.Allocator;
const Rect = geom.Rect;

/// The id of a picture, the protocol's `i=`: morse's, so a program's ids and the ones it asks the terminal about are the same type.
pub const ImageId = morse.graphics.ImageId;
/// Which placement of a picture, the protocol's `p=`.
pub const PlacementId = morse.graphics.PlacementId;
/// A size or an offset in pixels.
pub const Pixels = morse.graphics.Pixels;
const Writer = std.Io.Writer;

/// Pixels the terminal was sent, under the id the program chose.
pub const Image = struct {
    /// The id, the protocol's `i=`. The program chooses it, so a program
    /// sharing the terminal's image space with nothing else can name its
    /// pictures without a round trip, and a question it asks the terminal
    /// about graphics (`Caps.Probe.graphics_id`) can use one it never sends
    /// a picture under.
    id: ImageId,
    /// Storage protocol; inline images live here until retired.
    protocol: Caps.Pictures = .kitty,
    /// How wide the image is, in pixels.
    width: Pixels = .fromRaw(0),
    /// How tall it is, in pixels.
    height: Pixels = .fromRaw(0),
    /// Private: whether the terminal has it, which `state` reads; moved only
    /// along `Status`'s edges.
    status: Status.Runtime(void) = sending(false),
    /// Private: whether the terminal was asked to answer for it and has not.
    asked: bool = false,
    /// Private: how many answers for pictures sent under this id before it
    /// are still to come. The terminal answers in the order it was asked,
    /// and by the id alone, so they are told apart by counting.
    owed: u32 = 0,
    /// When it was sent, on the caller's clock.
    sent: std.Io.Timestamp = .zero,
    /// The name it was sent through, until the terminal answers. This is
    /// diagnostic metadata; Layers keeps the cleanup owner privately.
    shm: ?shm.Name = null,

    /// Whether the terminal has an image.
    pub const State = enum {
        /// Sent asking for an answer, and none has come.
        loading,
        /// The terminal has it: it said so, it was sent quietly, or the
        /// caller's grace period ran out.
        ready,
        /// The terminal refused it. Send it again.
        failed,
    };

    /// Whether the terminal has it.
    pub fn state(image: Image) State {
        return image.status.current();
    }

    /// What moves a picture's state: the terminal's word, or silence the
    /// program takes for it.
    const Word = enum { has, refused };

    /// A picture refused stays refused: sent again, it is a new record.
    const Status = aegis.state.Machine(State, Word, .{
        .initial = .loading,
        .terminal = &.{.failed},
        .edges = &.{
            .{ .from = .loading, .on = .has, .to = .ready },
            .{ .from = .loading, .on = .refused, .to = .failed },
            .{ .from = .ready, .on = .has, .to = .ready },
            .{ .from = .ready, .on = .refused, .to = .failed },
        },
    });

    /// A picture's state as it is sent: loading when the terminal is asked
    /// to answer, ready when it is not.
    fn sending(asks: bool) Status.Runtime(void) {
        var status: Status.Runtime(void) = .init({});
        if (!asks) _ = status.step(.has) catch aegis.assert.never("loading takes `has`");
        return status;
    }

    /// The terminal has it, or its silence is taken for that.
    fn has(image: *Image) void {
        // A refused picture stays refused.
        if (image.status.isTerminal()) return;
        _ = image.status.step(.has) catch aegis.assert.never("loading and ready both take `has`");
    }

    /// Sending it failed: it is refused, and no answer for it is counted on.
    fn undelivered(image: *Image) void {
        image.asked = false;
        image.refuse();
    }

    /// No answer under this id is waited for any more.
    fn unanswered(image: *Image) void {
        image.asked = false;
        image.owed = 0;
    }

    /// The terminal refused it, or sending it failed.
    fn refuse(image: *Image) void {
        // Refused already.
        if (image.status.isTerminal()) return;
        _ = image.status.step(.refused) catch aegis.assert.never("loading and ready both take `refused`");
    }
};

/// A picture on the screen.
pub const Layer = struct {
    /// Which image, by its id.
    image: ImageId,
    /// Which placement of it. Two layers of the same image need two of
    /// these; re-declaring the same pair moves the picture rather than
    /// making a second one.
    placement: PlacementId = .fromRaw(1),
    /// Where on the grid, in cells. By the kitty protocol a zero width and
    /// height draws the image at its own size from the top-left cell. Sixel
    /// and iTerm2 pictures are fitted to the rectangle, and one of no columns
    /// or no rows draws nothing.
    rect: Rect,
    /// The part of the image to show, in pixels. All zero shows all of it.
    source: morse.graphics.Rect = .{},
    /// How far into the first cell the image starts, in pixels.
    x_offset: Pixels = .fromRaw(0),
    /// The same vertically.
    y_offset: Pixels = .fromRaw(0),
    /// Whether the picture goes under the text or over it.
    under: bool = true,
    /// Where in the stack, compared lexicographically so a nested layer
    /// never escapes its parent's place in it.
    order: Order = .{},

    /// Where a layer sits in the stack.
    ///
    /// A tuple rather than one number, compared left to right, so a program
    /// with a tree of panels can give each level its own key and a child can
    /// never be sorted out from under its parent. The terminal takes one
    /// integer, and the sorted position is what becomes it.
    pub const Order = struct {
        /// The outermost key: which named layer this belongs to.
        layer: i32 = 0,
        /// Within it, the depth.
        z: i32 = 0,
        /// Within that, the order among siblings.
        sibling: i32 = 0,

        /// Whether `a` is painted before `b`.
        pub fn before(a: Layer.Order, b: Layer.Order) bool {
            if (a.layer != b.layer) return a.layer < b.layer;
            if (a.z != b.z) return a.z < b.z;
            return a.sibling < b.sibling;
        }
    };

    /// Whether two layers name the same placement of the same image.
    pub fn sameAs(a: Layer, b: Layer) bool {
        return a.image == b.image and a.placement == b.placement;
    }

    /// Whether the terminal would draw the two the same way.
    pub fn eql(a: Layer, b: Layer) bool {
        return a.sameAs(b) and
            std.meta.eql(a.rect, b.rect) and
            std.meta.eql(a.source, b.source) and
            a.x_offset == b.x_offset and
            a.y_offset == b.y_offset and
            a.under == b.under and
            std.meta.eql(a.order, b.order);
    }
};

/// Pictures through shared memory: the pixels are put where the terminal
/// reads them and only a name goes through its input, with no compression
/// and no base64 — on the same machine, the difference between a picture
/// that costs a frame and one that costs a copy. The terminal that takes
/// them is found by trying: the first picture asks for an answer, and an
/// error or a grace period with no answer turns the medium off for good,
/// that picture refused so the caller sends it again, in the escape code.
/// Kept only by `Layers`: its fields are internal.
pub const SharedMemory = struct {
    state: enum { trying, yes, no } = .trying,
    generation: shm.Namespace,
};

/// A shared memory object a picture was sent through, kept only by `Layers`:
/// its fields are internal. This is the owner, not the image snapshot or the
/// current policy. Once created it carries everything cleanup needs, even
/// after reconfiguration: its name, and on Windows the handle that keeps the
/// mapping until the terminal has read it (`shm.release`).
pub const SharedObject = struct {
    id: ImageId,
    name: shm.Name,
    generation: shm.Namespace,
    held: shm.Held,
    /// How many answers for the same id come before this object's own.
    owed: u32 = 0,

    /// An object and its memory, mapped for the picture to be written in.
    pub const Created = struct { object: SharedObject, mapping: shm.Mapping };

    fn create(policy: SharedMemory, id: ImageId, len: usize) shm.PutError!Created {
        const name = shm.nextName();
        const mapping = try shm.create(name, len);
        return .{ .object = .{ .id = id, .name = name, .generation = policy.generation, .held = mapping.held }, .mapping = mapping };
    }

    fn deinit(object: SharedObject) void {
        shm.release(object.name, object.held);
    }
};

/// A picture being written where it is sent from (`Layers.prepare`), kept
/// only by `Layers`: its fields are internal.
pub const Prepared = struct {
    id: ImageId,
    how: Transmit,
    len: usize,
    /// The object it is written into, or null when it is written into
    /// `Layers.staged` and goes in the escape code.
    shared: ?SharedObject.Created,
};

/// How an image is sent.
pub const Transmit = struct {
    /// The shape of the bytes: RGBA, RGB or PNG.
    format: morse.graphics.Format = .rgba,
    /// How wide, in pixels. Required for RGBA and RGB.
    width: Pixels = .fromRaw(0),
    /// How tall, in pixels.
    height: Pixels = .fromRaw(0),
    /// Deflate the pixels before they go, and send them compressed when that
    /// made them smaller. A dark, sparse picture deflates to a few per cent
    /// of its size; a PNG is compressed already and is sent as it is.
    compress: bool = true,
    /// Ask the terminal to say when it has the image, so `ready` can wait
    /// for the word rather than assume it. Off, the image is sent quietly
    /// and is ready at once.
    answer: bool = false,
    /// The caller's clock, for `ready`'s grace period.
    now: std.Io.Timestamp = .zero,
};

/// Rotating image ids in an inclusive range, shared by any number of
/// replacements. Skips zero, the probe id and every image still held by
/// `Layers`, including those awaiting retirement and the one prepared.
pub const ImageIds = struct {
    /// Private: the lowest id handed out.
    first: ImageId,
    /// Private: the highest id handed out.
    last: ImageId,
    /// Private: the probe's id, never handed out.
    graphics_id: ImageId,
    /// Private: where the search for a free id starts.
    next: ImageId,

    /// What `init` refuses: a range that is empty, starts at zero, or is
    /// only the graphics id.
    pub const InitError = error{InvalidIdRange};

    /// Ids from `first` to `last`, never handing out `graphics_id`.
    pub fn init(first: ImageId, last: ImageId, graphics_id: morse.graphics.QueryImageId) InitError!ImageIds {
        const probe: ImageId = .fromRaw(graphics_id.raw());
        if (first.eql(.fromRaw(0)) or first.compare(last) == .gt or (first.eql(last) and first.eql(probe))) return error.InvalidIdRange;
        return .{ .first = first, .last = last, .graphics_id = probe, .next = first };
    }

    /// What `acquire` fails with: every id in the range is taken.
    pub const AcquireError = error{NoImageId};

    /// A free id, or `NoImageId` while the range is wholly occupied.
    pub fn acquire(ids: *ImageIds, layers: *const Layers) AcquireError!ImageId {
        const start = ids.next;
        while (true) {
            const id = ids.next;
            ids.next = if (id.eql(ids.last)) ids.first else id.successor() catch aegis.assert.never("an id below `last` has a successor, and `last` is itself an id");
            if (!id.eql(ids.graphics_id) and !layers.holds(id)) return id;
            if (ids.next.eql(start)) return error.NoImageId;
        }
    }
};

/// One replaceable picture, independent of its position, stack or content.
/// Send to an unused id, keep the current picture while the new one lands,
/// then declare the new one and retire the old through `commitFrame`.
/// One transmit may be in flight. The caller owns the value, its id range,
/// grace period and any decision about when to produce another picture.
pub const Replacement = struct {
    /// Private: the picture shown, once it is ready.
    own_current: ?ImageId = null,
    /// Private: the picture sent and not yet settled.
    own_pending: ?ImageId = null,
    /// Private: whether a refusal or a failed write asks for a new picture.
    dirty: bool = false,

    /// The usable picture id, by value; retire it through this owner.
    pub fn current(p: *const Replacement) ?ImageId {
        return p.own_current;
    }

    /// The picture still awaiting settlement, by value.
    pub fn pending(p: *const Replacement) ?ImageId {
        return p.own_pending;
    }

    pub const Error = Writer.Error || Allocator.Error || error{ Busy, NoImageId, PayloadTooLarge };

    /// A picture sent: its id, and how many bytes went through the
    /// terminal's input (`Layers.transmit`'s count).
    pub const Sent = struct { id: ImageId, bytes: usize };

    /// Whether another picture can be sent. Call `settle` or `declare` to settle a
    /// ready or refused pending picture before sending the next one.
    pub fn canSend(p: *const Replacement) bool {
        return p.own_pending == null;
    }

    /// Sends one new picture, returning its id and payload byte count.
    /// On a partial write the recorded image is retired at the next commit
    /// and `takeDirty` asks the owner to produce it again.
    pub fn send(p: *Replacement, layers: *Layers, w: *Writer, ids: *ImageIds, pixels: []const u8, how: Transmit) Error!Sent {
        const gpa = layers.gpa;
        if (!p.canSend()) return error.Busy;
        const id = try ids.acquire(layers);
        // Reserve cleanup before any command can reach the terminal.
        try layers.retired.ensureUnusedCapacity(gpa, 1);
        const bytes = layers.transmit(w, id, pixels, how) catch |err| {
            if (layers.image(id) != null) layers.retired.appendAssumeCapacity(id);
            p.dirty = true;
            return err;
        };
        p.own_pending = id;
        return .{ .id = id, .bytes = bytes };
    }

    /// What `prepare` fails with: `Layers.prepare`'s refusals, a picture
    /// still in flight (`Busy`), or no free id.
    pub const PrepareError = Layers.PrepareError || ImageIds.AcquireError;

    /// `send` without the copy: an unused id, and room for `len` bytes of
    /// the new picture where it is sent from, for the caller to write
    /// (`Layers.prepare`). `sendPrepared` sends it; `Layers.discardPrepared`
    /// takes it back unsent.
    pub fn prepare(p: *Replacement, layers: *Layers, ids: *ImageIds, len: usize, how: Transmit) PrepareError![]u8 {
        if (!p.canSend()) return error.Busy;
        const id = try ids.acquire(layers);
        return layers.prepare(id, len, how);
    }

    /// Sends the picture `prepare` gave out, as `send` sends one. A failure
    /// leaves nothing prepared and `takeDirty` asking for the picture again,
    /// but for `Busy`: with one sent since and still in flight, this one
    /// stays prepared until that is settled. Asserts a picture is prepared.
    pub fn sendPrepared(p: *Replacement, layers: *Layers, w: *Writer) Error!Sent {
        // unreachable: a picture is prepared, as asserted above
        const id = (layers.prepared orelse unreachable).id;
        if (!p.canSend()) return error.Busy;
        // Reserve cleanup before any command can reach the terminal.
        layers.retired.ensureUnusedCapacity(layers.gpa, 1) catch |err| {
            layers.discardPrepared();
            p.dirty = true;
            return err;
        };
        const bytes = layers.transmitPrepared(w) catch |err| {
            if (layers.image(id) != null) layers.retired.appendAssumeCapacity(id);
            p.dirty = true;
            return err;
        };
        p.own_pending = id;
        return .{ .id = id, .bytes = bytes };
    }

    /// Fold acknowledgements and grace into ownership without declaring a
    /// placement. Returns true while a pending image still needs a reply.
    /// Refusals retain a usable current picture and set takeDirty.
    /// On allocation failure, current and pending ownership stay unchanged.
    pub fn settle(p: *Replacement, layers: *Layers, now: std.Io.Timestamp, grace: std.Io.Duration) Allocator.Error!bool {
        // Reserve every retirement before changing either ownership slot.
        const current_failed = if (p.own_current) |id| if (layers.image(id)) |img| img.state() == .failed else true else false;
        const reserve: usize = if (p.own_pending != null) 1 + @as(usize, @intFromBool(p.own_current != null)) else @intFromBool(current_failed);
        try layers.retired.ensureUnusedCapacity(layers.gpa, reserve);
        if (p.own_pending) |id| {
            const ready = layers.ready(id, now, grace);
            const failed = if (layers.image(id)) |img| img.state() == .failed else true;
            if (failed) {
                try layers.retire(id);
                p.own_pending = null;
                p.dirty = true;
            } else if (ready) {
                if (p.own_current) |old| try layers.retire(old);
                p.own_current = id;
                p.own_pending = null;
            }
        }
        if (p.own_current) |id| {
            const failed = if (layers.image(id)) |img| img.state() == .failed else true;
            if (failed) {
                try layers.retire(id);
                p.own_current = null;
                p.dirty = true;
            }
        }
        return p.own_pending != null;
    }

    /// Settle and declare at want, overriding its image id. Returns true
    /// while a pending image needs another frame. A null want leaves
    /// ownership unsettled and makes no declaration; use settle explicitly
    /// to advance hidden pictures.
    pub fn declare(p: *Replacement, layers: *Layers, want: ?Layer, now: std.Io.Timestamp, grace: std.Io.Duration) Allocator.Error!bool {
        var at = want orelse return p.own_pending != null;
        // A declaration must be able to commit after ownership changes.
        try layers.declared.ensureUnusedCapacity(layers.gpa, 1);
        const waiting = try p.settle(layers, now, grace);
        if (p.own_current) |id| {
            at.image = id;
            try layers.declare(at);
        }
        return waiting;
    }

    /// Whether a refusal or write failure asked for another picture since
    /// last checked. Call `settle` or `declare` after `Layers.ack` to fold refusals in.
    pub fn takeDirty(p: *Replacement) bool {
        defer p.dirty = false;
        return p.dirty;
    }

    /// Retires everything this value owns at the next committed frame.
    pub fn retire(p: *Replacement, layers: *Layers) Allocator.Error!void {
        const gpa = layers.gpa;
        try layers.retired.ensureUnusedCapacity(gpa, 2);
        if (p.own_current) |id| {
            try layers.retire(id);
            layers.undeclareImage(id);
        }
        if (p.own_pending) |id| {
            try layers.retire(id);
            layers.undeclareImage(id);
        }
        p.* = .{};
    }
};

/// The protocol's S field must fit before any OS object is created.
fn sharedSize(len: usize) error{PayloadTooLarge}!u32 {
    return aegis.int.cast(u32, len) catch error.PayloadTooLarge;
}

/// The z the terminal is given for a layer under the text.
///
/// Below zero is under the text; the sorted position is added, so the
/// stacking order the `Order` tuples give survives into the one integer the
/// protocol takes.
const under_base: i32 = -1_000_000;

const InlineImage = struct {
    id: ImageId,
    data: []u8,
    palette: []morse.Rgb = &.{},
    sixel: ?morse.Sixel = null,
    part_bytes: usize = 0,

    fn deinit(image: InlineImage, gpa: Allocator) void {
        gpa.free(image.data);
        gpa.free(image.palette);
    }
};

/// How many answers the terminal owes for the images deleted under an id.
const Departed = struct { id: ImageId, owed: u32 };

/// The images this program has sent, and what this frame shows of them.
pub const Layers = struct {
    /// Private: the allocator `init` was given, for every list here.
    gpa: Allocator,

    // Fields documented Private: are implementation storage; use metadata accessors.
    /// Private: the images the terminal holds for this program, one per id. Sending
    /// to an id replaces its entry and freeing one removes it, so the list
    /// is as long as the pictures that are alive.
    own_images: std.ArrayList(Image) = .empty,
    /// Private: the answers still to come for ids that name no image any
    /// more, one entry an id. The next image under one starts with their
    /// count. There is room here for every image alive, so deleting one
    /// takes no memory.
    departed: std.ArrayList(Departed) = .empty,
    /// Private: what this frame has declared, in declaration order.
    declared: std.ArrayList(Layer) = .empty,
    /// Private: what the terminal is showing, after the last `emit`.
    shown: std.ArrayList(Layer) = .empty,
    /// Private: images freed only after a complete frame stopped declaring them.
    retired: std.ArrayList(ImageId) = .empty,
    /// Private: whether this terminal answers a transmit: unknown until the first
    /// answer (true), or until a grace period runs out with no answer ever
    /// (false), after which direct transmissions are not waited for.
    answers: ?bool = null,
    /// Private: how many images were taken as ready because the grace period ran
    /// out rather than because the terminal said so.
    fallbacks: u32 = 0,
    /// Private: warp's compressor, made the first time a picture is compressed and
    /// kept for the next.
    compressor: ?warp.Compressor = null,
    /// Private: where a picture is deflated to, kept and reused for the next, so
    /// sending pictures frame after frame allocates nothing once the buffer
    /// has grown to the largest of them.
    deflated: std.ArrayList(u8) = .empty,
    /// Private: whether the next `emit` places every declared layer, whatever `shown`
    /// says, because the terminal may have moved or dropped any of them.
    replace_all: bool = false,
    /// Private: pictures through shared memory, where the program allows it (the
    /// terminal is on this machine, or may be): null sends every picture
    /// in the escape code.
    shared_memory: ?SharedMemory = null,
    /// Private: the shared memory objects still to release, one per picture sent that way.
    shared_objects: std.ArrayList(SharedObject) = .empty,
    /// Private: the picture `prepare` gave out to be written, until it is
    /// sent or taken back.
    prepared: ?Prepared = null,
    /// Private: where a prepared picture that goes in the escape code is
    /// written, kept and reused for the next.
    staged: std.ArrayList(u8) = .empty,
    /// Private: the sixel and iTerm2 pictures kept to draw again.
    own_inline: std.ArrayList(InlineImage) = .empty,
    /// Private: where the part of a sixel picture shown is put together, as
    /// long as the pixels of the largest stored and reused for each.
    cropped: std.ArrayList(u8) = .empty,
    /// Private: the grid and cell size inline pictures are clipped to.
    size: Winsize = .{},
    /// Private: whether an inline picture changed since the last frame.
    inline_dirty: bool = false,
    /// Private: whether the terminal leaves the cursor right of a sixel, so the bottom row can take one.
    sixel_cursor_right: bool = false,
    /// Private: the picture protocol the last frame was emitted under.
    protocol: ?Caps.Pictures = null,
    /// Private: the grid the renderer draws, outside which no picture is
    /// placed; null for a caller of `emit` that never named one.
    grid: ?geom.Size = null,
    /// Private: whether the grid's first row is the terminal's saved cursor
    /// and not its first row, which is where an inline screen stands.
    from_origin: bool = false,
    /// Private: whether `clear` moved the cursor and reset the style since
    /// the last frame, which the renderer then reckons with.
    pen_moved: bool = false,
    /// Private: whether the terminal may have got a part of a command that
    /// failed, which the next command or frame ends first (`endCut`).
    cut: bool = false,

    /// Geometry for inline pictures, including the probe's cell size.
    /// Renderer supplies the grid bounds; unknown pixel sizes suppress sixels.
    pub fn configureSize(l: *Layers, size: Winsize) void {
        if (!std.meta.eql(l.size, size)) l.repaint();
        l.size = size;
    }

    /// What `storeSixel` fails with: memory, or pixels that do not fit
    /// their size or name no palette entry.
    pub const StoreSixelError = Allocator.Error || error{InvalidImage};

    /// Retains a copy of pixels and palette for a sixel picture. No bytes
    /// are written until the frame places it. Indexed pixels must name a
    /// palette entry (or the transparent index). Invalid input is rejected
    /// before changing the image. The palette is the caller's, as in morse.
    pub fn storeSixel(l: *Layers, id: ImageId, image_data: morse.Sixel) StoreSixelError!void {
        const pixel_count = aegis.int.Checked(usize).init(image_data.width).mul(image_data.height) catch return error.InvalidImage;
        const channels: usize = if (image_data.pixels == .rgba) 4 else 1;
        const len = pixel_count.mul(channels) catch return error.InvalidImage;
        const pixels = switch (image_data.pixels) {
            .indexed => |v| v,
            .rgba => |v| v,
        };
        if (pixel_count.eql(.init(0)) or !len.eql(.init(pixels.len)) or image_data.palette.len == 0 or image_data.palette.len > morse.sixel_palette_max) return error.InvalidImage;
        if (image_data.pixels == .indexed) for (pixels) |index| {
            if (index >= image_data.palette.len and index != image_data.transparent) return error.InvalidImage;
        };
        var held: InlineImage = .{ .id = id, .data = try l.gpa.dupe(u8, pixels) };
        errdefer held.deinit(l.gpa);
        held.palette = try l.gpa.dupe(morse.Rgb, image_data.palette);
        var copied = image_data;
        copied.pixels = if (channels == 4) .{ .rgba = held.data } else .{ .indexed = held.data };
        copied.palette = held.palette;
        held.sixel = copied;
        // Before the image is replaced, so a frame has the room and never
        // fails for it.
        try l.cropped.ensureTotalCapacityPrecise(l.gpa, pixels.len);
        try l.storeInline(held, .{ .id = id, .width = .fromRaw(copied.width), .height = .fromRaw(copied.height), .protocol = .sixel });
    }

    /// Retains an already encoded image file (PNG, JPEG, etc.) for iTerm2.
    /// Zero part_bytes uses File; otherwise morse's multipart writer is used.
    /// Files are fitted to the placement's cell rectangle without preserving
    /// aspect ratio. Source cropping belongs to the caller's image decoder.
    pub fn storeIterm(l: *Layers, id: ImageId, file: []const u8, part_bytes: usize) Allocator.Error!void {
        const held: InlineImage = .{ .id = id, .data = try l.gpa.dupe(u8, file), .part_bytes = part_bytes };
        errdefer held.deinit(l.gpa);
        try l.storeInline(held, .{ .id = id, .protocol = .iterm });
    }

    fn storeInline(l: *Layers, held: InlineImage, metadata: Image) Allocator.Error!void {
        try l.own_inline.ensureUnusedCapacity(l.gpa, 1);
        try l.record(metadata);
        l.forgetShown(held.id);
        l.own_inline.appendAssumeCapacity(held);
        l.inline_dirty = true;
    }

    /// Whether an inline picture changed since the last accepted frame, or
    /// the order they are painted in did.
    /// The diff renderer erases the old footprint before drawing again.
    pub fn inlineChanged(l: *const Layers) bool {
        if (l.inline_dirty or l.replace_all or l.shown.items.len != l.declared.items.len) return true;
        for (l.declared.items, 0..) |now, i| {
            if (!now.eql(l.shown.items[paintedAt(l.declared.items, i)])) return true;
        }
        return false;
    }

    /// Captures the allocator for every image, placement and scratch buffer.
    pub fn init(gpa: Allocator) Layers {
        return .{ .gpa = gpa };
    }

    /// Borrowed metadata; expires when images change or Layers is destroyed.
    pub fn images(l: *const Layers) []const Image {
        return l.own_images.items;
    }
    /// This frame's declarations, borrowed until a declaration or frame commit.
    pub fn declarations(l: *const Layers) []const Layer {
        return l.declared.items;
    }
    /// The placements last committed, borrowed until the next frame or clear.
    pub fn placements(l: *const Layers) []const Layer {
        return l.shown.items;
    }
    /// Whether a frame must process pictures or retirements.
    pub fn hasFrameWork(l: *const Layers) bool {
        return l.declared.items.len != 0 or l.shown.items.len != 0 or l.retired.items.len != 0;
    }
    /// The terminal's learned direct-transmission answer policy.
    pub fn answerPolicy(l: *const Layers) ?bool {
        return l.answers;
    }
    /// Images accepted after their answer grace period.
    pub fn fallbackCount(l: *const Layers) u32 {
        return l.fallbacks;
    }

    /// Allows shared memory, or disables it. A build that cannot put a
    /// picture there (`supported` in `layer/shm.zig`: Android, a BSD or
    /// macOS without libc) never offers the medium, and its pictures
    /// go in the escape code. This changes future
    /// transmissions; live objects are still released when they are done
    /// with. Allowing it again while allowed keeps the terminal's learned
    /// answer; disable and allow again to retry a refused medium. Nothing
    /// is kept but the choice: an object is memory, put and released
    /// without a `std.Io`.
    pub fn configureSharedMemory(l: *Layers, allowed: bool) void {
        if (!allowed or !shm.supported) {
            l.shared_memory = null;
            return;
        }
        if (l.shared_memory == null) l.shared_memory = .{ .generation = shm.nextNamespace() };
    }

    /// Gives the lists and the window back, and releases any picture still
    /// in shared memory, a prepared one too.
    pub fn deinit(l: *Layers) void {
        const gpa = l.gpa;
        l.discardPrepared();
        l.staged.deinit(gpa);
        for (l.shared_objects.items) |object| object.deinit();
        l.shared_objects.deinit(gpa);
        for (l.own_inline.items) |held| held.deinit(gpa);
        l.own_inline.deinit(gpa);
        l.cropped.deinit(gpa);
        l.own_images.deinit(gpa);
        l.departed.deinit(gpa);
        l.declared.deinit(gpa);
        l.shown.deinit(gpa);
        l.retired.deinit(gpa);
        if (l.compressor) |*compressor| compressor.deinit();
        l.deflated.deinit(gpa);
        l.* = undefined;
    }

    /// What the program knows about an image, or null.
    pub fn image(l: *const Layers, id: ImageId) ?Image {
        return (l.find(id) orelse return null).*;
    }

    /// Whether `id` is taken: an image, or the picture being prepared.
    fn holds(l: *const Layers, id: ImageId) bool {
        if (l.prepared) |p| if (p.id == id) return true;
        return l.image(id) != null;
    }

    fn find(l: *const Layers, id: ImageId) ?*Image {
        for (l.own_images.items) |*held| {
            if (held.id == id) return held;
        }
        return null;
    }

    /// What `transmit` fails with: the writer, memory, or a shared-memory
    /// payload past the protocol's u32 size.
    pub const TransmitError = Writer.Error || Allocator.Error || error{PayloadTooLarge};

    /// Sends an image under `id`: through shared memory where that is
    /// allowed and the terminal takes it (`configureSharedMemory`), else chunked
    /// in the escape code, deflated when that helps; quiet unless an
    /// answer was asked for. Returns how many bytes went through the
    /// terminal's input: the name, or the pixels after compression and
    /// before base64.
    ///
    /// Sending to an id the terminal is showing replaces the pixels, and the
    /// terminal drops that image's placements while they land; the next
    /// frame places them again. A picture replaced without a gap goes to a
    /// second id instead, and the layer is declared with that one once
    /// `ready` says so: the old placement is deleted after the new one is
    /// made.
    ///
    /// A shared-memory payload beyond the protocol's u32 size returns
    /// `PayloadTooLarge` before allocating or creating an object.
    /// Written to `w` directly and not through a frame, so the caller sends
    /// before it draws. A failed write retains a refused, freeable image;
    /// it cannot become ready through grace. Send it again to retry. A `w`
    /// that collects in memory, an `Io.Writer.Allocating` such as
    /// `Terminal.writer`, then holds what it held before the call; after any
    /// other, the next command or frame first ends the one that was cut.
    pub fn transmit(
        l: *Layers,
        w: *Writer,
        id: ImageId,
        pixels: []const u8,
        how: Transmit,
    ) TransmitError!usize {
        if (shm.supported) if (l.shared_memory) |*sm| if (sm.state != .no and how.format != .png and !l.onTrial(id)) {
            if (try l.transmitShared(w, sm, id, pixels, how)) |n| return n;
        };
        return l.transmitEscape(w, id, pixels, how);
    }

    /// What `prepare` fails with: memory, a picture prepared and not yet
    /// sent (`Busy`), or a shared-memory payload past the protocol's u32
    /// size.
    pub const PrepareError = Allocator.Error || error{ Busy, PayloadTooLarge };

    /// Room for `len` bytes of a picture to be sent under `id`, where it is
    /// sent from, for the caller to write: `transmit` without the copy.
    /// Through shared memory (`configureSharedMemory`) the bytes are the
    /// object's, mapped, so a picture written there — a GPU's download, say
    /// — reaches the terminal with no copy of this program's; in the escape
    /// code they are a buffer kept here and reused for the next.
    ///
    /// The bytes are the caller's until `transmitPrepared` sends them or
    /// `discardPrepared` takes them back. One picture is prepared at a
    /// time. Nothing is written to the terminal and no image is recorded
    /// until it is sent.
    pub fn prepare(l: *Layers, id: ImageId, len: usize, how: Transmit) PrepareError![]u8 {
        if (l.prepared != null) return error.Busy;
        if (shm.supported) if (l.shared_memory) |*sm| if (sm.state != .no and how.format != .png and !l.onTrial(id)) {
            _ = try sharedSize(len);
            try l.reserveShared(id);
            if (SharedObject.create(sm.*, id, len)) |created| {
                l.prepared = .{ .id = id, .how = how, .len = len, .shared = created };
                return created.mapping.bytes();
            } else |_| sm.state = .no;
        };
        try l.staged.resize(l.gpa, len);
        l.prepared = .{ .id = id, .how = how, .len = len, .shared = null };
        return l.staged.items;
    }

    /// Sends the picture `prepare` gave out, as `transmit` sends one, and
    /// returns the same count. A picture written into shared memory goes
    /// as its name unless the medium was turned off or refused since it was
    /// prepared; then its bytes go in the escape code from where they were
    /// written, and the object is released. Either way nothing is prepared
    /// after. Asserts a picture is prepared.
    pub fn transmitPrepared(l: *Layers, w: *Writer) TransmitError!usize {
        // unreachable: a picture is prepared, as asserted above
        const p = l.prepared orelse unreachable;
        l.prepared = null;
        const created = p.shared orelse return l.transmitEscape(w, p.id, l.staged.items[0..p.len], p.how);
        if (l.policyFor(created.object)) |sm| if (sm.state != .no and !l.onTrial(p.id)) {
            created.mapping.unmap();
            const size = sharedSize(p.len) catch aegis.assert.never("`prepare` checked the size before making the object");
            return l.sendShared(w, sm, created.object, size, p.how);
        };
        defer created.object.deinit();
        defer created.mapping.unmap();
        return l.transmitEscape(w, p.id, created.mapping.bytes(), p.how);
    }

    /// Takes back the picture `prepare` gave out, unsent, and releases its
    /// object. Nothing reached the terminal. Without one prepared, nothing.
    pub fn discardPrepared(l: *Layers) void {
        const p = l.prepared orelse return;
        l.prepared = null;
        const created = p.shared orelse return;
        created.mapping.unmap();
        created.object.deinit();
    }

    /// The picture chunked in the escape code, deflated when that helps.
    fn transmitEscape(l: *Layers, w: *Writer, id: ImageId, pixels: []const u8, how: Transmit) TransmitError!usize {
        const gpa = l.gpa;
        var payload = pixels;
        var compressed = false;
        if (how.compress and how.format != .png and pixels.len > 64) {
            if (l.compressor == null) l.compressor = try .init(gpa, .{ .level = 1 });
            const frame: warp.Compressor.Frame = .{ .container = .zlib };
            try l.deflated.resize(gpa, warp.Compressor.bound(pixels.len, frame));
            const n = l.compressor.?.compress(pixels, l.deflated.items, frame) catch aegis.assert.never("the output is as long as the longest stream `compress` writes");
            if (n < pixels.len) {
                payload = l.deflated.items[0..n];
                compressed = true;
            }
        }

        // Record first: a write that fails part way has still told the
        // terminal something, and the record is what makes it freeable.
        try l.record(.{
            .id = id,
            .width = how.width,
            .height = how.height,
            .status = Image.sending(how.answer),
            .asked = how.answer,
            .sent = how.now,
        });

        const before = marked(w);
        errdefer l.undelivered(w, id, before);
        try l.endCut(w);
        try morse.graphics.transmit(w, .{
            .image = .{ .id = id },
            .format = how.format,
            .width = how.width,
            .height = how.height,
            .compressed = compressed,
            .quiet = if (how.answer) .answers else .silent,
        }, payload);
        l.forgetShown(id);
        return payload.len;
    }

    /// The command that sends `id` failed; it began at `before`. The image is
    /// refused. A placement the terminal has under the id may stand or may be
    /// gone, so its record is kept: the next frame places it again, or
    /// deletes it when it is no longer declared.
    fn undelivered(l: *Layers, w: *Writer, id: ImageId, before: ?usize) void {
        l.find(id).?.undelivered();
        l.unwritten(w, before);
        for (l.shown.items) |layer| {
            if (layer.image == id) l.replace_all = true;
        }
    }

    /// The record of an image sent, replacing the one under its id. The
    /// terminal takes that image's placements down as it lands, and their
    /// records go once the command is written (`forgetShown`).
    fn record(l: *Layers, rec: Image) Allocator.Error!void {
        try l.reserveImage(rec.id);
        l.recordReserved(rec);
    }

    /// Room for an image's record, and for what the terminal owes it when
    /// it is deleted, so `recordReserved` and `deleteImage` allocate nothing.
    fn reserveImage(l: *Layers, id: ImageId) Allocator.Error!void {
        if (l.find(id) != null) return;
        try l.own_images.ensureUnusedCapacity(l.gpa, 1);
        try l.departed.ensureUnusedCapacity(l.gpa, l.own_images.items.len + 1);
    }

    fn recordReserved(l: *Layers, rec: Image) void {
        if (l.find(rec.id)) |held| {
            const owed = held.owed + @intFromBool(held.asked);
            // An object the terminal is still being tried with stays until
            // its answer, which then says whether the terminal could read it.
            if (l.onTrial(rec.id)) l.releaseInline(rec.id) else l.release(held);
            held.* = rec;
            held.owed = owed;
        } else {
            var first = rec;
            first.owed = l.takeDeparted(rec.id);
            l.own_images.appendAssumeCapacity(first);
        }
    }

    /// The picture put in shared memory and its name sent, or null when it
    /// could not be put there (the medium is then off, and the caller's
    /// picture goes in the escape code). While the medium is on trial the
    /// terminal is asked to answer, whatever the caller asked.
    fn transmitShared(l: *Layers, w: *Writer, sm: *SharedMemory, id: ImageId, pixels: []const u8, how: Transmit) TransmitError!?usize {
        const size = try sharedSize(pixels.len);
        // Reserve before the OS object exists. Once it does, the image
        // record can take its name without any further allocation.
        try l.reserveShared(id);
        const created = SharedObject.create(sm.*, id, pixels.len) catch {
            sm.state = .no;
            return null;
        };
        @memcpy(created.mapping.bytes(), pixels);
        created.mapping.unmap();
        return try l.sendShared(w, sm, created.object, size, how);
    }

    /// Room for an image's record and its object's, so `sendShared` takes
    /// them without allocating.
    fn reserveShared(l: *Layers, id: ImageId) Allocator.Error!void {
        try l.reserveImage(id);
        if (l.sharedObject(id) == null) try l.shared_objects.ensureUnusedCapacity(l.gpa, 1);
    }

    /// The name of an object holding the picture, sent, and the object
    /// recorded as the image's to release. Owns `object` from the call: a
    /// reservation that fails releases it.
    fn sendShared(l: *Layers, w: *Writer, sm: *SharedMemory, object: SharedObject, size: u32, how: Transmit) TransmitError!usize {
        const id = object.id;
        l.reserveShared(id) catch |err| {
            object.deinit();
            return err;
        };
        const trying = sm.state == .trying;
        l.recordReserved(.{
            .id = id,
            .width = how.width,
            .height = how.height,
            .status = Image.sending(how.answer or trying),
            .asked = how.answer or trying,
            .sent = how.now,
            .shm = object.name,
        });
        var recorded = object;
        recorded.owed = l.find(id).?.owed;
        l.shared_objects.appendAssumeCapacity(recorded);
        const before = marked(w);
        errdefer l.undelivered(w, id, before);
        try l.endCut(w);
        try morse.graphics.transmit(w, .{
            .image = .{ .id = id },
            .format = how.format,
            .medium = .shared_memory,
            .width = how.width,
            .height = how.height,
            .size = .fromRaw(size),
            .quiet = if (how.answer or trying) .answers else .silent,
        }, object.name.slice());
        l.forgetShown(id);
        return object.name.len;
    }

    /// An image's shared memory object, until it is released: on POSIX the
    /// terminal unlinks what it reads, and what it could not read is this
    /// program's to take away; on Windows the program closes its handle
    /// once the terminal has answered, or when the image is replaced or
    /// deleted, and the mapping goes with the terminal's own.
    fn sharedObject(l: *const Layers, id: ImageId) ?SharedObject {
        for (l.shared_objects.items) |object| {
            if (object.id == id) return object;
        }
        return null;
    }

    /// Whether the terminal has yet to answer for an object under `id`, the
    /// answer that settles the medium. Another picture under that id goes in
    /// the escape code until it comes.
    fn onTrial(l: *Layers, id: ImageId) bool {
        const held = l.find(id) orelse return false;
        if (!held.asked and held.owed == 0) return false;
        const policy = l.policyFor(l.sharedObject(id) orelse return false) orelse return false;
        return policy.state == .trying;
    }

    fn release(l: *Layers, held: *Image) void {
        l.releaseInline(held.id);
        l.releaseShared(held);
    }

    fn releaseInline(l: *Layers, id: ImageId) void {
        for (l.own_inline.items, 0..) |inline_image, i| {
            if (inline_image.id != id) continue;
            l.own_inline.swapRemove(i).deinit(l.gpa);
            l.inline_dirty = true;
            return;
        }
    }

    fn releaseShared(l: *Layers, held: *Image) void {
        held.shm = null;
        for (l.shared_objects.items, 0..) |object, i| {
            if (object.id != held.id) continue;
            const owned = l.shared_objects.swapRemove(i);
            owned.deinit();
            return;
        }
    }

    // A reply to an object from an earlier configuration cannot settle the
    // current medium's trial or turn that medium off.
    fn policyFor(l: *Layers, object: SharedObject) ?*SharedMemory {
        const policy = if (l.shared_memory) |*sm| sm else return null;
        return if (policy.generation.eql(object.generation)) policy else null;
    }

    /// Whether the terminal has the image, so a layer can show it.
    ///
    /// An image sent quietly is ready at once. A direct transmission asking for an answer
    /// is ready when the answer says so, or when `grace` has passed on
    /// the caller's clock since it went — and a terminal that lets the grace
    /// period run out without ever having answered is taken to be one that
    /// never answers, so later direct transmissions are not waited for.
    /// A shared-memory trial needs its own answer: silence refuses the image
    /// and releases its object. A refused image is
    /// not ready; send it again.
    pub fn ready(l: *Layers, id: ImageId, now: std.Io.Timestamp, grace: std.Io.Duration) bool {
        const held = l.find(id) orelse return false;
        switch (held.state()) {
            .ready => return true,
            .failed => return false,
            .loading => {
                // Silence permits only bytes sent through the escape code
                // to be taken on trust. Shared memory needs its own proof.
                const shared = held.shm != null;
                if (!shared and l.answers == false) {
                    held.unanswered();
                    held.has();
                    return true;
                }
                if (Reading.fromTimestamp(held.sent, .exact).saturatingDurationTo(.fromTimestamp(now, .exact)).compare(.fromIoDuration(grace, .exact)) == .lt) return false;
                // A picture in shared memory is not taken on trust: a
                // terminal that never said it read one is one that is
                // not given another, and this one is sent again.
                held.unanswered();
                if (l.sharedObject(id)) |object| {
                    l.releaseShared(held);
                    if (l.policyFor(object)) |sm| sm.state = .no;
                }
                if (shared) {
                    held.refuse();
                    return false;
                }
                held.has();
                l.fallbacks += 1;
                if (l.answers == null) {
                    l.answers = false;
                    // Nor will the ones before it be answered for.
                    l.departed.clearRetainingCapacity();
                }
                return true;
            },
        }
    }

    /// The terminal answered about an image: ready or refused. An answer
    /// about an id this program never sent — the answer to a probe, say —
    /// changes nothing, and one for a picture since replaced under its id
    /// says nothing about the picture there now, whether or not the one
    /// before was deleted first. A failed image stays refused until
    /// transmitted again.
    pub fn ack(l: *Layers, response: morse.graphics.Response) void {
        const id = response.id orelse return;
        const held = l.find(id) orelse return l.ackDeparted(id);
        l.answers = true;
        if (held.owed != 0) {
            held.owed -= 1;
        } else {
            held.asked = false;
            if (response.ok()) held.has() else held.refuse();
        }
        for (l.shared_objects.items) |*object| {
            if (object.id != id) continue;
            if (object.owed != 0) {
                object.owed -= 1;
                return;
            }
            const answered = object.*;
            l.releaseShared(held);
            if (l.policyFor(answered)) |sm| {
                if (sm.state == .trying) sm.state = if (response.ok()) .yes else .no;
                // a medium that worked and now fails (a terminal reached
                // through ssh by a later attach, say) is off from here
                if (!response.ok()) sm.state = .no;
            }
            return;
        }
    }

    /// An answer for an image deleted before it came: one fewer to come.
    fn ackDeparted(l: *Layers, id: ImageId) void {
        for (l.departed.items, 0..) |*gone, i| {
            if (gone.id != id) continue;
            l.answers = true;
            gone.owed -= 1;
            if (gone.owed == 0) _ = l.departed.swapRemove(i);
            return;
        }
    }

    /// Keeps the count of the answers to come for `held`, about to be
    /// deleted. A terminal that never answers owes none, but for shared
    /// memory, whose trial its silence for other pictures says nothing of.
    fn depart(l: *Layers, held: *const Image) void {
        const owed = held.owed + @intFromBool(held.asked);
        if (owed == 0 or (l.answers == false and held.shm == null)) return;
        l.departed.appendAssumeCapacity(.{ .id = held.id, .owed = owed });
    }

    /// The answers to come for the images deleted under `id`, which an image
    /// sent under it now counts as its own `owed`.
    fn takeDeparted(l: *Layers, id: ImageId) u32 {
        for (l.departed.items, 0..) |gone, i| {
            if (gone.id == id) return l.departed.swapRemove(i).owed;
        }
        return 0;
    }

    /// Deletes an image: its pixels and every placement of it, in the
    /// terminal and here. What a program does with a picture it is finished
    /// with, so the terminal's memory and this list stay as small as what
    /// is alive.
    pub fn deleteImage(l: *Layers, w: *Writer, id: ImageId) Writer.Error!void {
        if (l.image(id) == null or l.image(id).?.protocol == .kitty) try l.writeFree(w, id);
        var i: usize = 0;
        while (i < l.own_images.items.len) {
            if (l.own_images.items[i].id == id) {
                l.depart(&l.own_images.items[i]);
                l.release(&l.own_images.items[i]);
                _ = l.own_images.swapRemove(i);
            } else i += 1;
        }
        l.forgetShown(id);
        l.undeclareImage(id);
        var retired_i: usize = 0;
        while (retired_i < l.retired.items.len) {
            if (l.retired.items[retired_i] == id) {
                _ = l.retired.swapRemove(retired_i);
            } else retired_i += 1;
        }
    }

    /// The command that frees an image, written whole or, to memory, not at
    /// all: a frame frees one after another, and those before one that fails
    /// are gone from the list.
    fn writeFree(l: *Layers, w: *Writer, id: ImageId) Writer.Error!void {
        const before = marked(w);
        errdefer l.unwritten(w, before);
        try l.endCut(w);
        // The keys, an id of ten digits and the frame around them.
        var room: [64]u8 = undefined;
        var command: Writer = .fixed(&room);
        morse.graphics.delete(&command, .{ .target = .{ .image = .{ .id = id } }, .free = true, .quiet = .silent }) catch aegis.assert.never("the command is shorter than its room");
        try w.writeAll(command.buffered());
    }

    /// A command that began at `before` failed. In memory it is taken back
    /// whole; anywhere else a part of it may be with the terminal.
    fn unwritten(l: *Layers, w: *Writer, before: ?usize) void {
        if (before) |end| w.end = end else l.cut = true;
    }

    /// Ends the control string a command that failed may have been cut in. A
    /// terminal reads what follows an unfinished string as more of it.
    fn endCut(l: *Layers, w: *Writer) Writer.Error!void {
        if (!l.cut) return;
        try w.writeAll(internal.string_end);
        l.cut = false;
    }

    /// Frees `id` inside `commitFrame`, after placements and deletions.
    /// A still-declared image is kept until a later frame stops using it.
    pub fn retire(l: *Layers, id: ImageId) Allocator.Error!void {
        const gpa = l.gpa;
        if (std.mem.findScalar(ImageId, l.retired.items, id) != null) return;
        try l.retired.append(gpa, id);
    }

    /// Deletes every image. What a program writes on the way out.
    pub fn deleteAll(l: *Layers, w: *Writer) Writer.Error!void {
        while (l.own_images.items.len > 0) try l.deleteImage(w, l.own_images.items[l.own_images.items.len - 1].id);
        l.shown.clearRetainingCapacity();
        l.declared.clearRetainingCapacity();
    }

    /// Shows a layer this frame.
    ///
    /// Declaring the same image and placement twice in a frame keeps the
    /// second: that is how a picture is moved, and it costs one command
    /// rather than a delete and a place.
    pub fn declare(l: *Layers, layer: Layer) Allocator.Error!void {
        const gpa = l.gpa;
        for (l.declared.items) |*held| {
            if (held.sameAs(layer)) {
                held.* = layer;
                return;
            }
        }
        try l.declared.append(gpa, layer);
    }

    /// Takes a layer off the frame it would otherwise still be in.
    pub fn undeclare(l: *Layers, image_id: ImageId, placement: PlacementId) void {
        var i: usize = 0;
        while (i < l.declared.items.len) : (i += 1) {
            const held = l.declared.items[i];
            if (held.image == image_id and held.placement == placement) {
                _ = l.declared.orderedRemove(i);
                return;
            }
        }
    }

    fn undeclareImage(l: *Layers, id: ImageId) void {
        var i: usize = 0;
        while (i < l.declared.items.len) {
            if (l.declared.items[i].image == id) {
                _ = l.declared.orderedRemove(i);
            } else i += 1;
        }
    }

    /// Drops the record of an image's placements, which the terminal has
    /// taken down itself. A placement above one of them keeps the z it was
    /// given, which its place in the shorter list no longer says, so the
    /// next frame places it again.
    fn forgetShown(l: *Layers, id: ImageId) void {
        var i: usize = 0;
        while (i < l.shown.items.len) {
            if (l.shown.items[i].image == id) {
                _ = l.shown.orderedRemove(i);
                if (i < l.shown.items.len) l.replace_all = true;
            } else i += 1;
        }
    }

    /// The next `emit` places every declared layer again, as though the
    /// terminal could have moved or dropped any placement it had.
    ///
    /// Which it can: a terminal that changes size moves its rows about, and
    /// a placement is pinned to a row; one a frame at the old size scrolled
    /// goes up with the text, and one on a row the terminal gave up is
    /// gone. A frame written as a scroll (`Caps.scroll_detection`) moves the
    /// placements on its rows the same way. A placement with the same image
    /// and placement id replaces the one there without flicker, wherever it
    /// went, and brings back one that went, so placing again is right either
    /// way. A layer that is no longer declared is still deleted by name,
    /// wherever the terminal has it. `Renderer` calls this on every repaint
    /// and every scroll, so a program that resizes or scrolls need not.
    pub fn repaint(l: *Layers) void {
        l.replace_all = true;
    }

    /// The placements and the deletions, after the text pass, in one block:
    /// every placement first, then the deletions, so a picture that replaces
    /// another covers it before it goes.
    ///
    /// Writes nothing when nothing moved, so a caller may call it twice and
    /// a renderer that calls it for them costs nothing.
    pub fn emit(l: *Layers, w: *Writer, caps: Caps) Writer.Error!usize {
        const start = marked(w);
        errdefer l.unwritten(w, start);
        try l.endCut(w);
        var removed: usize = 0;
        if (l.protocol == .kitty and caps.pictures() != .kitty) {
            for (l.shown.items) |was| {
                try writeDelete(w, was);
                removed += 1;
            }
        }
        if (caps.pictures() == .cells) return removed;
        std.mem.sort(Layer, l.declared.items, {}, lessThan);
        if (caps.pictures() != .kitty) return removed + try l.emitInline(w, caps);
        var written: usize = 0;

        // Here: a placement command, which replaces whatever was at the same
        // image and placement id without flicker.
        var i: usize = 0;
        for (l.declared.items) |now| {
            if (!l.onGrid(now)) continue;
            // Its place in `shown` once the frame is committed.
            defer i += 1;
            if (l.image(now.image)) |rec| if (rec.protocol != .kitty) continue;
            if (!l.replace_all) if (findSameIndex(l.shown.items, now)) |before_i| {
                const before = l.shown.items[before_i];
                if (before.eql(now) and zOf(now, i) == zOf(before, before_i)) continue;
            };
            try l.moveTo(w, now.rect.col, now.rect.row);
            try writePlace(w, now, zOf(now, i));
            written += 1;
        }
        // Gone: name the one placement rather than everything on screen, and
        // keep the image's pixels, because the program may show it again.
        for (l.shown.items) |was| {
            if (findSameIndex(l.declared.items, was)) |now| if (l.onGrid(l.declared.items[now])) continue;
            try writeDelete(w, was);
            written += 1;
        }

        return written;
    }

    /// Commits after `emit` and the complete frame reached the caller's
    /// writer. Frees retired images after their old placements were dropped,
    /// then keeps the declarations. Returns the number of free commands.
    /// A failed free keeps its record and retirement for the next attempt.
    /// No allocation and no flush. The renderer calls this for its frames.
    pub fn commitFrame(l: *Layers, w: *Writer, caps: Caps) Writer.Error!usize {
        if (caps.pictures() == .cells) l.declared.clearRetainingCapacity();
        var freed: usize = 0;
        var i: usize = 0;
        while (i < l.retired.items.len) {
            const id = l.retired.items[i];
            var declared = false;
            for (l.declared.items) |layer| if (layer.image == id) {
                declared = true;
                break;
            };
            if (declared) {
                i += 1;
                continue;
            }
            try l.deleteImage(w, id);
            freed += 1;
        }
        // A picture outside the grid was not placed, so it is not shown.
        if (caps.pictures() == .kitty) {
            var kept: usize = 0;
            for (l.declared.items) |layer| if (l.onGrid(layer)) {
                l.declared.items[kept] = layer;
                kept += 1;
            };
            l.declared.shrinkRetainingCapacity(kept);
        }
        l.replace_all = false;
        l.inline_dirty = false;
        l.protocol = caps.pictures();
        const was_shown = l.shown;
        l.shown = l.declared;
        l.declared = was_shown;
        l.declared.clearRetainingCapacity();
        return freed;
    }

    /// Takes every placement off the screen, keeping the images. What a
    /// program writes when it leaves a view it will come back to.
    ///
    /// They go by the protocol they were placed with, whatever `caps` say of
    /// pictures by now.
    pub fn clear(l: *Layers, w: *Writer, caps: Caps) Writer.Error!void {
        const before = marked(w);
        errdefer l.unwritten(w, before);
        try l.endCut(w);
        if ((l.protocol orelse caps.pictures()) == .kitty) {
            for (l.shown.items) |was| try writeDelete(w, was);
        } else {
            l.pen_moved = true;
            try morse.resetStyle(w);
            for (l.shown.items) |was| {
                if (was.rect.col >= l.size.cells.cols) continue;
                const cols = @min(was.rect.cols, l.size.cells.cols - was.rect.col);
                if (cols == 0) continue;
                var row = was.rect.row;
                const bottom = @min(@as(u32, was.rect.row) + was.rect.rows, l.size.cells.rows);
                while (row < bottom) : (row += 1) {
                    try l.moveTo(w, was.rect.col, row);
                    if (caps.ech) try morse.eraseChars(w, cols) else try w.splatByteAll(' ', cols);
                }
            }
            l.inline_dirty = true;
        }
        l.shown.clearRetainingCapacity();
        l.declared.clearRetainingCapacity();
    }

    /// How many layers the terminal is showing. On a kitty terminal one that
    /// begins outside the grid is not among them.
    pub fn count(l: *const Layers) usize {
        return l.shown.items.len;
    }

    fn emitInline(l: *Layers, w: *Writer, caps: Caps) Writer.Error!usize {
        if (!l.inlineChanged()) return 0;
        var written: usize = 0;
        for (l.declared.items) |layer| {
            const rec = l.image(layer.image) orelse continue;
            if (rec.protocol != caps.pictures()) continue;
            if (layer.rect.col >= l.size.cells.cols or layer.rect.row >= l.size.cells.rows) continue;
            const cols = @min(layer.rect.cols, l.size.cells.cols - layer.rect.col);
            // Without cursor-right support leave one row for the sixel cursor.
            // iTerm images request doNotMoveCursor.
            const bottom = l.size.cells.rows -| @as(u16, if (caps.pictures() == .sixel and !l.sixel_cursor_right) 1 else 0);
            const rows = @min(layer.rect.rows, bottom -| layer.rect.row);
            if (cols == 0 or rows == 0) continue;
            for (l.own_inline.items) |*held| {
                if (held.id != layer.image) continue;
                if (held.sixel) |original| {
                    const cell = l.size.cellSize() orelse continue;
                    const max_width: u32 = @intFromFloat(@min(@as(f64, std.math.maxInt(u32)), @as(f64, cell.width) * cols));
                    const max_height: u32 = @intFromFloat(@min(@as(f64, std.math.maxInt(u32)), @as(f64, cell.height) * rows));
                    const x = @min(layer.source.x.raw(), original.width);
                    const y = @min(layer.source.y.raw(), original.height);
                    const width = @min(@min(original.width - x, if (layer.source.width.eql(.fromRaw(0))) original.width else layer.source.width.raw()), @min(max_width, if (caps.sixel_max_width == 0) max_width else caps.sixel_max_width));
                    const height = @min(@min(original.height - y, if (layer.source.height.eql(.fromRaw(0))) original.height else layer.source.height.raw()), @min(max_height, if (caps.sixel_max_height == 0) max_height else caps.sixel_max_height));
                    if (width == 0 or height == 0) continue;
                    const image_data = sixelPart(original, .{ .x = x, .y = y, .width = width, .height = height }, caps.sixel_registers, l.cropped.allocatedSlice());
                    try l.moveTo(w, layer.rect.col, layer.rect.row);
                    try morse.sixel(w, image_data);
                } else {
                    // iTerm2 has no source rectangle: its caller supplies a
                    // cropped file. Nonzero source/offsets are not representable.
                    if (!std.meta.eql(layer.source, morse.graphics.Rect{}) or !layer.x_offset.eql(.fromRaw(0)) or !layer.y_offset.eql(.fromRaw(0))) continue;
                    try l.moveTo(w, layer.rect.col, layer.rect.row);
                    const file: morse.ItermFile = .{ .width = .{ .cells = cols }, .height = .{ .cells = rows }, .preserve_aspect_ratio = false, .do_not_move_cursor = true };
                    if (held.part_bytes == 0) try morse.itermImage(w, file, held.data) else try morse.itermImageMultipart(w, file, held.data, held.part_bytes);
                }
                written += 1;
            }
        }
        return written;
    }

    //=====================================================================
    // The commands.
    //=====================================================================

    /// Whether a layer begins on the grid. One that does not has no cell to
    /// be placed at: the terminal would put it at the nearest edge.
    fn onGrid(l: *const Layers, layer: Layer) bool {
        const grid = l.grid orelse return true;
        return layer.rect.col < grid.cols and layer.rect.row < grid.rows;
    }

    /// Puts the cursor on a cell of the grid. An inline screen's rows have no
    /// number the program knows, so there the way goes over the saved origin,
    /// which also resets the style.
    fn moveTo(l: *const Layers, w: *Writer, col: u16, row: u16) Writer.Error!void {
        if (!l.from_origin) return morse.cursorTo(w, .{ .row = @as(u32, row) + 1, .col = @as(u32, col) + 1 });
        try morse.cursorRestore(w);
        if (row != 0) try morse.cursorDown(w, row);
        if (col != 0) try morse.cursorRight(w, col);
    }

    /// One placement, drawn from the cell the cursor is on.
    fn writePlace(w: *Writer, layer: Layer, z: i32) Writer.Error!void {
        try morse.graphics.place(w, .{
            .image = .{ .id = layer.image },
            .quiet = .silent,
            .placement = .{
                .id = layer.placement,
                .source = layer.source,
                .x_offset = layer.x_offset,
                .y_offset = layer.y_offset,
                .columns = .fromRaw(layer.rect.cols),
                .rows = .fromRaw(layer.rect.rows),
                .z = z,
                // The text pass owns the cursor, so a placement must leave
                // it exactly where it found it.
                .keep_cursor = true,
            },
        });
    }

    /// One placement gone, named as narrowly as the protocol allows, and
    /// with the image's pixels kept.
    fn writeDelete(w: *Writer, layer: Layer) Writer.Error!void {
        try morse.graphics.delete(w, .{
            .target = .{ .image = .{ .id = layer.image, .placement = layer.placement } },
            .free = false,
            .quiet = .silent,
        });
    }
};

/// A rectangle of a picture's own pixels.
const PixelRect = struct { x: u32, y: u32, width: u32, height: u32 };

/// The part `at` of `original`, inside it, with a palette of `registers`
/// colours at most, in the shape its pixels are kept in. A part as wide as
/// the picture is read where it is; `scratch`, as long as the picture's
/// pixels, holds one that is not.
fn sixelPart(original: morse.Sixel, at: PixelRect, registers: u16, scratch: []u8) morse.Sixel {
    const channels: usize = if (original.pixels == .rgba) 4 else 1;
    const pixels = switch (original.pixels) {
        .indexed, .rgba => |v| v,
    };
    const stride = original.width * channels;
    const row_len = at.width * channels;
    const len = row_len * at.height;
    const first = at.y * stride + at.x * channels;
    var shown: []const u8 = pixels[first..];
    if (at.width != original.width) {
        for (0..at.height) |row| @memcpy(scratch[row * row_len ..][0..row_len], pixels[first + row * stride ..][0..row_len]);
        shown = scratch;
    }

    var part = original;
    part.width = at.width;
    part.height = at.height;
    part.palette = original.palette[0..@min(original.palette.len, @max(1, registers))];
    switch (original.pixels) {
        .rgba => part.pixels = .{ .rgba = shown[0..len] },
        .indexed => {
            // A register the terminal has no room for is drawn in the
            // nearest colour it has, and the transparent index stays one
            // that names none of them.
            if (part.palette.len < original.palette.len) {
                var register: [morse.sixel_palette_max]u8 = @splat(0);
                for (original.palette, 0..) |color, i| register[i] = nearest(part.palette, color);
                if (original.transparent) |index| {
                    register[index] = @intCast(part.palette.len);
                    part.transparent = register[index];
                }
                for (scratch[0..len], shown[0..len]) |*to, index| to.* = register[index];
                shown = scratch;
            }
            part.pixels = .{ .indexed = shown[0..len] };
        },
    }
    return part;
}

/// The first of the colours of `palette` nearest `color`, the one morse
/// draws an RGBA pixel of that colour in.
fn nearest(palette: []const morse.Rgb, color: morse.Rgb) u8 {
    var best: u8 = 0;
    var best_distance: i32 = std.math.maxInt(i32);
    for (palette, 0..) |c, i| {
        const dr = @as(i32, color.r) - c.r;
        const dg = @as(i32, color.g) - c.g;
        const db = @as(i32, color.b) - c.b;
        const distance = dr * dr + dg * dg + db * db;
        if (distance < best_distance) {
            best_distance = distance;
            best = @intCast(i);
        }
    }
    return best;
}

/// The single integer the protocol takes, from the tuple that was sorted.
fn zOf(layer: Layer, position: usize) i32 {
    const step: i32 = @intCast(@min(position, 1_000_000));
    return if (layer.under) under_base + step else step;
}

/// The stacking order, for the sort.
fn lessThan(_: void, a: Layer, b: Layer) bool {
    if (a.under != b.under) return a.under and !b.under;
    return Layer.Order.before(a.order, b.order);
}

/// Where the layer at `i` stands once `list` is sorted into painting order,
/// which keeps layers of one order as they are.
fn paintedAt(list: []const Layer, i: usize) usize {
    var before: usize = 0;
    for (list, 0..) |other, j| {
        if (lessThan({}, other, list[i]) or (j < i and !lessThan({}, list[i], other))) before += 1;
    }
    return before;
}

fn findSameIndex(list: []const Layer, layer: Layer) ?usize {
    for (list, 0..) |held, i| {
        if (held.sameAs(layer)) return i;
    }
    return null;
}

/// Where `w` stands when it only collects in memory, so that what is written
/// from here on can be taken back; null for a writer that may have sent on
/// what it was given.
fn marked(w: *const Writer) ?usize {
    const memory: Writer.Allocating = .init(.failing);
    return if (w.vtable == memory.writer.vtable) w.end else null;
}

/// What the renderer and a session need of this file, and nothing a program
/// reaches: `Layers` is re-exported, this file's own declarations are not.
pub const internal = struct {
    /// `ST`, the end of a control string (ECMA-48, 8.3.143), in its two-byte
    /// form. morse ends the strings it writes with it and has no writer for
    /// the end alone.
    pub const string_end = "\x1b\\";

    pub fn endCut(l: *Layers, w: *Writer) Writer.Error!void {
        return l.endCut(w);
    }

    /// Where `w` stands, if a write to it that fails can be taken back by
    /// setting its `end` to that.
    pub fn mark(w: *const Writer) ?usize {
        return marked(w);
    }
};

pub const test_access = if (builtin.is_test) struct {
    pub const sharedSize = sharedSizeFixture;
    pub const record = Layers.record;
} else struct {};
const sharedSizeFixture = sharedSize;
