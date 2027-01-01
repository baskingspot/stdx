//! Linux inotify backend for the fswatch watcher.
//!
//! One inotify instance watches one root tree. Each directory has its own
//! inode watch, wrapped with a root-relative path and identity table. Watches
//! are installed before a directory is read so a scan that follows registration
//! cannot miss changes made before the watch existed.
//!
//! The caller drains the nonblocking descriptor with `next`. A kernel queue
//! overflow, malformed record, unknown watch descriptor, or ambiguous directory
//! move latches `.rebuild`. A normal directory create or move-in installs the
//! whole subtree before it returns a `.subtree` hint. File changes are `.path`
//! hints.

const std = @import("std");
const assert = std.debug.assert;
const Io = std.Io;
const mem = std.mem;
const Allocator = std.mem.Allocator;
const linux = std.os.linux;
const posix = std.posix;

const core = @import("core.zig");

const watch_mask: u32 = linux.IN.MODIFY |
    linux.IN.ATTRIB |
    linux.IN.CLOSE_WRITE |
    linux.IN.MOVED_FROM |
    linux.IN.MOVED_TO |
    linux.IN.CREATE |
    linux.IN.DELETE |
    linux.IN.DELETE_SELF |
    linux.IN.MOVE_SELF |
    linux.IN.ONLYDIR |
    linux.IN.EXCL_UNLINK |
    linux.IN.MASK_ADD;

const moved_from_dir_mask: u32 = linux.IN.MOVED_FROM | linux.IN.ISDIR;
const moved_to_dir_mask: u32 = linux.IN.MOVED_TO | linux.IN.ISDIR;

const open_dir_flags: linux.O = .{
    .ACCMODE = .RDONLY,
    .DIRECTORY = true,
    .NOFOLLOW = true,
    .CLOEXEC = true,
};

// Even a buffer of minimum-size records fits the default change count.
const read_buffer_size = @sizeOf(linux.inotify_event) * core.Options.default.max_changes;
const max_reads_per_next: u32 = 4;
const dir_buffer_size: u32 = 32 * 1024;

/// Errors from starting or extending native coverage. The runtime maps any
/// failure during incremental adoption to `.rebuild`; `init` returns the
/// error to the caller.
pub const InitError = Io.Cancelable || error{
    OutOfMemory,
    /// The watch table would exceed `Options.max_dirs`.
    DirectoryBudgetExceeded,
    /// The kernel refused another inotify watch with `ENOSPC`.
    WatchLimitExceeded,
    /// The open directory has no visible entry under /proc/self/fd.
    ProcFdUnavailable,
    AccessDenied,
    PermissionDenied,
    FileNotFound,
    NotDir,
    SymLinkLoop,
    ProcessFdQuotaExceeded,
    SystemFdQuotaExceeded,
    SystemResources,
    NameTooLong,
    /// A syscall returned an errno the backend does not classify.
    WatchFailed,
};

pub const NextError = Io.Cancelable || error{ReadFailed};

const InstallError = InitError;

const WatchEntry = struct {
    path: []const u8,
    inode: u64,
    device: u64,
    /// Direct child watches, so a deletion does not scan the whole table.
    children: u32,
};

const Identity = struct {
    inode: u64,
    device: u64,
};

const RenamedWatch = struct {
    wd: i32,
    new_path: []u8,
};

const Pending = std.ArrayList([]u8);

const AddOutcome = enum { installed, existing };
const EventResult = enum { ok, stop };

pub const Backend = struct {
    gpa: Allocator,
    io: Io,
    root_fd: posix.fd_t,
    inotify_fd: posix.fd_t,
    root_wd: i32,
    max_dirs: u32,
    queue: core.Queue,
    watches: std.AutoHashMapUnmanaged(i32, WatchEntry),
    paths: std.StringHashMapUnmanaged(i32),
    buffer: []align(@alignOf(linux.inotify_event)) u8,

    pub fn init(
        gpa: Allocator,
        io: Io,
        root: Io.Dir,
        path: [:0]const u8,
        options: core.Options,
    ) InitError!Backend {
        _ = path;
        const inotify_fd = try createInotify();
        errdefer closeFd(inotify_fd);
        const buffer = try gpa.alignedAlloc(
            u8,
            .of(linux.inotify_event),
            @intCast(read_buffer_size),
        );
        errdefer gpa.free(buffer);
        var queue: core.Queue = try .init(gpa, options);
        errdefer queue.deinit();
        var self: Backend = .{
            .gpa = gpa,
            .io = io,
            .root_fd = root.handle,
            .inotify_fd = inotify_fd,
            .root_wd = -1,
            .max_dirs = options.max_dirs,
            .queue = queue,
            .watches = .empty,
            .paths = .empty,
            .buffer = buffer,
        };
        self.installOpenTree(root.handle, "") catch |err| {
            self.freeWatches();
            return err;
        };
        return self;
    }

    pub fn deinit(self: *Backend) void {
        closeFd(self.inotify_fd);
        self.gpa.free(self.buffer);
        self.queue.deinit();
        self.freeWatches();
        self.* = undefined;
    }

    pub fn readinessFd(self: *Backend) posix.fd_t {
        return self.inotify_fd;
    }

    pub fn next(self: *Backend) NextError!?core.Batch {
        if (self.queue.pending()) return self.queue.take();
        var reads: u32 = 0;
        while (reads < max_reads_per_next) : (reads += 1) {
            const rc = linux.read(self.inotify_fd, self.buffer.ptr, self.buffer.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => {
                    try self.io.checkCancel();
                    continue;
                },
                .AGAIN => return self.queue.take(),
                else => return error.ReadFailed,
            }
            const bytes_read: usize = rc;
            if (bytes_read == 0) return self.queue.take();
            if (bytes_read > self.buffer.len) return error.ReadFailed;
            if (try self.processBuffer(self.buffer[0..bytes_read]) == .stop) {
                return self.queue.take();
            }
            if (self.queue.pending()) return self.queue.take();
        }
        // Continuous internal-only churn must not trap the caller. Native coverage
        // is intact, so a rescan is the bounded progress signal.
        self.queue.lose(.rescan);
        return self.queue.take();
    }

    fn createInotify() InitError!posix.fd_t {
        const rc = linux.inotify_init1(linux.IN.NONBLOCK | linux.IN.CLOEXEC);
        return switch (linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NOMEM => error.SystemResources,
            .PERM => error.PermissionDenied,
            .ACCES => error.AccessDenied,
            else => error.WatchFailed,
        };
    }

    pub fn acceptRead(self: *Backend, len: usize) Io.Cancelable!void {
        _ = try self.processBuffer(self.buffer[0..len]);
    }

    const Record = struct {
        wd: i32,
        mask: u32,
        cookie: u32,
        name: ?[]const u8,
    };

    fn parseRecord(bytes: []const u8, offset: *usize) ?Record {
        const header_bytes = @sizeOf(linux.inotify_event);
        if (bytes.len - offset.* < header_bytes) return null;
        const header = bytes[offset.*..][0..header_bytes];
        const wd: i32 = @bitCast(mem.readInt(u32, header[0..4], .native));
        const mask = mem.readInt(u32, header[4..8], .native);
        const cookie = mem.readInt(u32, header[8..12], .native);
        const name_len_u32 = mem.readInt(u32, header[12..16], .native);
        const name_len: usize = name_len_u32;
        offset.* += header_bytes;
        if (name_len > bytes.len - offset.*) return null;
        if (name_len % 4 != 0) return null;
        const name_field = bytes[offset.*..][0..name_len];
        offset.* += name_len;
        if ((mask & linux.IN.Q_OVERFLOW) != 0) return null;
        if (wd < 0) return null;
        if (name_len == 0) return .{ .wd = wd, .mask = mask, .cookie = cookie, .name = null };
        const name = parseName(name_field) orelse return null;
        return .{ .wd = wd, .mask = mask, .cookie = cookie, .name = name };
    }

    fn processBuffer(self: *Backend, bytes: []const u8) Io.Cancelable!EventResult {
        errdefer self.queue.lose(.rebuild);
        var offset: usize = 0;
        while (offset < bytes.len) {
            const first = parseRecord(bytes, &offset) orelse {
                self.queue.lose(.rebuild);
                return .stop;
            };
            if (first.name == null) {
                if (try self.handleSelfEvent(first.wd, first.mask) == .stop) return .stop;
                continue;
            }
            const first_name = first.name.?;
            if (first.mask == moved_from_dir_mask) {
                const second = parseRecord(bytes, &offset) orelse {
                    self.queue.lose(.rebuild);
                    return .stop;
                };
                const second_name = second.name orelse {
                    self.queue.lose(.rebuild);
                    return .stop;
                };
                const third = parseRecord(bytes, &offset) orelse {
                    self.queue.lose(.rebuild);
                    return .stop;
                };
                if (second.mask != moved_to_dir_mask or
                    third.name != null or
                    third.mask != linux.IN.MOVE_SELF or
                    first.cookie == 0 or
                    second.cookie != first.cookie or
                    !try self.handlePairedRename(
                        first.wd,
                        first_name,
                        second.wd,
                        second_name,
                        third.wd,
                    ))
                {
                    self.queue.lose(.rebuild);
                    return .stop;
                }
                continue;
            }
            if (try self.handleNamedEvent(first.wd, first.mask, first_name) == .stop) return .stop;
        }
        return .ok;
    }

    fn parseName(field: []const u8) ?[]const u8 {
        const nul_index = mem.findScalar(u8, field, 0) orelse return null;
        if (nul_index == 0 or nul_index > posix.NAME_MAX) return null;
        const name = field[0..nul_index];
        if (mem.findScalar(u8, name, '/') != null) return null;
        if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) return null;
        return name;
    }

    fn handleSelfEvent(self: *Backend, wd: i32, mask: u32) Io.Cancelable!EventResult {
        if (wd == self.root_wd) {
            const lost = linux.IN.DELETE_SELF | linux.IN.MOVE_SELF | linux.IN.IGNORED |
                linux.IN.UNMOUNT;
            if (mask & lost != 0) {
                self.queue.lose(.root_changed);
                return .stop;
            }
            if ((mask & (linux.IN.ATTRIB | linux.IN.MODIFY)) != 0) self.queue.lose(.rescan);
            return .ok;
        }
        const entry = self.watches.get(wd) orelse {
            self.queue.lose(.rebuild);
            return .stop;
        };
        if ((mask & linux.IN.IGNORED) != 0) {
            return self.handleIgnored(wd, entry.path, entry.children);
        }
        if ((mask & (linux.IN.UNMOUNT | linux.IN.MOVE_SELF | linux.IN.Q_OVERFLOW)) != 0) {
            self.queue.lose(.rebuild);
            return .stop;
        }
        if ((mask & linux.IN.DELETE_SELF) != 0) {
            self.queue.push(.{ .subtree = entry.path });
            return .ok;
        }
        if ((mask & (linux.IN.ATTRIB | linux.IN.MODIFY)) != 0) {
            self.queue.push(.{ .path = entry.path });
        }
        return .ok;
    }

    fn handleIgnored(
        self: *Backend,
        wd: i32,
        path: []const u8,
        children: u32,
    ) Io.Cancelable!EventResult {
        if (children > 0) {
            self.queue.lose(.rebuild);
            return .stop;
        }
        if (!try self.pathIsMissing(path)) {
            self.queue.lose(.rebuild);
            return .stop;
        }
        if (!self.removeWatch(wd)) {
            self.queue.lose(.rebuild);
            return .stop;
        }
        return .ok;
    }

    fn handleNamedEvent(
        self: *Backend,
        wd: i32,
        mask: u32,
        name: []const u8,
    ) Io.Cancelable!EventResult {
        const lost_mask = linux.IN.IGNORED |
            linux.IN.Q_OVERFLOW |
            linux.IN.UNMOUNT |
            linux.IN.DELETE_SELF |
            linux.IN.MOVE_SELF;
        if ((mask & lost_mask) != 0) {
            self.queue.lose(.rebuild);
            return .stop;
        }
        const entry = self.watches.get(wd) orelse {
            self.queue.lose(.rebuild);
            return .stop;
        };
        const parent_path = entry.path;
        var path_buf: [posix.PATH_MAX]u8 = undefined;
        const target = joinPath(&path_buf, parent_path, name) catch {
            self.queue.lose(.rebuild);
            return .stop;
        };
        if ((mask & linux.IN.ISDIR) == 0) {
            self.queue.push(.{ .path = target });
            return .ok;
        }
        if ((mask & (linux.IN.CREATE | linux.IN.MOVED_TO)) != 0) {
            self.adoptPath(target) catch |err| {
                if (err == error.Canceled) return error.Canceled;
                self.queue.lose(.rebuild);
                return .stop;
            };
            self.queue.push(.{ .subtree = target });
            return .ok;
        }
        if ((mask & linux.IN.MOVED_FROM) != 0) {
            self.queue.lose(.rebuild);
            return .stop;
        }
        if ((mask & linux.IN.DELETE) != 0) {
            self.queue.push(.{ .subtree = target });
            return .ok;
        }
        self.queue.push(.{ .path = target });
        return .ok;
    }

    fn handlePairedRename(
        self: *Backend,
        from_wd: i32,
        old_name: []const u8,
        to_wd: i32,
        new_name: []const u8,
        move_self_wd: i32,
    ) Io.Cancelable!bool {
        const from_entry = self.watches.get(from_wd) orelse return false;
        const to_entry = self.watches.get(to_wd) orelse return false;
        var old_buf: [posix.PATH_MAX]u8 = undefined;
        var new_buf: [posix.PATH_MAX]u8 = undefined;
        const old_target = joinPath(&old_buf, from_entry.path, old_name) catch return false;
        const new_target = joinPath(&new_buf, to_entry.path, new_name) catch return false;
        if (pathIsWithin(new_target, old_target)) return false;
        const source_wd = self.paths.get(old_target) orelse return false;
        if (source_wd != move_self_wd) return false;
        const source = self.watches.get(source_wd) orelse return false;
        if (self.paths.get(new_target) != null) return false;

        const dest_fd = self.openRelativeOwned(new_target) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return false;
        };
        defer closeFd(dest_fd);
        const dest_identity = self.identityOfFd(dest_fd) catch |err| {
            if (err == error.Canceled) return error.Canceled;
            return false;
        };
        if (dest_identity.inode != source.inode or dest_identity.device != source.device) {
            return false;
        }
        if (!try self.pathIsMissing(old_target)) return false;
        if (from_wd != to_wd) {
            const old_parent = self.watches.getPtr(from_wd) orelse return false;
            if (old_parent.children == 0) return false;
            const new_parent = self.watches.getPtr(to_wd) orelse return false;
            if (new_parent.children >= self.max_dirs) return false;
        }
        if (source.children == 0) {
            const new_path = self.gpa.alloc(u8, new_target.len) catch return false;
            @memcpy(new_path, new_target);
            const entry = self.watches.getPtr(source_wd).?;
            const old_path = entry.path;
            assert(self.paths.remove(old_path));
            entry.path = new_path;
            self.paths.putAssumeCapacityNoClobber(new_path, source_wd);
            self.gpa.free(old_path);
        } else {
            var moved: std.ArrayList(RenamedWatch) = .empty;
            defer moved.deinit(self.gpa);
            var committed = false;
            defer {
                if (!committed) {
                    for (moved.items) |item| self.gpa.free(item.new_path);
                }
            }
            var iterator = self.watches.iterator();
            while (iterator.next()) |map_entry| {
                try self.io.checkCancel();
                const wd = map_entry.key_ptr.*;
                const entry_path = map_entry.value_ptr.path;
                if (!pathIsWithin(entry_path, old_target)) continue;
                const suffix = entry_path[old_target.len..];
                const new_len = new_target.len + suffix.len;
                if (new_len > posix.PATH_MAX) return false;
                const new_path = self.gpa.alloc(u8, new_len) catch return false;
                @memcpy(new_path[0..new_target.len], new_target);
                if (suffix.len > 0) @memcpy(new_path[new_target.len..], suffix);
                moved.append(self.gpa, .{
                    .wd = wd,
                    .new_path = new_path,
                }) catch {
                    self.gpa.free(new_path);
                    return false;
                };
            }
            for (moved.items) |item| {
                if (self.paths.get(item.new_path) != null) return false;
            }
            for (moved.items) |item| {
                const entry = self.watches.getPtr(item.wd).?;
                assert(self.paths.remove(entry.path));
            }
            for (moved.items) |item| {
                const entry = self.watches.getPtr(item.wd).?;
                const old_path = entry.path;
                entry.path = item.new_path;
                self.paths.putAssumeCapacityNoClobber(item.new_path, item.wd);
                self.gpa.free(old_path);
            }
            committed = true;
        }
        self.updateRenameParents(from_wd, to_wd);
        self.queue.push(.{ .subtree = old_target });
        self.queue.push(.{ .subtree = new_target });
        return true;
    }

    fn updateRenameParents(self: *Backend, from_wd: i32, to_wd: i32) void {
        if (from_wd == to_wd) return;
        self.watches.getPtr(from_wd).?.children -= 1;
        self.watches.getPtr(to_wd).?.children += 1;
    }

    fn pathIsWithin(path: []const u8, base: []const u8) bool {
        if (path.len < base.len) return false;
        if (!mem.eql(u8, path[0..base.len], base)) return false;
        if (path.len == base.len) return true;
        return path[base.len] == '/';
    }

    fn adoptPath(self: *Backend, rel: []const u8) InstallError!void {
        const fd = self.openRelativeOwned(rel) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.SymLinkLoop => return,
            else => return err,
        };
        defer closeFd(fd);
        try self.installOpenTree(fd, rel);
    }

    fn installOpenTree(
        self: *Backend,
        start_fd: posix.fd_t,
        start_rel: []const u8,
    ) InstallError!void {
        var pending: Pending = .empty;
        defer {
            for (pending.items) |item| self.gpa.free(item);
            pending.deinit(self.gpa);
        }
        const start_outcome = try self.addWatchForFd(start_fd, start_rel);
        if (start_outcome == .existing) return;
        try self.enumerateDir(start_fd, start_rel, &pending);
        while (pending.pop()) |rel| {
            defer self.gpa.free(rel);
            try self.io.checkCancel();
            const fd = self.openRelativeOwned(rel) catch |err| switch (err) {
                error.FileNotFound, error.NotDir, error.SymLinkLoop => continue,
                else => return err,
            };
            defer closeFd(fd);
            const child_outcome = try self.addWatchForFd(fd, rel);
            if (child_outcome == .existing) continue;
            try self.enumerateDir(fd, rel, &pending);
        }
    }

    fn addWatchForFd(self: *Backend, fd: posix.fd_t, rel: []const u8) InstallError!AddOutcome {
        assert(rel.len == 0 or rel[0] != '/');
        const identity = try self.identityOfFd(fd);
        if (self.paths.get(rel)) |existing_wd| {
            const existing = self.watches.get(existing_wd) orelse return error.WatchFailed;
            if (existing.inode == identity.inode and existing.device == identity.device) {
                return .existing;
            }
            return error.WatchFailed;
        }
        var parent_wd: ?i32 = null;
        if (rel.len > 0) {
            parent_wd = self.paths.get(parentPath(rel)) orelse return error.WatchFailed;
        }
        if (self.watches.count() >= @as(usize, self.max_dirs)) {
            return error.DirectoryBudgetExceeded;
        }
        const wd = try self.addWatchRaw(fd);
        if (self.watches.contains(wd)) return error.WatchFailed;
        const stored_path: []const u8 = if (rel.len == 0) "" else try self.gpa.dupe(u8, rel);
        errdefer if (stored_path.len > 0) self.gpa.free(stored_path);
        try self.watches.putNoClobber(self.gpa, wd, .{
            .path = stored_path,
            .inode = identity.inode,
            .device = identity.device,
            .children = 0,
        });
        errdefer _ = self.watches.remove(wd);
        try self.paths.putNoClobber(self.gpa, stored_path, wd);
        if (parent_wd) |pwd| {
            const parent = self.watches.getPtr(pwd) orelse {
                _ = self.paths.remove(stored_path);
                return error.WatchFailed;
            };
            assert(parent.children < self.max_dirs);
            parent.children += 1;
        }
        if (rel.len == 0) self.root_wd = wd;
        return .installed;
    }

    fn addWatchRaw(self: *Backend, fd: posix.fd_t) InstallError!i32 {
        var proc_buf: [32]u8 = undefined;
        const written = mem.print(&proc_buf, "/proc/self/fd/{d}", .{fd}) catch {
            return error.WatchFailed;
        };
        proc_buf[written.len] = 0;
        const proc_path: [*:0]const u8 = @ptrCast(&proc_buf);
        const rc = linux.inotify_add_watch(self.inotify_fd, proc_path, watch_mask);
        return switch (linux.errno(rc)) {
            .SUCCESS => @intCast(rc),
            .NOSPC => error.WatchLimitExceeded,
            .NOMEM => error.SystemResources,
            .ACCES => error.AccessDenied,
            .PERM => error.PermissionDenied,
            .NOENT => error.ProcFdUnavailable,
            .NOTDIR => error.NotDir,
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            .NAMETOOLONG => error.NameTooLong,
            else => error.WatchFailed,
        };
    }

    fn identityOfFd(self: *const Backend, fd: posix.fd_t) InstallError!Identity {
        var info: linux.Statx = undefined;
        const request: linux.STATX = .{ .INO = true, .MODE = true };
        while (true) {
            const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, request, &info);
            switch (linux.errno(rc)) {
                .SUCCESS => break,
                .INTR => try self.io.checkCancel(),
                else => return error.WatchFailed,
            }
        }
        if (!info.mask.INO) return error.WatchFailed;
        return .{
            .inode = info.ino,
            .device = (@as(u64, info.dev_major) << 32) | @as(u64, info.dev_minor),
        };
    }

    fn openRelativeOwned(self: *const Backend, rel: []const u8) InstallError!posix.fd_t {
        assert(rel.len > 0);
        var current = self.root_fd;
        var owned = false;
        var components = mem.splitScalar(u8, rel, '/');
        while (components.next()) |component| {
            if (component.len == 0 or mem.eql(u8, component, ".") or mem.eql(u8, component, "..")) {
                if (owned) closeFd(current);
                return error.WatchFailed;
            }
            const next_fd = self.openComponent(current, component) catch |err| {
                if (owned) closeFd(current);
                return err;
            };
            if (owned) closeFd(current);
            current = next_fd;
            owned = true;
        }
        return current;
    }

    fn openComponent(
        self: *const Backend,
        parent: posix.fd_t,
        name: []const u8,
    ) InstallError!posix.fd_t {
        if (name.len == 0 or name.len > posix.NAME_MAX) return error.NameTooLong;
        var name_buf: [posix.NAME_MAX + 1]u8 = undefined;
        @memcpy(name_buf[0..name.len], name);
        name_buf[name.len] = 0;
        const name_z: [*:0]const u8 = @ptrCast(&name_buf);
        while (true) {
            try self.io.checkCancel();
            const rc = linux.openat(parent, name_z, open_dir_flags, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => return @intCast(rc),
                .INTR => continue,
                .ACCES => return error.AccessDenied,
                .PERM => return error.PermissionDenied,
                .NOENT => return error.FileNotFound,
                .NOTDIR => return error.NotDir,
                .LOOP => return error.SymLinkLoop,
                .MFILE => return error.ProcessFdQuotaExceeded,
                .NFILE => return error.SystemFdQuotaExceeded,
                .NOMEM => return error.SystemResources,
                .NAMETOOLONG => return error.NameTooLong,
                else => return error.WatchFailed,
            }
        }
    }

    fn enumerateDir(
        self: *Backend,
        fd: posix.fd_t,
        rel: []const u8,
        pending: *Pending,
    ) InstallError!void {
        const seek_rc = linux.lseek(fd, 0, linux.SEEK.SET);
        if (linux.errno(seek_rc) != .SUCCESS) return error.WatchFailed;
        var dir_buf: [dir_buffer_size]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            try self.io.checkCancel();
            const rc = linux.getdents64(fd, dir_buf[0..].ptr, dir_buffer_size);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .NOMEM => return error.SystemResources,
                .NOTDIR => return error.NotDir,
                else => return error.WatchFailed,
            }
            const count: usize = rc;
            if (count == 0) break;
            if (count > dir_buf.len) return error.WatchFailed;
            var offset: usize = 0;
            while (offset < count) {
                offset = try self.parseDirent(fd, dir_buf[0..count], offset, rel, pending);
            }
        }
    }

    fn parseDirent(
        self: *Backend,
        fd: posix.fd_t,
        bytes: []const u8,
        offset: usize,
        rel: []const u8,
        pending: *Pending,
    ) InstallError!usize {
        const header_size = @offsetOf(linux.dirent64, "name");
        if (bytes.len - offset < header_size) return error.WatchFailed;
        const record = bytes[offset..];
        const dent: *align(1) const linux.dirent64 = @ptrCast(record.ptr);
        const record_len: usize = dent.reclen;
        if (record_len <= header_size) return error.WatchFailed;
        if (record_len > record.len) return error.WatchFailed;
        const name_field = record[header_size..record_len];
        const name = parseDirentName(name_field) orelse return error.WatchFailed;
        if (mem.eql(u8, name, ".") or mem.eql(u8, name, "..")) return offset + record_len;
        switch (dent.type) {
            linux.DT.DIR => try self.enqueueChild(rel, name, pending),
            linux.DT.UNKNOWN => {
                const name_z: [*:0]const u8 = @ptrCast(name_field.ptr);
                if (try self.isDirectoryNamed(fd, name_z)) {
                    try self.enqueueChild(rel, name, pending);
                }
            },
            else => {},
        }
        return offset + record_len;
    }

    fn parseDirentName(field: []const u8) ?[]const u8 {
        const nul_index = mem.findScalar(u8, field, 0) orelse return null;
        if (nul_index == 0 or nul_index > posix.NAME_MAX) return null;
        const name = field[0..nul_index];
        if (mem.findScalar(u8, name, '/') != null) return null;
        return name;
    }

    fn isDirectoryNamed(
        self: *const Backend,
        fd: posix.fd_t,
        name_z: [*:0]const u8,
    ) InstallError!bool {
        var info: linux.Statx = undefined;
        const request: linux.STATX = .{ .TYPE = true, .MODE = true };
        while (true) {
            try self.io.checkCancel();
            const rc = linux.statx(
                fd,
                name_z,
                linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT,
                request,
                &info,
            );
            switch (linux.errno(rc)) {
                .SUCCESS => return linux.S.ISDIR(info.mode),
                .INTR => continue,
                .NOENT, .NOTDIR => return false,
                else => return error.WatchFailed,
            }
        }
    }

    fn enqueueChild(
        self: *Backend,
        rel: []const u8,
        name: []const u8,
        pending: *Pending,
    ) InstallError!void {
        const used = self.watches.count() + pending.items.len;
        if (used >= @as(usize, self.max_dirs)) return error.DirectoryBudgetExceeded;
        var path_buf: [posix.PATH_MAX]u8 = undefined;
        const child = try joinPath(&path_buf, rel, name);
        const owned = try self.gpa.dupe(u8, child);
        errdefer self.gpa.free(owned);
        try pending.append(self.gpa, owned);
    }

    fn joinPath(buf: []u8, parent: []const u8, name: []const u8) error{NameTooLong}![]const u8 {
        if (name.len == 0) return error.NameTooLong;
        if (parent.len == 0) {
            if (name.len > buf.len) return error.NameTooLong;
            @memcpy(buf[0..name.len], name);
            return buf[0..name.len];
        }
        const needed = parent.len + 1 + name.len;
        if (needed > buf.len) return error.NameTooLong;
        @memcpy(buf[0..parent.len], parent);
        buf[parent.len] = '/';
        @memcpy(buf[parent.len + 1 ..][0..name.len], name);
        return buf[0..needed];
    }

    fn pathIsMissing(self: *const Backend, rel: []const u8) Io.Cancelable!bool {
        if (rel.len == 0) return false;
        const fd = self.openRelativeOwned(rel) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return true,
            else => return false,
        };
        closeFd(fd);
        return false;
    }

    fn parentPath(path: []const u8) []const u8 {
        assert(path.len > 0);
        const slash = mem.findScalarLast(u8, path, '/') orelse return "";
        return path[0..slash];
    }

    fn removeWatch(self: *Backend, wd: i32) bool {
        const removed = self.watches.fetchRemove(wd) orelse return false;
        _ = self.paths.remove(removed.value.path);
        const path = removed.value.path;
        if (path.len == 0) return false;
        defer self.gpa.free(path);
        const parent_wd = self.paths.get(parentPath(path)) orelse return false;
        const parent = self.watches.getPtr(parent_wd) orelse return false;
        if (parent.children == 0) return false;
        parent.children -= 1;
        return true;
    }

    fn freeWatches(self: *Backend) void {
        var iterator = self.watches.iterator();
        while (iterator.next()) |entry| {
            const path = entry.value_ptr.path;
            if (path.len > 0) self.gpa.free(path);
        }
        self.watches.deinit(self.gpa);
        self.paths.deinit(self.gpa);
    }

    fn closeFd(fd: posix.fd_t) void {
        _ = linux.close(fd);
    }
};

const testing = std.testing;

fn testOptions(max_dirs: u32) core.Options {
    return .{ .max_dirs = max_dirs, .max_changes = 64, .max_bytes = 4096 };
}

const Seen = struct {
    paths: std.ArrayList([]u8) = .empty,
    subtrees: std.ArrayList([]u8) = .empty,
    rescan: bool = false,
    rebuild: bool = false,
    root_changed: bool = false,

    fn deinit(self: *Seen) void {
        for (self.paths.items) |path| testing.allocator.free(path);
        for (self.subtrees.items) |subtree| testing.allocator.free(subtree);
        self.paths.deinit(testing.allocator);
        self.subtrees.deinit(testing.allocator);
        self.* = undefined;
    }

    fn hasPath(self: *const Seen, expected: []const u8) bool {
        for (self.paths.items) |path| {
            if (mem.eql(u8, path, expected)) return true;
        }
        return false;
    }

    fn hasSubtree(self: *const Seen, expected: []const u8) bool {
        for (self.subtrees.items) |subtree| {
            if (mem.eql(u8, subtree, expected)) return true;
        }
        return false;
    }

    fn isEmpty(self: *const Seen) bool {
        return !self.rescan and !self.rebuild and !self.root_changed and
            self.paths.items.len == 0 and self.subtrees.items.len == 0;
    }
};

fn drain(backend: *Backend, seen: *Seen) !void {
    while (try backend.next()) |batch| {
        switch (batch) {
            .changes => |changes| for (changes) |change| switch (change) {
                .path => |path| {
                    const copy = try testing.allocator.dupe(u8, path);
                    errdefer testing.allocator.free(copy);
                    try seen.paths.append(testing.allocator, copy);
                },
                .subtree => |subtree| {
                    const copy = try testing.allocator.dupe(u8, subtree);
                    errdefer testing.allocator.free(copy);
                    try seen.subtrees.append(testing.allocator, copy);
                },
            },
            .rescan => seen.rescan = true,
            .rebuild => {
                seen.rebuild = true;
                break;
            },
            .root_changed => {
                seen.root_changed = true;
                break;
            },
        }
    }
}

fn expectDrained(backend: *Backend) !void {
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(backend, &seen);
    try testing.expect(seen.isEmpty());
}

fn expectHasPath(backend: *Backend, expected: []const u8) !void {
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(backend, &seen);
    try testing.expect(!seen.rebuild);
    try testing.expect(!seen.root_changed);
    try testing.expect(seen.hasPath(expected));
}

fn expectHasSubtree(backend: *Backend, expected: []const u8) !void {
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(backend, &seen);
    try testing.expect(!seen.rebuild);
    try testing.expect(!seen.root_changed);
    try testing.expect(seen.hasSubtree(expected));
}

// IN_DELETE on the parent can precede IN_IGNORED on the child. The kernel
// can keep the inode alive until another process drops its last reference.
fn awaitRetirement(backend: *Backend, path: []const u8) !void {
    var fds = [_]posix.pollfd{.{
        .fd = backend.readinessFd(),
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    for (0..64) |_| {
        if (!backend.paths.contains(path)) return;
        if (try posix.poll(&fds, 1000) == 0) return error.WatchNotRetired;
        var seen: Seen = .{};
        defer seen.deinit();
        try drain(backend, &seen);
        try testing.expect(!seen.rebuild and !seen.root_changed);
    }
    return error.WatchNotRetired;
}

fn openFdCount() !usize {
    var dir: Io.Dir = try .openDirAbsolute(testing.io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(testing.io);
    var iterator = dir.iterate();
    var count: usize = 0;
    while (try iterator.next(testing.io)) |_| count += 1;
    return count;
}

fn writeTestRecord(
    buf: []u8,
    offset: usize,
    wd: i32,
    mask: u32,
    cookie: u32,
    name: []const u8,
) usize {
    const header_bytes = @sizeOf(linux.inotify_event);
    const padded: usize = if (name.len == 0)
        0
    else
        (name.len + 1 + 3) & ~@as(usize, 3);
    const end = offset + header_bytes + padded;
    assert(end <= buf.len);
    mem.writeInt(u32, buf[offset..][0..4], @bitCast(wd), .native);
    mem.writeInt(u32, buf[offset + 4 ..][0..4], mask, .native);
    mem.writeInt(u32, buf[offset + 8 ..][0..4], cookie, .native);
    mem.writeInt(u32, buf[offset + 12 ..][0..4], @intCast(padded), .native);
    @memset(buf[offset + header_bytes .. end], 0);
    if (name.len > 0) @memcpy(buf[offset + header_bytes ..][0..name.len], name);
    return end;
}

test "file hints, path rename, and readable poll fd" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.writeFile(io, .{ .sub_path = "root/a", .data = "one" });
    var poll_fds = [_]posix.pollfd{.{
        .fd = backend.readinessFd(),
        .events = posix.POLL.IN,
        .revents = 0,
    }};
    try testing.expectEqual(@as(usize, 1), try posix.poll(&poll_fds, 0));
    try expectHasPath(&backend, "a");
    try testing.expectEqual(@as(usize, 0), try posix.poll(&poll_fds, 0));

    try tmp.dir.rename("root/a", tmp.dir, "root/b", io);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(seen.hasPath("a"));
    try testing.expect(seen.hasPath("b"));

    try tmp.dir.deleteFile(io, "root/b");
    try expectHasPath(&backend, "b");
}

test "new directory installs its watch before the subtree hint" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.createDir(io, "root/sub", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/sub/before", .data = "x" });
    try expectHasSubtree(&backend, "sub");

    try tmp.dir.writeFile(io, .{ .sub_path = "root/sub/after", .data = "y" });
    try expectHasPath(&backend, "sub/after");

    try tmp.dir.createDir(io, "root/deep", .default_dir);
    try tmp.dir.createDir(io, "root/deep/child", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/deep/child/pre", .data = "z" });
    try expectHasSubtree(&backend, "deep");

    try tmp.dir.writeFile(io, .{ .sub_path = "root/deep/child/post", .data = "w" });
    try expectHasPath(&backend, "deep/child/post");
}

test "moved-in populated subtree is adopted before its hint" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "outside", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/inside", .data = "x" });
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("outside", tmp.dir, "root/moved", io);
    try expectHasSubtree(&backend, "moved");

    try tmp.dir.writeFile(io, .{ .sub_path = "root/moved/after", .data = "y" });
    try expectHasPath(&backend, "moved/after");
}

test "normal directory delete cleans watches and allows recreation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/leaf", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.deleteDir(io, "root/leaf");
    try expectHasSubtree(&backend, "leaf");
    try awaitRetirement(&backend, "leaf");

    try tmp.dir.createDir(io, "root/leaf", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/leaf/pre", .data = "x" });
    try expectHasSubtree(&backend, "leaf");

    try tmp.dir.writeFile(io, .{ .sub_path = "root/leaf/after", .data = "y" });
    try expectHasPath(&backend, "leaf/after");
}

test "mass deletion prunes watches and keeps the budget available" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    const leaf_count: u32 = 32;
    var name_buf: [16]u8 = undefined;
    var index: u32 = 0;
    while (index < leaf_count) : (index += 1) {
        const rel = try mem.print(&name_buf, "root/l{d}", .{index});
        try tmp.dir.createDir(io, rel, .default_dir);
    }
    try tmp.dir.createDir(io, "root/nested", .default_dir);
    try tmp.dir.createDir(io, "root/nested/child", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    const options: core.Options = .{
        .max_dirs = 35,
        .max_changes = 128,
        .max_bytes = 8192,
    };
    var backend: Backend = try .init(testing.allocator, io, root, "/", options);
    defer backend.deinit();
    try expectDrained(&backend);

    index = 0;
    while (index < leaf_count) : (index += 1) {
        const rel = try mem.print(&name_buf, "root/l{d}", .{index});
        try tmp.dir.deleteDir(io, rel);
    }
    try tmp.dir.deleteDir(io, "root/nested/child");
    try expectHasSubtree(&backend, "nested/child");
    try awaitRetirement(&backend, "nested/child");
    try tmp.dir.deleteDir(io, "root/nested");
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(!seen.rebuild);
    try testing.expect(!seen.root_changed);
    try testing.expect(seen.hasSubtree("nested"));
    try awaitRetirement(&backend, "nested");
    for (0..leaf_count) |i| {
        try awaitRetirement(&backend, try mem.print(&name_buf, "l{d}", .{i}));
    }

    index = 0;
    while (index < leaf_count) : (index += 1) {
        const rel = try mem.print(&name_buf, "root/l{d}", .{index});
        try tmp.dir.createDir(io, rel, .default_dir);
    }
    try tmp.dir.createDir(io, "root/nested", .default_dir);
    try tmp.dir.createDir(io, "root/nested/child", .default_dir);
    var recreated: Seen = .{};
    defer recreated.deinit();
    try drain(&backend, &recreated);
    try testing.expect(!recreated.rebuild);
    try testing.expect(!recreated.root_changed);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/nested/child/after", .data = "x" });
    try expectHasPath(&backend, "nested/child/after");
}

test "repeated adoption is idempotent at the directory budget" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/sub", .default_dir);
    try tmp.dir.createDir(io, "root/sub/leaf", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(3));
    defer backend.deinit();
    try expectDrained(&backend);

    try backend.adoptPath("sub");
    try backend.adoptPath("sub");
    try testing.expect(!backend.queue.pending());

    try tmp.dir.deleteDir(io, "root/sub/leaf");
    try expectHasSubtree(&backend, "sub/leaf");
    try awaitRetirement(&backend, "sub/leaf");
    try tmp.dir.deleteDir(io, "root/sub");
    try expectHasSubtree(&backend, "sub");
    try awaitRetirement(&backend, "sub");

    try tmp.dir.createDir(io, "root/sub", .default_dir);
    try tmp.dir.createDir(io, "root/sub/leaf", .default_dir);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(!seen.rebuild);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/sub/leaf/after", .data = "x" });
    try expectHasPath(&backend, "sub/leaf/after");
}

test "ignored watch on a present directory latches rebuild" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/leaf", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    const leaf_wd = backend.paths.get("leaf") orelse return error.TestUnexpectedResult;
    try testing.expect(try backend.handleSelfEvent(leaf_wd, linux.IN.IGNORED) == .stop);
    try testing.expect(backend.queue.take().? == .rebuild);
}

test "ignored watch with watched descendants latches rebuild" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/parent", .default_dir);
    try tmp.dir.createDir(io, "root/parent/child", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    const parent_wd = backend.paths.get("parent") orelse return error.TestUnexpectedResult;
    try tmp.dir.rename("root/parent", tmp.dir, "moved", io);
    try testing.expect(try backend.handleSelfEvent(parent_wd, linux.IN.IGNORED) == .stop);
    try testing.expect(backend.queue.take().? == .rebuild);
}

test "vanished adoption target leaves no watch or descriptor" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/child", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    const baseline = try openFdCount();

    try testing.expectError(
        error.DirectoryBudgetExceeded,
        Backend.init(testing.allocator, io, root, "/", testOptions(1)),
    );
    try testing.expectEqual(baseline, try openFdCount());

    {
        var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
        defer backend.deinit();
        try expectDrained(&backend);
        try testing.expectEqual(baseline + 1, try openFdCount());

        try backend.adoptPath("missing");
        try tmp.dir.writeFile(io, .{ .sub_path = "root/file", .data = "x" });
        try backend.adoptPath("file");
        try testing.expect(!backend.queue.pending());
        try testing.expectEqual(baseline + 1, try openFdCount());
        try testing.expect(
            try backend.handleNamedEvent(
                backend.root_wd,
                linux.IN.CREATE | linux.IN.ISDIR,
                "ghost",
            ) == .ok,
        );
        const ghost_batch = backend.queue.take() orelse return error.TestUnexpectedResult;
        switch (ghost_batch) {
            .changes => |changes| {
                try testing.expectEqual(@as(usize, 1), changes.len);
                switch (changes[0]) {
                    .subtree => |subtree| try testing.expectEqualStrings("ghost", subtree),
                    .path => return error.TestUnexpectedResult,
                }
            },
            else => return error.TestUnexpectedResult,
        }
        try testing.expectEqual(baseline + 1, try openFdCount());

        try tmp.dir.createDir(io, "root/deep", .default_dir);
        try tmp.dir.createDir(io, "root/deep/child", .default_dir);
        try expectHasSubtree(&backend, "deep");
        try testing.expectEqual(baseline + 1, try openFdCount());
    }
    try testing.expectEqual(baseline, try openFdCount());
}

test "paired in-tree directory rename keeps nested watches on the new path" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/a", .default_dir);
    try tmp.dir.createDir(io, "root/a/sub", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("root/a", tmp.dir, "root/b", io);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(!seen.rebuild);
    try testing.expect(!seen.root_changed);
    try testing.expect(seen.hasSubtree("a"));
    try testing.expect(seen.hasSubtree("b"));

    try tmp.dir.writeFile(io, .{ .sub_path = "root/b/sub/after", .data = "x" });
    try expectHasPath(&backend, "b/sub/after");
    try tmp.dir.writeFile(io, .{ .sub_path = "root/b/top", .data = "y" });
    try expectHasPath(&backend, "b/top");

    try tmp.dir.createDir(io, "root/a", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/a/fresh", .data = "z" });
    var recreated: Seen = .{};
    defer recreated.deinit();
    try drain(&backend, &recreated);
    try testing.expect(!recreated.rebuild);
    try testing.expect(recreated.hasSubtree("a"));
    try tmp.dir.writeFile(io, .{ .sub_path = "root/a/after", .data = "w" });
    try expectHasPath(&backend, "a/after");
}

test "leaf paired directory rename keeps its watch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/leaf", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("root/leaf", tmp.dir, "root/moved", io);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(!seen.rebuild);
    try testing.expect(seen.hasSubtree("leaf"));
    try testing.expect(seen.hasSubtree("moved"));

    try tmp.dir.writeFile(io, .{ .sub_path = "root/moved/file", .data = "x" });
    try expectHasPath(&backend, "moved/file");
    try tmp.dir.deleteFile(io, "root/moved/file");
    try tmp.dir.deleteDir(io, "root/moved");
    try expectHasSubtree(&backend, "moved");
}

test "paired rename rejects when the old path already exists" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/a", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("root/a", tmp.dir, "root/b", io);
    try tmp.dir.createDir(io, "root/a", .default_dir);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(seen.rebuild);
}

test "cross-parent paired rename moves watches and parent counts" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/p", .default_dir);
    try tmp.dir.createDir(io, "root/q", .default_dir);
    try tmp.dir.createDir(io, "root/p/x", .default_dir);
    try tmp.dir.createDir(io, "root/p/x/child", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("root/p/x", tmp.dir, "root/q/y", io);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(!seen.rebuild);
    try testing.expect(seen.hasSubtree("p/x"));
    try testing.expect(seen.hasSubtree("q/y"));

    try tmp.dir.writeFile(io, .{ .sub_path = "root/q/y/child/after", .data = "x" });
    try expectHasPath(&backend, "q/y/child/after");
    try tmp.dir.deleteFile(io, "root/q/y/child/after");

    try tmp.dir.deleteDir(io, "root/p");
    try expectHasSubtree(&backend, "p");
    try tmp.dir.deleteDir(io, "root/q/y/child");
    try expectHasSubtree(&backend, "q/y/child");
    try awaitRetirement(&backend, "q/y/child");
    try tmp.dir.deleteDir(io, "root/q/y");
    try expectHasSubtree(&backend, "q/y");
    try awaitRetirement(&backend, "q/y");

    try tmp.dir.createDir(io, "root/q/y", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "root/q/y/fresh", .data = "y" });
    var recreated: Seen = .{};
    defer recreated.deinit();
    try drain(&backend, &recreated);
    try testing.expect(!recreated.rebuild);
    try testing.expect(recreated.hasSubtree("q/y"));
    try tmp.dir.writeFile(io, .{ .sub_path = "root/q/y/after", .data = "z" });
    try expectHasPath(&backend, "q/y/after");
}

test "directory move out of tree still latches rebuild" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/a", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("root/a", tmp.dir, "outside", io);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(seen.rebuild);
}

test "stale paired rename latches rebuild after destination moves again" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/a", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("root/a", tmp.dir, "root/b", io);
    try tmp.dir.rename("root/b", tmp.dir, "root/c", io);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(seen.rebuild);
}

test "directory replace and exchange latch rebuild" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/src", .default_dir);
    try tmp.dir.createDir(io, "root/dst", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    {
        var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
        defer backend.deinit();
        try expectDrained(&backend);

        try tmp.dir.rename("root/src", tmp.dir, "root/dst", io);
        var seen: Seen = .{};
        defer seen.deinit();
        try drain(&backend, &seen);
        try testing.expect(seen.rebuild);
    }

    try tmp.dir.createDir(io, "root/e1", .default_dir);
    try tmp.dir.createDir(io, "root/e2", .default_dir);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);
    const rc = linux.renameat2(
        root.handle,
        "e1",
        root.handle,
        "e2",
        .{ .EXCHANGE = true },
    );
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    var exchanged: Seen = .{};
    defer exchanged.deinit();
    try drain(&backend, &exchanged);
    try testing.expect(exchanged.rebuild);
}

test "malformed paired records and unmatched MOVE_SELF fail closed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/a", .default_dir);
    try tmp.dir.createDir(io, "root/b", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    const Fault = enum { split, cookie, wrong_watch, interleaved, unmatched, none };
    for (std.enums.values(Fault)) |fault| {
        var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
        defer backend.deinit();
        // Make the identity checks succeed so only the altered record can
        // cause a rebuild. The final case is the unaltered positive control.
        try root.rename("a", root, "dest", io);
        const source = backend.paths.get(if (fault == .wrong_watch) "b" else "a").?;
        const wd = backend.root_wd;
        var buf: [256]u8 = undefined;
        var n: usize = 0;
        if (fault != .unmatched) {
            n = writeTestRecord(&buf, n, wd, moved_from_dir_mask, 7, "a");
            if (fault == .interleaved) n = writeTestRecord(&buf, n, wd, linux.IN.CREATE, 0, "f");
            const cookie: u32 = if (fault == .cookie) 8 else 7;
            n = writeTestRecord(&buf, n, wd, moved_to_dir_mask, cookie, "dest");
        }
        if (fault != .split) n = writeTestRecord(&buf, n, source, linux.IN.MOVE_SELF, 0, "");
        const result = try backend.processBuffer(buf[0..n]);
        if (fault == .none) {
            try testing.expect(result == .ok);
            try testing.expect(backend.queue.take().? == .changes);
        } else {
            try testing.expect(result == .stop);
            try testing.expect(backend.queue.take().? == .rebuild);
        }
        try root.rename("dest", root, "a", io);
    }
}

test "root self loss is terminal root_changed" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.rename("root", tmp.dir, "moved", io);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(seen.root_changed);
    try testing.expect(!seen.rebuild);
}

test "max_dirs budget rejects without leaking a watcher" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    try tmp.dir.createDir(io, "root/one", .default_dir);
    try tmp.dir.createDir(io, "root/one/two", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);

    try testing.expectError(
        error.DirectoryBudgetExceeded,
        Backend.init(testing.allocator, io, root, "/", testOptions(2)),
    );
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(3));
    defer backend.deinit();
    try expectDrained(&backend);
}

test "application queue overflow is rescan, not rebuild" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    const options: core.Options = .{ .max_dirs = 8, .max_changes = 1, .max_bytes = 4 };
    var backend: Backend = try .init(testing.allocator, io, root, "/", options);
    defer backend.deinit();
    try expectDrained(&backend);

    try tmp.dir.writeFile(io, .{ .sub_path = "root/a", .data = "one" });
    try tmp.dir.writeFile(io, .{ .sub_path = "root/b", .data = "two" });
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(seen.rescan);
    try testing.expect(!seen.rebuild);
}

test "malformed and overflow records latch rebuild" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "root", .default_dir);
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    {
        var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
        defer backend.deinit();
        try expectDrained(&backend);

        var truncated: [8]u8 = @splat(0);
        try testing.expect(try backend.processBuffer(&truncated) == .stop);
        try testing.expect(backend.queue.take().? == .rebuild);
    }
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(8));
    defer backend.deinit();
    try expectDrained(&backend);

    var overflow: [16]u8 = @splat(0);
    mem.writeInt(u32, overflow[0..4], @bitCast(@as(i32, -1)), .native);
    mem.writeInt(u32, overflow[4..8], linux.IN.Q_OVERFLOW, .native);
    mem.writeInt(u32, overflow[12..16], 0, .native);
    try testing.expect(try backend.processBuffer(&overflow) == .stop);
    try testing.expect(backend.queue.take().? == .rebuild);
}

test "a burst of small file changes fits in default batches without a scan" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var backend: Backend = try .init(testing.allocator, io, tmp.dir, "/", .default);
    defer backend.deinit();
    // Exercise short records with alternating names so the kernel cannot
    // combine adjacent writes to the same file.
    for (0..600) |i| {
        try tmp.dir.writeFile(io, .{ .sub_path = if (i % 2 == 0) "a" else "b", .data = "x" });
    }
    var hints: usize = 0;
    while (try backend.next()) |batch| {
        if (batch != .changes) return error.UnexpectedLoss;
        hints += batch.changes.len;
    }
    try testing.expect(hints >= 2);
}

test "an internal symlink never admits the target, even after a directory swap" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "root");
    try tmp.dir.createDirPath(io, "outside/deep");
    try tmp.dir.symLink(io, "../outside", "root/link", .{});
    var root = try tmp.dir.openDir(io, "root", .{ .iterate = true });
    defer root.close(io);
    var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(1));
    defer backend.deinit();

    // The CREATE record describes a directory, but by the time the consumer
    // opens it the name refers to a symlink. Only the root fits the budget.
    try root.createDir(io, "swap", .default_dir);
    try root.deleteDir(io, "swap");
    try root.symLink(io, "../outside", "swap", .{});
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    try testing.expect(seen.hasSubtree("swap"));
    try testing.expect(!seen.rebuild and !seen.rescan and !seen.root_changed);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/deep/file", .data = "ignored" });
    try expectDrained(&backend);
}

test "cancellation releases partial registration and invalidates partial adoption" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "a/b/c");
    const root = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer root.close(io);
    const fd_count = try openFdCount();
    const Stop = struct {
        const Self = @This();
        remaining: usize,

        fn check(context: ?*anyopaque) Io.Cancelable!void {
            const stop: *Self = @ptrCast(@alignCast(context.?));
            if (stop.remaining == 0) return error.Canceled;
            stop.remaining -= 1;
        }
    };
    var stop: Stop = .{ .remaining = 3 };
    var table = io.vtable.*;
    table.checkCancel = Stop.check;
    const controlled: Io = .{ .vtable = &table, .userdata = &stop };
    try testing.expectError(
        error.Canceled,
        Backend.init(testing.allocator, controlled, root, "/", testOptions(32)),
    );
    try testing.expectEqual(fd_count, try openFdCount());
    {
        var backend: Backend = try .init(testing.allocator, io, root, "/", testOptions(32));
        defer backend.deinit();
        try root.createDirPath(io, "new/sub/child");
        stop.remaining = 3;
        backend.io = controlled;
        try testing.expectError(error.Canceled, backend.next());
        try testing.expect((try backend.next()).? == .rebuild);
    }
    try testing.expectEqual(fd_count, try openFdCount());
}

test "recreation while a deleted directory is still open cannot inherit its watch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "leaf", .default_dir);
    const held = try tmp.dir.openDir(io, "leaf", .{ .iterate = true });
    defer held.close(io);
    var backend: Backend = try .init(testing.allocator, io, tmp.dir, "/", testOptions(2));
    defer backend.deinit();
    try tmp.dir.deleteDir(io, "leaf");
    try expectHasSubtree(&backend, "leaf");
    try tmp.dir.createDir(io, "leaf", .default_dir);
    var seen: Seen = .{};
    defer seen.deinit();
    try drain(&backend, &seen);
    if (seen.rebuild) return;
    // If the filesystem retired the watch immediately, prove fresh coverage.
    try tmp.dir.writeFile(io, .{ .sub_path = "leaf/new", .data = "x" });
    try expectHasPath(&backend, "leaf/new");
}
