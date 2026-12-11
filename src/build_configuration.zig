//! The modules a Zig 0.17 build declares, read from the configuration the
//! compiler serializes for `zig build`.
//!
//! 0.17 replaced the build runner with that configuration, and a configuration
//! names a generated file by its step and an index, not by a path. A `WriteFile`
//! step carries the bytes of its files, so zigdoc reads those without running
//! the step. Any other generated root exists only once its step runs, which a
//! tool outside the build cannot ask for; those modules are reported as pending
//! with the name of the step that owns them.

const std = @import("std");
const log = std.log.scoped(.build_configuration);
const Configuration = std.Build.Configuration;

/// One module a build declares: the name an `@import` uses, and the path of
/// its root source file. `contents` is set when the build step that writes the
/// file carries them in the configuration; `root_path` is then a label for the
/// generated file rather than a path on disk.
pub const Module = struct {
    name: []const u8,
    root_path: []const u8,
    contents: ?[]const u8 = null,
};

/// A module whose root source file only exists once a build step runs. The
/// configuration records the step that produces it; `step` is that step's name
/// when the step is one zigdoc can find, and null when it is not.
pub const Pending = struct {
    name: []const u8,
    step: ?[]const u8,
};

pub const Project = struct {
    modules: []const Module = &.{},
    pending: []const Pending = &.{},
};

/// Reads the modules the `build.zig` in the current directory declares, by
/// asking the compiler for its serialized configuration.
pub fn collect(io: std.Io, arena: *std.heap.ArenaAllocator) !Project {
    const allocator = arena.allocator();

    const result = try std.process.run(allocator, io, .{
        .argv = &[_][]const u8{ "zig", "build", "--print-configuration-path" },
    });

    if (!childExitedSuccessfully(result.term)) {
        log.err("Failed to configure build.zig", .{});
        return .{};
    }

    const config_path = std.mem.trim(u8, result.stdout, &std.ascii.whitespace);
    const file = std.Io.Dir.cwd().openFile(io, config_path, .{}) catch |err| {
        log.err("Failed to open the build configuration {s}: {t}", .{ config_path, err });
        return .{};
    };
    defer file.close(io);

    const config = Configuration.loadFile(allocator, io, file) catch |err| {
        log.err("Failed to read the build configuration {s}: {t}", .{ config_path, err });
        return .{};
    };

    var build_root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const build_root = build_root_buf[0..try std.process.currentPath(io, &build_root_buf)];

    return collectFrom(allocator, &config, build_root);
}

/// Reads the modules a loaded configuration declares. Every compile step's
/// module graph is walked, so a module a step imports is reached however deeply
/// it is nested.
pub fn collectFrom(
    allocator: std.mem.Allocator,
    config: *const Configuration,
    build_root: []const u8,
) !Project {
    var collector: Collector = .empty;
    errdefer collector.deinit(allocator);

    for (config.steps) |*step| {
        const compile = step.extended.cast(config, Configuration.Step.Compile) orelse continue;
        try collectImports(allocator, config, build_root, compile.root_module, &collector);
    }

    return collector.toProject(allocator);
}

/// The modules a build declares, de-duplicated. Several compile steps import
/// the same module under the same name, so a name and a root together are what
/// makes one entry; a pending module has no root, so its name alone does.
const Collector = struct {
    modules: std.ArrayList(Module) = .empty,
    pending: std.ArrayList(Pending) = .empty,
    /// A module imports another in turn, and two modules may import each other.
    visited: std.AutoHashMapUnmanaged(Configuration.Module.Index, void) = .empty,
    named: std.StringHashMapUnmanaged(void) = .empty,
    pending_named: std.StringHashMapUnmanaged(void) = .empty,

    const empty: Collector = .{};

    fn deinit(self: *Collector, allocator: std.mem.Allocator) void {
        self.modules.deinit(allocator);
        self.pending.deinit(allocator);
        self.visited.deinit(allocator);
        self.named.deinit(allocator);
        self.pending_named.deinit(allocator);
        self.* = undefined;
    }

    fn toProject(self: *Collector, allocator: std.mem.Allocator) !Project {
        return .{
            .modules = try self.modules.toOwnedSlice(allocator),
            .pending = try self.pending.toOwnedSlice(allocator),
        };
    }

    fn addModule(self: *Collector, allocator: std.mem.Allocator, module: Module) !void {
        const key = try std.mem.concat(allocator, u8, &.{ module.name, "\x00", module.root_path });
        const entry = try self.named.getOrPut(allocator, key);
        if (entry.found_existing) return;
        try self.modules.append(allocator, module);
    }

    fn addPending(self: *Collector, allocator: std.mem.Allocator, pending: Pending) !void {
        const entry = try self.pending_named.getOrPut(allocator, pending.name);
        if (entry.found_existing) return;
        try self.pending.append(allocator, pending);
    }
};

/// Walks one module's import table into `collector`, following each import in
/// turn. A module imported under two names registers both.
fn collectImports(
    allocator: std.mem.Allocator,
    config: *const Configuration,
    build_root: []const u8,
    module_index: Configuration.Module.Index,
    collector: *Collector,
) !void {
    const entry = try collector.visited.getOrPut(allocator, module_index);
    if (entry.found_existing) return;

    const module = module_index.get(config);
    const table = module.import_table.get(config);
    const names = table.imports.mal.items(.name);
    const indexes = table.imports.mal.items(.module);

    for (names, indexes) |name, index| {
        const imported = index.get(config);
        const import_name = name.slice(config);

        switch (moduleRoot(allocator, config, build_root, imported) orelse continue) {
            .file => |path| try collector.addModule(allocator, .{
                .name = import_name,
                .root_path = path,
            }),
            .generated => |generated| {
                const root_path = try allocator.print("<generated>/{s}/{s}", .{
                    import_name,
                    generated.sub_path,
                });
                try collector.addModule(allocator, .{
                    .name = import_name,
                    .root_path = root_path,
                    .contents = generated.contents,
                });
            },
            .pending => |step| try collector.addPending(allocator, .{
                .name = import_name,
                .step = step,
            }),
        }

        try collectImports(allocator, config, build_root, index, collector);
    }
}

/// What a module's root source file is, as far as the configuration knows.
const Root = union(enum) {
    /// A file on disk.
    file: []const u8,
    /// A file a `WriteFile` step writes, with the contents the configuration
    /// carries.
    generated: Generated,
    /// A file only its step can produce, named by the step when known.
    pending: ?[]const u8,

    const Generated = struct {
        contents: []const u8,
        sub_path: []const u8,
    };
};

fn moduleRoot(
    allocator: std.mem.Allocator,
    config: *const Configuration,
    build_root: []const u8,
    module: Configuration.Module,
) ?Root {
    const lazy = module.root_source_file.unwrap() orelse return null;

    return switch (lazy.get(config)) {
        .source_path => |source| {
            const package_root = if (source.owner.get(config)) |package|
                package.root_path.slice(config)
            else
                build_root;
            const path = std.Io.Dir.path.join(allocator, &.{
                package_root,
                source.sub_path.slice(config),
            }) catch return null;
            return .{ .file = path };
        },
        .generated => |generated| {
            const sub_path = generated.sub_path.slice(config);
            // `up` moves the base above the step's directory, where the
            // configuration's file list says nothing about the result.
            if (generated.flags.up == 0) {
                if (writeFileSource(config, generated.index, sub_path)) |contents| {
                    return .{ .generated = .{ .contents = contents, .sub_path = sub_path } };
                }
            }
            return .{ .pending = generatedFileOwner(config, generated.index) };
        },
        .relative => null,
    };
}

/// The bytes a `WriteFile` step writes to `sub_path` of its output directory,
/// straight out of the configuration. A step in `tmp` or `mutate` mode, or one
/// that copies or walks a directory, can be changed by another step before the
/// file is read, so its configuration is not the file's contents and nothing is
/// returned for it.
fn writeFileSource(
    config: *const Configuration,
    index: Configuration.GeneratedFileIndex,
    sub_path: []const u8,
) ?[]const u8 {
    const write_file = findWriteFile(config, index) orelse return null;
    if (write_file.flags.mode != .whole_cached) return null;
    if (write_file.copies.slice.len != 0) return null;
    if (write_file.directories.slice.len != 0) return null;

    for (write_file.embeds.slice) |embed| {
        if (std.mem.eql(u8, embed.sub_path.slice(config), sub_path)) {
            return embed.contents.slice(config);
        }
    }
    return null;
}

fn findWriteFile(config: *const Configuration, index: Configuration.GeneratedFileIndex) ?Configuration.Step.WriteFile {
    for (config.steps) |*step| {
        const write_file = step.extended.cast(config, Configuration.Step.WriteFile) orelse continue;
        if (write_file.generated_directory == index) return write_file;
    }
    return null;
}

/// The name of the step that produces a generated file, scanned out of the
/// configuration. A step the walker does not know has no name here, and the
/// caller says only that a step produces the file.
fn generatedFileOwner(config: *const Configuration, index: Configuration.GeneratedFileIndex) ?[]const u8 {
    for (config.steps) |*step| {
        switch (step.extended.tag(config)) {
            .write_file => {
                const write_file = step.extended.cast(config, Configuration.Step.WriteFile) orelse continue;
                if (write_file.generated_directory == index) return step.name.slice(config);
            },
            .options => {
                const options = step.extended.cast(config, Configuration.Step.Options) orelse continue;
                if (options.generated_file == index) return step.name.slice(config);
            },
            .config_header => {
                const header = step.extended.cast(config, Configuration.Step.ConfigHeader) orelse continue;
                if (header.generated_dir == index) return step.name.slice(config);
            },
            .obj_copy => {
                const obj_copy = step.extended.cast(config, Configuration.Step.ObjCopy) orelse continue;
                if (obj_copy.output_file == index) return step.name.slice(config);
            },
            .translate_c => {
                const translate_c = step.extended.cast(config, Configuration.Step.TranslateC) orelse continue;
                if (translate_c.output_file == index) return step.name.slice(config);
            },
            .find_program => {
                const find_program = step.extended.cast(config, Configuration.Step.FindProgram) orelse continue;
                if (find_program.found_path == index) return step.name.slice(config);
            },
            .run => {
                const run = step.extended.cast(config, Configuration.Step.Run) orelse continue;
                if (run.captured_stdout.value) |stream| {
                    if (stream.generated_file == index) return step.name.slice(config);
                }
                if (run.captured_stderr.value) |stream| {
                    if (stream.generated_file == index) return step.name.slice(config);
                }
                for (run.args.slice) |arg_index| {
                    const arg = arg_index.get(config);
                    const generated = arg.generated.value orelse continue;
                    if (generated == index) return step.name.slice(config);
                }
            },
            else => {},
        }
    }
    return null;
}

fn childExitedSuccessfully(term: std.process.Child.Term) bool {
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}
