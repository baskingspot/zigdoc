const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const version = getVersion(b);

    // `-Dstrip`: no debug info, as the release workflow ships it. It also makes
    // the Mach-O build reproducible: the debug map carries each object file's
    // mtime, and the linker writes it into the binary.
    const strip = b.option(bool, "strip", "Omit debug info (the release build)");

    const exe_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
    });
    const options = b.addOptions();
    options.addOption([]const u8, "version", version);
    exe_mod.addOptions("build_options", options);

    const exe = b.addExecutable(.{
        .name = "zigdoc",
        .root_module = exe_mod,
    });

    b.installArtifact(exe);

    // Keep the command reference explicit so installs only install the binary.
    const reference_run = b.addRunArtifact(exe);
    reference_run.addArg("--help");
    const help_output = reference_run.captureStdOut(.{});

    const gen_reference = b.addExecutable(.{
        .name = "gen_reference",
        .root_module = b.createModule(.{
            .root_source_file = b.path("build_reference.zig"),
            .target = target,
            .optimize = .fast,
        }),
    });

    const run_gen = b.addRunArtifact(gen_reference);
    run_gen.addFileArg(help_output);
    const reference_file = run_gen.addOutputFileArg("reference.md");

    const update_reference = b.addUpdateSourceFiles();
    update_reference.addCopyFileToSource(reference_file, "docs/content/reference.md");

    const reference_step = b.step("reference", "Regenerate docs/content/reference.md, the command reference page");
    reference_step.dependOn(&update_reference.step);

    const run_step = b.step("run", "Run the app");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    test_mod.addOptions("build_options", options);
    const exe_tests = b.addTest(.{
        .root_module = test_mod,
    });

    const run_exe_tests = b.addRunArtifact(exe_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_exe_tests.step);

    // End to end: each test builds a throwaway project with a WriteFile root,
    // an Options root, and a run-step root, then reads it back the way the
    // command does. The fixture is in src/testdata/e2e/.
    const collect_test = b.addExecutable(.{
        .name = "test_collect",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/test_collect.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_collect_test = b.addRunArtifact(collect_test);
    run_collect_test.setCwd(b.path("."));
    test_step.dependOn(&run_collect_test.step);

    const cli_test_mod = b.createModule(.{
        .root_source_file = b.path("src/test_cli.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_test_mod.addOptions("build_options", options);
    const cli_test = b.addExecutable(.{
        .name = "test_cli",
        .root_module = cli_test_mod,
    });
    const run_cli_test = b.addRunArtifact(cli_test);
    run_cli_test.setCwd(b.path("."));
    run_cli_test.addArtifactArg(exe);
    test_step.dependOn(&run_cli_test.step);

    const fmt_step = b.step("fmt", "Check code formatting");
    const fmt_check = b.addFmt(.{
        .paths = b.pathList(&.{ "src", "build.zig", "build.zig.zon", "build_reference.zig" }),
        .check = true,
    });
    fmt_step.dependOn(&fmt_check.step);
    test_step.dependOn(fmt_step);
}

fn getVersion(b: *std.Build) []const u8 {
    // A Nix build has no `.git`, so the package passes the version it read
    // from build.zig.zon. Everything else asks git for the described tag.
    if (b.option(
        []const u8,
        "version",
        "The version to report; defaults to `git describe`",
    )) |version| {
        return version;
    }

    const git_describe = switch (b.runFallible(
        &.{ "git", "describe", "--match", "v*.*.*", "--tags" },
        .{ .stderr_behavior = .ignore },
    )) {
        .success => |stdout| stdout,
        else => return "unknown",
    };
    const trimmed = std.mem.trim(u8, git_describe, " \n\r");
    const without_v = if (trimmed.len > 0 and trimmed[0] == 'v') trimmed[1..] else trimmed;

    if (std.mem.findScalar(u8, without_v, '-')) |dash_idx| {
        const tag_part = without_v[0..dash_idx];
        const rest = without_v[dash_idx + 1 ..];
        if (std.mem.findScalar(u8, rest, '-')) |second_dash| {
            const count = rest[0..second_dash];
            const hash = rest[second_dash + 1 ..];
            const hash_without_g = if (hash.len > 0 and hash[0] == 'g') hash[1..] else hash;
            return b.fmt("{s}-{s}+{s}", .{ tag_part, count, hash_without_g });
        }
    }
    return without_v;
}
