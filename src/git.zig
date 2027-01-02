/// What a failing git command wrote to the last line of its stderr, allocated from `gpa` and
/// owned by the caller. A command that succeeds leaves `text` empty.
pub const ErrMessage = struct {
    gpa: std.mem.Allocator,
    text: []const u8 = "",

    pub fn deinit(message: *ErrMessage) void {
        if (message.text.len != 0)
            message.gpa.free(message.text);
        message.* = undefined;
    }

    fn set(message: *ErrMessage, stderr: []const u8) void {
        const trimmed = std.mem.trimEnd(u8, stderr, " \r\n\t");
        if (trimmed.len == 0)
            return;

        const start = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0;
        if (message.text.len != 0)
            message.gpa.free(message.text);
        message.text = message.gpa.dupe(u8, trimmed[start..]) catch "";
    }
};

pub fn commitFile(
    io: std.Io,
    dir: std.Io.Dir,
    file: []const u8,
    msg: []const u8,
    err_message: *ErrMessage,
) !void {
    // Stage the file explicitly. `git commit --include <file>` (what dipm used to do) fails for a
    // file git does not know about yet, which is exactly the case for a brand new `pkgs.ini`.
    if (try runCommand(io, dir, &.{ "git", "add", "--", file }, err_message) != 0)
        return error.GitAddFailed;

    // Limiting the commit to `file` keeps staged changes of other files out of the commit.
    return switch (try runCommand(io, dir, &.{ "git", "commit", "-m", msg, "--", file }, err_message)) {
        0 => {},
        else => error.GitCommitFailed,
    };
}

/// Returns whether `file` has changes that are not committed yet (staged or unstaged), including
/// the case where the file is not tracked yet.
pub fn hasDiffForFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    file: []const u8,
) !bool {
    // `git diff --quiet` only reports unstaged changes, so staged changes and a brand new,
    // untracked `pkgs.ini` would be reported as "no diff" and never committed.
    // `git status --porcelain` reports both, and works in a repo that has no commits yet.
    const res = try std.process.run(gpa, io, .{
        .argv = &.{ "git", "status", "--porcelain", "--", file },
        .cwd = .{ .dir = dir },
    });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) return error.GitStatusFailed,
        else => return error.ProcessExitedAbnormally,
    }

    return std.mem.trim(u8, res.stdout, " \r\n\t").len != 0;
}

fn runCommand(
    io: std.Io,
    dir: std.Io.Dir,
    argv: []const []const u8,
    err_message: *ErrMessage,
) !u8 {
    const res = try std.process.run(err_message.gpa, io, .{
        .argv = argv,
        .cwd = .{ .dir = dir },
    });
    defer err_message.gpa.free(res.stdout);
    defer err_message.gpa.free(res.stderr);

    return switch (res.term) {
        .exited => |code| blk: {
            // Keep why it failed, so the caller can show it instead of only an error name.
            if (code != 0)
                err_message.set(res.stderr);
            break :blk code;
        },
        else => error.ProcessExitedAbnormally,
    };
}

fn eqlStrings(a: []const []const u8, b: []const []const u8) bool {
    if (a.len != b.len)
        return false;

    for (a, b) |x, y| {
        if (!std.mem.eql(u8, x, y))
            return false;
    }

    return true;
}

pub const MessageOptions = struct {
    description: bool = false,
};

/// Create a commit message based on what `Package.update` did. Depending on what changed between
/// the old and new package, the commit message will differ.
pub fn createCommitMessage(
    gpa: std.mem.Allocator,
    new: Package.Named,
    m_old: ?Package,
    options: MessageOptions,
) ![]u8 {
    const name = new.name;
    const old = m_old orelse {
        return std.fmt.allocPrint(gpa, "{s}: Add {s}", .{
            name,
            new.pkg.info.version,
        });
    };
    if (!std.mem.eql(u8, new.pkg.info.version, old.info.version)) {
        return std.fmt.allocPrint(gpa, "{s}: Update {s}", .{ name, new.pkg.info.version });
    }
    if (!std.mem.eql(u8, new.pkg.linux_x86_64.url, old.linux_x86_64.url))
        return std.fmt.allocPrint(gpa, "{s}: Update url", .{name});
    if (!std.mem.eql(u8, new.pkg.linux_x86_64.hash, old.linux_x86_64.hash))
        return std.fmt.allocPrint(gpa, "{s}: Update hash", .{name});
    if (!eqlStrings(new.pkg.linux_x86_64.install_bin, old.linux_x86_64.install_bin))
        return std.fmt.allocPrint(gpa, "{s}: Update install_bin", .{name});
    if (!eqlStrings(new.pkg.linux_x86_64.install_lib, old.linux_x86_64.install_lib))
        return std.fmt.allocPrint(gpa, "{s}: Update install_lib", .{name});
    if (!eqlStrings(new.pkg.linux_x86_64.install_share, old.linux_x86_64.install_share))
        return std.fmt.allocPrint(gpa, "{s}: Update install_share", .{name});
    if (!std.mem.eql(u8, new.pkg.update.download, old.update.download))
        return std.fmt.allocPrint(gpa, "{s}: Update download", .{name});
    if (options.description) {
        if (!std.mem.eql(u8, new.pkg.info.description, old.info.description))
            return std.fmt.allocPrint(gpa, "{s}: Update description", .{name});
    }
    if (new.pkg.info.donate.len != old.info.donate.len)
        return std.fmt.allocPrint(gpa, "{s}: Update donations", .{name});
    for (new.pkg.info.donate, old.info.donate) |n, o| {
        if (!std.mem.eql(u8, n, o))
            return std.fmt.allocPrint(gpa, "{s}: Update donations", .{name});
    }

    // TODO: Better message
    return std.fmt.allocPrint(gpa, "{s}: Update something", .{name});
}

fn expectCreateCommitMessage(
    expected: []const u8,
    pkg: Package.Named,
    m_old_pkg: ?Package,
) !void {
    const actual = try createCommitMessage(std.testing.allocator, pkg, m_old_pkg, .{
        .description = true,
    });
    defer std.testing.allocator.free(actual);

    try std.testing.expectEqualStrings(expected, actual);
}

test createCommitMessage {
    try expectCreateCommitMessage(
        "dipm: Add 0.1.0",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                },
            },
        },
        null,
    );
    try expectCreateCommitMessage(
        "dipm: Update 0.1.0",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                },
            },
        },
        .{
            .info = .{
                .version = "0.2.0",
                .description = "Description 2",
            },
            .update = .{},
            .linux_x86_64 = .{
                .url = "b",
                .hash = "b",
            },
        },
    );
    try expectCreateCommitMessage(
        "dipm: Update url",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                },
            },
        },
        .{
            .info = .{
                .version = "0.1.0",
                .description = "Description 2",
            },
            .update = .{},
            .linux_x86_64 = .{
                .url = "b",
                .hash = "b",
            },
        },
    );
    try expectCreateCommitMessage(
        "dipm: Update hash",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                },
            },
        },
        .{
            .info = .{
                .version = "0.1.0",
                .description = "Description 2",
            },
            .update = .{},
            .linux_x86_64 = .{
                .url = "a",
                .hash = "b",
            },
        },
    );
    try expectCreateCommitMessage(
        "dipm: Update description",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                },
            },
        },
        .{
            .info = .{
                .version = "0.1.0",
                .description = "Description 2",
            },
            .update = .{},
            .linux_x86_64 = .{
                .url = "a",
                .hash = "a",
            },
        },
    );
    try expectCreateCommitMessage(
        "dipm: Update donations",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                },
            },
        },
        .{
            .info = .{
                .version = "0.1.0",
                .description = "Description 1",
                .donate = &.{"a"},
            },
            .update = .{},
            .linux_x86_64 = .{
                .url = "a",
                .hash = "a",
            },
        },
    );
    try expectCreateCommitMessage(
        "dipm: Update donations",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                    .donate = &.{"a"},
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                },
            },
        },
        .{
            .info = .{
                .version = "0.1.0",
                .description = "Description 1",
                .donate = &.{"b"},
            },
            .update = .{},
            .linux_x86_64 = .{
                .url = "a",
                .hash = "a",
            },
        },
    );
    // An added install entry is not a version bump, and must not land in a commit that says
    // only that something changed.
    try expectCreateCommitMessage(
        "dipm: Update install_bin",
        .{
            .name = "dipm",
            .pkg = .{
                .info = .{
                    .version = "0.1.0",
                    .description = "Description 1",
                },
                .update = .{},
                .linux_x86_64 = .{
                    .url = "a",
                    .hash = "a",
                    .install_bin = &.{ "a", "b" },
                },
            },
        },
        .{
            .info = .{
                .version = "0.1.0",
                .description = "Description 1",
            },
            .update = .{},
            .linux_x86_64 = .{
                .url = "a",
                .hash = "a",
                .install_bin = &.{"a"},
            },
        },
    );
}

fn runGit(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, argv: []const []const u8) !void {
    const res = try std.process.run(gpa, io, .{ .argv = argv, .cwd = .{ .dir = dir } });
    defer gpa.free(res.stdout);
    defer gpa.free(res.stderr);

    switch (res.term) {
        .exited => |code| if (code != 0) return error.CommandFailed,
        else => return error.CommandFailed,
    }
}

test commitFile {
    const io = std.testing.io;
    const gpa = std.testing.allocator;

    var tmp_dir = try fs.zigCacheTmpDir(io, .{});
    defer tmp_dir.deleteAndClose(io);

    // `git` is not available everywhere. If it is not, there is nothing to test here.
    runGit(gpa, io, tmp_dir.dir, &.{ "git", "init", "--quiet", "repo" }) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => |e| return e,
    };

    var repo_dir = try tmp_dir.dir.openDir(io, "repo", .{});
    defer repo_dir.close(io);

    // The commit has to fail because of the hook below, and not because the machine running the
    // tests has no git identity configured (CI has none), has signing turned on, or points
    // `core.hooksPath` somewhere else than `.git/hooks`.
    try runGit(gpa, io, repo_dir, &.{ "git", "config", "user.name", "dipm" });
    try runGit(gpa, io, repo_dir, &.{ "git", "config", "user.email", "dipm@example.com" });
    try runGit(gpa, io, repo_dir, &.{ "git", "config", "commit.gpgsign", "false" });
    try runGit(gpa, io, repo_dir, &.{ "git", "config", "core.hooksPath", ".git/hooks" });

    // A failing pre-commit hook makes `git commit` fail and say why.
    try runGit(gpa, io, repo_dir, &.{
        "sh",                                                                                                                                   "-c",
        "mkdir -p .git/hooks && printf '#!/bin/sh\\necho not today >&2\\nexit 1\\n' > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit",
    });
    try repo_dir.writeFile(io, .{ .sub_path = "file", .data = "1" });

    var err_message: ErrMessage = .{ .gpa = gpa };
    defer err_message.deinit();

    try std.testing.expectError(
        error.GitCommitFailed,
        commitFile(io, repo_dir, "file", "add a file", &err_message),
    );
    try std.testing.expectEqualStrings("not today", err_message.text);
}

test {
    _ = Package;
    _ = Packages;
}

const fs = @import("fs.zig");

const Package = @import("Package.zig");
const Packages = @import("Packages.zig");

const std = @import("std");
