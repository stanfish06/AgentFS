//! AgentFS: btrfs calls, the store of workspaces built on them, and its daemon.

pub const btrfs = @import("btrfs.zig");
pub const changes = @import("changes.zig");
pub const conflicts = @import("conflicts.zig");
pub const csv = @import("csv.zig");
pub const diff = @import("diff.zig");
pub const edit = @import("edit.zig");
pub const freezer = @import("freezer.zig");
pub const git = @import("git.zig");
pub const json = @import("json.zig");
pub const keys = @import("keys.zig");
pub const lists = @import("lists.zig");
pub const log = @import("log.zig");
pub const merge = @import("merge.zig");
pub const mount = @import("mount.zig");
pub const order = @import("order.zig");
pub const rebase = @import("rebase.zig");
pub const repository = @import("repository.zig");
pub const runner = @import("runner.zig");
pub const server = @import("server.zig");
pub const steps = @import("steps.zig");
pub const store = @import("store.zig");
pub const sys = @import("sys.zig");
pub const toml = @import("toml.zig");
pub const tree = @import("tree.zig");
pub const write = @import("write.zig");
pub const yaml = @import("yaml.zig");

test {
    _ = btrfs;
    _ = changes;
    _ = conflicts;
    _ = csv;
    _ = diff;
    _ = edit;
    _ = freezer;
    _ = git;
    _ = json;
    _ = keys;
    _ = lists;
    _ = log;
    _ = merge;
    _ = mount;
    _ = order;
    _ = rebase;
    _ = repository;
    _ = runner;
    _ = server;
    _ = steps;
    _ = store;
    _ = sys;
    _ = toml;
    _ = tree;
    _ = write;
    _ = yaml;
}
