pub fn commitFile(io: std.Io, dir: std.Io.Dir, file: []const u8, msg: []const u8) !void {
    // Stage the file explicitly. `git commit --include <file>` (what dipm used to do) fails for a
    // file git does not know about yet, which is exactly the case for a brand new `pkgs.ini`.
    if (try runCommand(io, dir, &.{ "git", "add", "--", file }) != 0)
        return error.GitAddFailed;

    // Limiting the commit to `file` keeps staged changes of other files out of the commit.
    return switch (try runCommand(io, dir, &.{ "git", "commit", "-m", msg, "--", file })) {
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

fn runCommand(io: std.Io, dir: std.Io.Dir, argv: []const []const u8) !u8 {
    var child = try std.process.spawn(io, .{
        .argv = argv,
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
        .cwd = .{ .dir = dir },
    });

    return switch (try child.wait(io)) {
        .exited => |code| code,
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

test {
    _ = Package;
    _ = Packages;
}

const Package = @import("Package.zig");
const Packages = @import("Packages.zig");

const std = @import("std");
