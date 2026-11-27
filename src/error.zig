const std = @import("std");
const Allocator = std.mem.Allocator;

const FileTable = @import("FileTable.zig");
const FileHandle = FileTable.Handle;

const Lex_Error = @import("lex.zig").LexError;
const Parse_Error = @import("parse.zig").ParseError;
const Sema_Error = @import("Sema/Sema.zig").SemaError;

pub const ErrorType = union(enum(u8)) {
    LexError: Lex_Error = 1,
    ParseError: Parse_Error = 2,
    SemaError: Sema_Error = 3,
};

pub const Note = struct {
    message: []const u8,
    start: usize,
    end: usize,
};

pub const Error = struct {
    message: []const u8,
    kind: ErrorType,
    start: usize,
    end: usize,
    severity: Severity = .err,
    note: ?Note = null,
    help: ?[]const u8 = null,
};

pub const Severity = enum {
    warn,
    err,
    /// do not make errors have this! this is only used inside render() for error notes!
    note,
};

const RED = "\x1b[1;31m";
const YELLOW = "\x1b[1;33m";
const BLUE = "\x1b[1;34m";
const CYAN = "\x1b[36m";
const DIM = "\x1b[2m";
const BOLD = "\x1b[1m";
const RESET = "\x1b[0m";

pub const ErrorLogger = struct {
    allocator: Allocator,
    errors: std.ArrayList(Error),
    file_table: *const FileTable,
    file: FileHandle,

    pub fn init(allocator: Allocator, file_table: *const FileTable, file: FileHandle) ErrorLogger {
        return .{
            .allocator = allocator,
            .errors = .empty,
            .file_table = file_table,
            .file = file,
        };
    }

    pub fn add(self: *ErrorLogger, err: Error) !void {
        try self.errors.append(self.allocator, err);
    }

    fn writeErr(writer: *std.Io.Writer, kind: ErrorType) !void {
        const _1: u16 = @intCast(@backingInt(kind));
        const _2: u16 = @intCast(switch (kind) {
            .LexError => |e| @backingInt(e),
            .ParseError => |e| @backingInt(e),
            .SemaError => |e| @backingInt(e),
        });

        try writer.print("E{d}", .{_1 * 255 + _2});
    }

    pub fn dump(self: *ErrorLogger, allocator: std.mem.Allocator, writer: *std.Io.Writer) !bool {
        defer self.errors.deinit(allocator);
        if (self.errors.items.len == 0) return false;

        var errored = false;

        for (self.errors.items, 0..) |err, idx| {
            std.debug.assert(err.severity != .note); // you never know

            const source = self.file_table.getSource(self.file);
            const path = self.file_table.getPath(self.file);
            if (idx > 0)
                try writer.print("\n", .{});

            render(
                writer,
                source,
                path,
                err.severity,
                err.message,
                err.start,
                err.end,
                err.kind,
            ) catch {
                try writer.print("{s}error{s}: {s} (could not render snippet)\n", .{ RED, RESET, err.message });
            };
            if (err.note) |n| {
                render(
                    writer,
                    source,
                    path,
                    .note,
                    n.message,
                    n.start,
                    n.end,
                    null,
                ) catch {};
            }
            if (err.help) |h| {
                renderHelp(writer, h) catch {};
            }

            if (err.severity == .err)
                errored = true;
        }
        try writer.writeByte('\n');
        try writer.flush();
        return errored;
    }

    fn render(
        writer: *std.Io.Writer,
        source: []const u8,
        path: []const u8,
        severity: Severity,
        message: []const u8,
        start: usize,
        end: usize,
        err: ?ErrorType,
    ) !void {
        const s = @min(start, source.len);
        var e = @min(end, source.len);
        if (e <= s) e = @min(s + 1, source.len);

        var line_start = s;
        while (line_start > 0 and source[line_start - 1] != '\n') : (line_start -= 1) {}

        var line_end = s;
        while (line_end < source.len and source[line_end] != '\n') : (line_end += 1) {}

        var line: usize = 1;
        for (source[0..line_start]) |c| {
            if (c == '\n') line += 1;
        }
        const col = s - line_start + 1;

        var color: []const u8 = "\x1b[31m"; // red

        switch (severity) {
            .err => {
                try writer.print(
                    "{s}{s}{s}:\n{s}error{s}{s}[",
                    .{
                        DIM,
                        path,
                        RESET,
                        // :\n
                        RED,
                        RESET,
                        DIM,
                    },
                );
                std.debug.assert(err != null); // just in case
                try writeErr(writer, err.?);
                try writer.print(
                    "]{s}: {s}\n",
                    .{
                        RESET,
                        message,
                    },
                );
            },
            .note => {
                try writer.print("\n{s}note{s}: {s}\n", .{ BLUE, RESET, message });
                color = BLUE;
            },
            .warn => {
                try writer.print(
                    "{s}{s}{s}:\n{s}warning{s}{s}[",
                    .{
                        DIM,
                        path,
                        RESET,
                        // :\n
                        YELLOW,
                        RESET,
                        DIM,
                    },
                );
                std.debug.assert(err != null);
                try writeErr(writer, err.?);
                try writer.print(
                    "]{s}: {s}\n",
                    .{
                        RESET,
                        message,
                    },
                );
                color = "\x1b[33m";
            },
        }

        try writer.print("  {s}-->{s} {d}:{d}\n\n", .{ CYAN, RESET, line, col });

        var tmp = line;
        var digits: usize = 1;
        while (tmp >= 10) : (tmp /= 10) {
            digits += 1;
        }

        const slice = source[line_start..line_end];
        try writer.print(" {d} {s}|{s} {s}\n", .{ line, CYAN, RESET, slice });

        try writer.writeAll(" ");
        for (0..digits) |_| {
            try writer.writeAll(" ");
        }
        try writer.print(" {s}|{s} ", .{ CYAN, RESET });

        const width = line_end - line_start;
        try writer.print("{s}", .{color});
        if (width == 0) {
            try writer.writeAll("^");
        } else {
            var a = s - line_start;
            if (a >= width)
                a = width - 1;

            var b = e - line_start;
            if (b > width)
                b = width;
            if (b <= a)
                b = a + 1;
            for (0..a) |_|
                try writer.writeByte(' ');
            for (a..b) |_|
                try writer.writeByte('^');
        }
        try writer.print("{s}\n", .{RESET});
    }

    fn renderHelp(writer: *std.Io.Writer, help: []const u8) !void {
        try writer.print(
            "{s}{s}help{s}: {s}\n",
            .{ BOLD, CYAN, RESET, help },
        );
    }
};
