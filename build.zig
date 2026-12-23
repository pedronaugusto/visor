const std = @import("std");

/// What a project that depends on visor builds: the `visor` module, and
/// morse's, for a consumer who wants the writers separately. The Markdown
/// widget and the picture encoders are `markdown`'s and `pictures`' to make,
/// on first ask: each stands on a lazy package, which a program on `visor`
/// alone never fetches.
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    //=====================================================================
    // Dependencies.
    //
    // `morse` writes every escape sequence this package emits and parses
    // every reply it reads. `conduit` owns the terminal's own calls -- raw
    // mode and the way back, the size, the device's name -- for this package
    // and for programs that run a child on a pseudo-terminal alike. Only its
    // `conduit.tty` module is imported, which on Linux links no C library;
    // the suite also takes `conduit` whole for the pseudo-terminal it tests
    // against. `xenoglyph` segments text into grapheme clusters and measures
    // them: Unicode 18 tables, committed in the package, so nothing is
    // generated at build time.
    //=====================================================================

    const morse = b.dependency("morse", .{ .target = target, .optimize = optimize });
    const conduit = b.dependency("conduit", .{ .target = target, .optimize = optimize });
    const xenoglyph = b.dependency("xenoglyph", .{ .target = target, .optimize = optimize });
    const aegis = b.dependency("aegis", .{ .target = target, .optimize = optimize });
    const reactor = b.dependency("reactor", .{ .target = target, .optimize = optimize });
    const warp = b.dependency("warp", .{ .target = target, .optimize = optimize });
    const imports = dependencies(morse, conduit, xenoglyph, aegis, reactor, warp);

    //=====================================================================
    // The module.
    //
    // `visor`, with the widgets as `visor.widgets` inside it. Those widgets
    // bring no dependency and link nothing the base does not, so a module of
    // their own would buy a consumer nothing that Zig's lazy analysis does
    // not already give: a program that never names a widget compiles none.
    // The base never imports the widgets, which gantry's layer check
    // enforces on the files (ci/layers.zig).
    //=====================================================================

    _ = b.addModule("visor", .{
        .root_source_file = b.path("src/visor.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &imports,
    });

    // A consumer who wants the writers separately gets them from here
    // rather than fetching morse a second time.
    b.modules.put(b.allocator, b.graph.dupeString("morse"), morse.module("morse")) catch @panic("OOM");
}

/// The Markdown widget, `visor.markdown`, of the visor instance `dep`: a
/// module of its own because it brings a dependency, datapad, which reads the
/// Markdown. It stands on that instance's `visor` and is built as it is. Made
/// on the first ask and kept with the instance, so whatever asks one instance
/// gets one module.
///
///     if (@import("visor").markdown(visor_dep)) |module| exe.root_module.addImport("visor.markdown", module);
///
/// Null until datapad is fetched: Zig fetches it when `build` returns, and
/// configures again.
pub fn markdown(dep: *std.Build.Dependency) ?*std.Build.Module {
    const d = dep.builder;
    if (d.modules.get("visor.markdown")) |made| return made;
    const base = dep.module("visor");
    const target = base.resolved_target.?;
    const optimize = base.optimize.?;
    const datapad = fetched(d, "datapad", .{ .target = target, .optimize = optimize }) orelse return null;
    return d.addModule("visor.markdown", .{
        .root_source_file = d.path("src/markdown/markdown.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "visor", .module = base },
            .{ .name = "datapad", .module = datapad.module("datapad") },
        },
    });
}

/// The picture encoders, `visor.pictures`, of the visor instance `dep`: a
/// sixel's palette and an iTerm2 file made from an image, through aperture.
/// Made, kept and null as `markdown` is.
pub fn pictures(dep: *std.Build.Dependency) ?*std.Build.Module {
    const d = dep.builder;
    if (d.modules.get("visor.pictures")) |made| return made;
    const base = dep.module("visor");
    const target = base.resolved_target.?;
    const optimize = base.optimize.?;
    const aperture = fetched(d, "aperture", .{ .target = target, .optimize = optimize }) orelse return null;
    return d.addModule("visor.pictures", .{
        .root_source_file = d.path("src/pictures/pictures.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "visor", .module = base },
            .{ .name = "aegis", .module = d.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
            .{ .name = "aperture", .module = aperture.module("aperture") },
        },
    });
}

/// The lazy dependency `name` of `p`, or null where it is not fetched yet: std has marked it
/// needed, and the build fetches it and configures again, so this pass makes nothing of it.
fn fetched(p: *std.Build, name: []const u8, args: anytype) ?*std.Build.Dependency {
    return p.dependencyLazy(name, args) catch |err| switch (err) {
        error.LazyDependencyNeeded => null,
    };
}

/// visor's development: its tests, examples, conformance run and benchmarks,
/// under preflight's gate. Run through bay.
pub fn dev(b: *std.Build, tools: type) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const preflight = tools.preflight;
    const package = b.dependency("visor", .{ .target = target, .optimize = optimize });
    const p = package.builder;
    const module = package.module("visor");
    const morse = p.dependency("morse", .{ .target = target, .optimize = optimize });
    const conduit = p.dependency("conduit", .{ .target = target, .optimize = optimize });
    const xenoglyph = p.dependency("xenoglyph", .{ .target = target, .optimize = optimize });
    const aegis = p.dependency("aegis", .{ .target = target, .optimize = optimize });
    const reactor = p.dependency("reactor", .{ .target = target, .optimize = optimize });
    const warp = p.dependency("warp", .{ .target = target, .optimize = optimize });
    const imports = dependencies(morse, conduit, xenoglyph, aegis, reactor, warp);
    // Asked for as a consumer asks. datapad and aperture are lazy: one not
    // fetched yet ends this configure pass, both asked for before either is
    // used, so one more pass is enough.
    const markdown_asked = markdown(package);
    const pictures_asked = pictures(package);
    const markdown_module = markdown_asked orelse return;
    const pictures_module = pictures_asked orelse return;
    const datapad = p.dependency("datapad", .{ .target = target, .optimize = optimize });
    const aperture = p.dependency("aperture", .{ .target = target, .optimize = optimize });

    // What the round-trip properties count of their draws. Its own module
    // because the suite inside the package and the conformance build outside
    // it count the same way, and a file belongs to one module. It is test
    // support, so it is not published: the conformance build makes its own
    // module from the same file.
    const spread = b.createModule(.{ .root_source_file = p.path("src/testing/spread.zig"), .target = target, .optimize = optimize });

    //=====================================================================
    // Tests. The suite lives beside the code it tests, so the root module's
    // test block is what pulls every file in.
    //=====================================================================

    const test_filter = b.option([]const u8, "test-filter", "Run tests whose names contain this text");
    const filters: []const []const u8 = if (test_filter) |f| &.{f} else &.{};

    const tests = b.addTest(.{
        .name = "visor-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &(imports ++ [_]std.Build.Module.Import{
                .{ .name = "spread", .module = spread },
                .{ .name = "conduit", .module = conduit.module("conduit") },
            }),
        }),
    });
    const test_step = b.step("test", "Run the visor tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // `visor.markdown`'s tests, built from its own root: its files reach
    // visor by the module's name, as a program does.
    const markdown_tests = b.addTest(.{
        .name = "visor-markdown-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/markdown/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "visor", .module = module },
                .{ .name = "datapad", .module = datapad.module("datapad") },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(markdown_tests).step);

    // `visor.pictures`'s tests, the same way.
    const pictures_tests = b.addTest(.{
        .name = "visor-pictures-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/pictures/tests.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "visor", .module = module },
                .{ .name = "aegis", .module = aegis.module("aegis") },
                .{ .name = "aperture", .module = aperture.module("aperture") },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(pictures_tests).step);

    // Compiling without running is what a target this host cannot execute can
    // still be held to, and it is also the default step, so a bare
    // `bay install -Dtarget=...` is the same check under another name. Both
    // test binaries and every example are in it; the conformance build under
    // `conformance/` is not, being a build of its own with an emulator to
    // fetch.
    const check_step = b.step("check", "Compile the tests and the examples without running them");
    check_step.dependOn(&tests.step);
    check_step.dependOn(&markdown_tests.step);
    check_step.dependOn(&pictures_tests.step);
    // A consumer's build links libc or does not, and the package's code
    // branches on it (shared memory through `shm_open`, or the system's own
    // calls, or not at all): the check compiles the suite both ways, so every
    // target is held to what either kind of consumer reaches.
    const libc_tests = b.addTest(.{
        .name = "visor-tests-libc",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("src/tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &(imports ++ [_]std.Build.Module.Import{
                .{ .name = "spread", .module = spread },
                .{ .name = "conduit", .module = conduit.module("conduit") },
            }),
        }),
    });
    check_step.dependOn(&libc_tests.step);

    // The spread is a separate module: name its own test artifact so its
    // tests are reached without depending on incidental member uses.
    const spread_tests = b.addTest(.{ .name = "visor-spread-tests", .root_module = spread, .filters = filters });
    test_step.dependOn(&b.addRunArtifact(spread_tests).step);
    check_step.dependOn(&spread_tests.step);
    // Compilation must reject byte addresses and byte counts as link positions.
    const domains = b.step("check-domains", "Reject mixed pool scalar domains");
    for ([_][]const u8{ "index", "bytes" }, [_][]const u8{ "u32,false)'", "found 'units.Bytes(u16)'" }) |name, diagnostic| {
        const rejected = b.addObject(.{ .name = b.fmt("domain-{s}", .{name}), .root_module = b.createModule(.{
            .root_source_file = p.path(b.fmt("ci/domain_{s}.zig", .{name})),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "visor", .module = module }},
        }) });
        rejected.expect_errors = .{ .contains = diagnostic };
        domains.dependOn(&rejected.step);
    }
    test_step.dependOn(domains);
    check_step.dependOn(domains);
    b.getInstallStep().dependOn(check_step);

    // The benchmark's checks hold visor to a decoder, a corpus and a plan
    // of their own, and those have tests of their own.
    const bench_tests = b.addTest(.{
        .name = "visor-bench-tests",
        .filters = filters,
        .root_module = b.createModule(.{
            .root_source_file = p.path("bench/run.zig"),
            .target = target,
            .optimize = optimize,
            .imports = benchImports(b, target, optimize),
        }),
    });
    // As preflight gives the benchmark program itself: the shakedown visor
    // declares, and the build's provenance `main` records. The module is the
    // program's whole, so each of its public declarations compiles here as in
    // the program.
    bench_tests.root_module.addImport("shakedown", b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown"));
    const bench_metadata = b.addOptions();
    bench_metadata.addOption([]const u8, "commit", "test");
    bench_tests.root_module.addOptions("preflight_bench_options", bench_metadata);
    test_step.dependOn(&b.addRunArtifact(bench_tests).step);
    check_step.dependOn(&bench_tests.step);

    //=====================================================================
    // Examples
    //
    // Built AND run, against the module a consumer gets. An example that is
    // only compiled proves the names still resolve; running it is what
    // proves the bytes are still the bytes. examples/usage.zig is also
    // where README.md's Usage block comes from -- see bay docs -- usage --
    // so the snippet a reader copies cannot drift from code CI executes.
    //=====================================================================

    const examples_step = b.step("examples", "Build and run the examples");
    for (example_sources) |source| {
        const example = b.addExecutable(.{
            .name = std.Io.Dir.path.stem(source),
            .root_module = b.createModule(.{
                .root_source_file = p.path(source),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "visor", .module = module },
                    .{ .name = "visor.markdown", .module = markdown_module },
                },
            }),
        });
        const run_example = b.addRunArtifact(example);
        // These two are a terminal's; `--check` is what they do without one.
        inline for (.{ "live", "queue" }) |name| if (std.mem.eql(u8, source, "examples/" ++ name ++ ".zig")) {
            run_example.addArg("--check");
            const in_terminal = b.step(name, "Run the " ++ name ++ " example in a terminal");
            in_terminal.dependOn(&b.addRunArtifact(example).step);
        };
        examples_step.dependOn(&run_example.step);
        check_step.dependOn(&example.step);
    }
    if (test_filter == null) test_step.dependOn(examples_step);

    //=====================================================================
    // Conformance against an emulator that is not ours.
    //
    // `Term` ships with this package, so a property that compares the
    // renderer with it compares two readings of the same specifications by
    // the same hand. This step runs the same four properties over the same
    // committed corpus against the terminal inside a shipping emulator,
    // read through its own grid. Where the two disagree, the emulator is
    // right.
    //
    // The emulator is a build of its own, under `conformance/`, with its
    // own manifest pinning it by commit. Zig compiles the build script of
    // every package a manifest names once it is in the package cache, asked
    // for or not, so an emulator named in this package's manifest, even
    // lazily, would be compiled by every build of a program on visor whose
    // cache holds it. That manifest is written from visor's own before the
    // run: shakedown at the revision visor pins, so the two cannot drift,
    // and the emulator, which only this build names.
    //=====================================================================

    const conformance_step = b.step(
        "conformance",
        "Run the round trip against a second terminal emulator",
    );
    const conformance = preflight.addNestedBuild(b, p, .{
        .directory = "conformance",
        .name = "visor_conformance",
        .fingerprint = 0x34e8282c84d67783,
        .paths = &.{ "build.zig", "build.zig.zon", "conformance.zig" },
        .path_dependencies = &.{.{ .name = "visor", .path = ".." }},
        .shared = &.{"shakedown"},
        // A commit of ghostty's main; morse's conformance pins the same.
        .pins = &.{.{
            .name = "ghostty",
            .url = "git+https://github.com/ghostty-org/ghostty#f54340ad77814fe319d136e5e915d6a48de8dd23",
            .hash = "ghostty-1.3.2-dev-5UdBCwB2hQVxHcUiN4kYlsRDu1qcBPAbNJb35Kkyx752",
        }},
        .args = if (test_filter) |f| &.{ "test", b.fmt("-Doptimize={s}", .{@tagName(optimize)}), b.fmt("-Dtest-filter={s}", .{f}) } else &.{ "test", b.fmt("-Doptimize={s}", .{@tagName(optimize)}) },
    });
    conformance_step.dependOn(conformance);

    //=====================================================================
    // CI wiring, and the test doubles
    //=====================================================================

    // Both suites' clocks, fault plans and allocators.
    const shakedown = b.dependency("shakedown", .{ .target = target, .optimize = optimize }).module("shakedown");
    tests.root_module.addImport("shakedown", shakedown);
    libc_tests.root_module.addImport("shakedown", shakedown);
    markdown_tests.root_module.addImport("shakedown", shakedown);
    pictures_tests.root_module.addImport("shakedown", shakedown);
    preflight.addCi(b, p, .{
        .tests = test_step,
        // The release tier fuzzes the properties and runs the suites under
        // ThreadSanitizer. Input is read by a task beside the caller's,
        // handed over through a queue, and stopped by a cancel; a race at
        // that crossing is a claim a detector checks and a reader cannot
        // (`bay hardened-tsan` on Linux).
        .hardened = .{ .fuzz_step = "test", .tsan_step = "test" },
        // visor's own measurements, in bench/: `bay bench` builds
        // the pass in ReleaseFast under zig-out/bench and runs it, and
        // `bay test` runs it once with `--smoke`.
        .bench = .{
            .programs = &.{.{ .name = "visor-bench", .source = "bench/run.zig" }},
            .imports = tools.preflight.Bench.importsFrom(benchImports),
            .target = target,
            .optimize = optimize,
        },
    });
    // A project that depends on visor by path, built with fetching off
    // and only visor's own dependencies beside it, so nothing visor
    // fetches for its own CI can be reached. It is the build a consumer
    // gets, with the modules the functions above make: datapad and aperture
    // are fetched already, asked for first.
    preflight.addConsumerCheck(b, p, .{
        .package = "visor",
        .program = p.path("ci/consumer.zig"),
        .modules = &.{"visor"},
        .functions = &.{ "markdown", "pictures" },
        // conduit waits through reactor, and visor listens for a resize through it.
    });
    addLeanConsumerCheck(b, package, "markdown", markdown, markdown_module, datapad);
    addLeanConsumerCheck(b, package, "pictures", pictures, pictures_module, aperture);
}

/// `check-<name>-consumer`: a program on `visor` alone has nothing of the
/// lazy package the build function `ask` fetches. No module that package's
/// build made is in `visor`'s module graph, which the same walk finds in the
/// module `made` that `ask` returned, and a program that imports `visor` and
/// nothing else builds. Asking twice gives one module.
fn addLeanConsumerCheck(b: *std.Build, visor: *std.Build.Dependency, comptime name: []const u8, ask: *const fn (*std.Build.Dependency) ?*std.Build.Module, made: *std.Build.Module, package: *std.Build.Dependency) void {
    const step = b.step("check-" ++ name ++ "-consumer", "Hold visor." ++ name ++ "'s package outside a program that imports visor alone");
    const base = visor.module("visor");
    if (reaches(b, base, package.builder)) step.dependOn(&b.addFail("visor's module graph reaches visor." ++ name ++ "'s package: a program on visor alone would compile it").step);
    if (!reaches(b, made, package.builder)) step.dependOn(&b.addFail("visor." ++ name ++ "'s module graph does not reach its package: the walk cannot see it").step);
    if (ask(visor) != made) step.dependOn(&b.addFail("asking twice gives one module: visor." ++ name ++ " asked for again was another").step);
    const root = b.createModule(.{ .root_source_file = visor.builder.path("ci/visor_program.zig"), .target = b.graph.host, .optimize = .debug });
    root.addImport("visor", base);
    step.dependOn(&b.addObject(.{ .name = "visor_program_" ++ name, .root_module = root }).step);
}

/// Whether a module `owner`'s build made is in `root`'s module graph.
fn reaches(b: *std.Build, root: *std.Build.Module, owner: *std.Build) bool {
    var seen: std.array_hash_map.Auto(*std.Build.Module, void) = .empty;
    seen.put(b.graph.arena, root, {}) catch @panic("OOM");
    var next: usize = 0;
    while (next < seen.count()) : (next += 1) {
        const m = seen.keys()[next];
        if (m.owner == owner) return true;
        for (m.import_table.values()) |imported| seen.put(b.graph.arena, imported, {}) catch @panic("OOM");
    }
    return false;
}

/// The modules visor imports.
fn dependencies(morse: *std.Build.Dependency, conduit: *std.Build.Dependency, xenoglyph: *std.Build.Dependency, aegis: *std.Build.Dependency, reactor: *std.Build.Dependency, warp: *std.Build.Dependency) [6]std.Build.Module.Import {
    return .{
        .{ .name = "aegis", .module = aegis.module("aegis") },
        .{ .name = "morse", .module = morse.module("morse") },
        .{ .name = "xenoglyph", .module = xenoglyph.module("xenoglyph") },
        .{ .name = "conduit.tty", .module = conduit.module("conduit.tty") },
        .{ .name = "reactor", .module = reactor.module("reactor") },
        .{ .name = "warp", .module = warp.module("warp") },
    };
}

/// visor (widgets included), its Markdown widget, and the Unicode properties the checks read, in the
/// mode a benchmark builds in: an imported module keeps its own mode, so a
/// ReleaseFast benchmark over the Debug module would time the Debug module.
/// The checks read the Unicode properties visor measures by (East Asian
/// width, general category, combining class) from xenoglyph directly, and
/// read the corpus's files through aegis.
fn benchImports(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) []const std.Build.Module.Import {
    const p = b.dependency("visor", .{ .target = target, .optimize = optimize }).builder;
    const xenoglyph = p.dependency("xenoglyph", .{ .target = target, .optimize = optimize });
    const morse = p.dependency("morse", .{ .target = target, .optimize = optimize });
    const conduit = p.dependency("conduit", .{ .target = target, .optimize = optimize });
    const visor = b.createModule(.{
        .root_source_file = p.path("src/visor.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &dependencies(morse, conduit, xenoglyph, p.dependency("aegis", .{ .target = target, .optimize = optimize }), p.dependency("reactor", .{ .target = target, .optimize = optimize }), p.dependency("warp", .{ .target = target, .optimize = optimize })),
    });
    const widget = b.createModule(.{
        .root_source_file = p.path("src/markdown/markdown.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "visor", .module = visor },
            .{ .name = "datapad", .module = p.dependency("datapad", .{ .target = target, .optimize = optimize }).module("datapad") },
        },
    });
    return b.allocator.dupe(std.Build.Module.Import, &.{
        .{ .name = "visor", .module = visor },
        .{ .name = "visor.markdown", .module = widget },
        .{ .name = "aegis", .module = p.dependency("aegis", .{ .target = target, .optimize = optimize }).module("aegis") },
        .{ .name = "xenoglyph", .module = xenoglyph.module("xenoglyph") },
    }) catch @panic("OOM");
}

/// Every example, listed rather than globbed: a build graph that scans a
/// directory is not reproducible from the manifest alone.
const example_sources = [_][]const u8{
    "examples/usage.zig",
    "examples/viewer.zig",
    "examples/gallery.zig",
    "examples/progress.zig",
    "examples/live.zig",
    "examples/queue.zig",
};
