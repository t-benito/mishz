const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const fmt = std.fmt;
const process = std.process;
const fs = std.fs;
const log = std.log;

const FileTable = @import("FileTable.zig");
const lex = @import("lex.zig");
const parse = @import("parse.zig");
const Sema = @import("Sema/Sema.zig");
const Codegen = @import("Codegen.zig");
const tknprint = @import("tknprint.zig");
const astprint = @import("astprint.zig");

const cli = @import("cli.zig");
const fail = cli.fail;

pub const BuildFlags = struct {
    tokens: bool = false,
    ast: bool = false,
    typedast: bool = false,
    @"emit-qbe": ?[]const u8 = null,
    out: ?[]const u8 = null,
    @"keep-source": bool = false,

    pub fn parse(writer: *Writer, args: []const [:0]const u8) !BuildFlags {
        var result = BuildFlags{};

        var i: usize = 0;
        while (i < args.len) {
            const arg = args[i];

            if (mem.eql(u8, "--tokens", arg) or mem.eql(u8, "-t", arg)) {
                result.tokens = true;
            } else if (mem.eql(u8, "--ast", arg) or mem.eql(u8, "-a", arg)) {
                result.ast = true;
            } else if (mem.eql(u8, "--typedast", arg) or mem.eql(u8, "-ta", arg)) {
                result.typedast = true;
            } else if (mem.eql(u8, "--out", arg) or mem.eql(u8, "-o", arg)) {
                if (i == args.len - 1) {
                    fail("need a path after --out or -o", .{}, writer);
                }
                result.out = args[i + 1];
                i += 1; // skip over path
            } else if (mem.eql(u8, "--emit-qbe", arg) or mem.eql(u8, "-qbe", arg)) {
                if (i == args.len - 1) {
                    fail("need a path after --emit-qbe or -qbe", .{}, writer);
                }
                result.@"emit-qbe" = args[i + 1];
                i += 1;
            } else if (mem.eql(u8, "--keep-source", arg) or mem.eql(u8, "-ks", arg)) {
                result.@"keep-source" = true;
            } else {
                fail("unknown build flag '{s}'", .{arg}, writer);
            }

            i += 1;
        }
        return result;
    }
};

const Ast = @import("Ast.zig");

pub fn build(writer: *Writer, init: process.Init, args: []const [:0]const u8) !void {
    if (args.len < 3) {
        fail("too few arguments", .{}, writer);
    }
    const io = init.io;
    const arena = init.arena.allocator();

    const path = args[2];
    const cwd = try process.currentPathAlloc(io, arena);
    const abs_path = try fs.path.join(arena, &.{
        cwd,
        path,
    });

    const flags = try BuildFlags.parse(writer, if (args.len > 3) args[3..] else &.{});

    const source = readSourceFile(io, arena, abs_path);

    const progress_name = try arena.print("Compile {s}", .{std.fs.path.basename(path)});
    var root_progress = std.Progress.start(io, .{ .root_name = progress_name });
    defer root_progress.end();

    // file table
    var file_table = try FileTable.init(arena, abs_path, source);

    var exe_buf: [fs.max_path_bytes]u8 = undefined;
    const exe_blen = try process.executableDirPath(io, &exe_buf);
    exe_buf[exe_blen] = 0;
    const lib_path = try fs.path.join(arena, &.{
        &exe_buf,
        "lib",
    });

    // lexer
    var lexer = lex.Lexer.init(arena, 0, &file_table);
    var lexer_progress = root_progress.start("Lexer", source.len / 9 + 3);
    const tokens = lexer.run(writer, lexer_progress) catch std.process.exit(1);
    lexer_progress.end();

    if (flags.tokens) {
        try tknprint.print(tokens, 0, &file_table, writer);
        return;
    }

    // parser
    var parser_progress = root_progress.start("Parser", tokens.len / 25);
    var parser = parse.Parser.init(
        arena,
        writer,
        io,
        tokens,
        &file_table,
        0,
        lib_path,
        &parser_progress,
    );
    const ast = parser.run() catch process.exit(1);
    parser_progress.end();
    // set main ast
    file_table.files.items(.ast)[0] = ast;

    // imports
    // TODO: multithreading this should be easy.
    var file_i: FileTable.Handle = 0;
    const root_import_progress = if (file_table.len > 0)
        root_progress.start("Imports", file_table.len)
    else
        null;

    while (file_i < file_table.len) : (file_i += 1) {
        const f_ast: Ast = file_table.files.items(.ast)[file_i] orelse continue;
        const f_path: []const u8 = file_table.files.items(.path)[file_i];

        for (f_ast.nodes) |node| {
            if (node.tag != .import)
                continue;

            const import = node.data.import_stmt;
            const i_path_str = file_table.tokenHStr(import.path, file_i);

            const f_dir = std.fs.path.dirname(f_path) orelse ".";

            const i_abs_path = if (import.is_lib)
                try std.fs.path.join(arena, &.{
                    lib_path,
                    i_path_str,
                })
            else
                try std.fs.path.join(arena, &.{
                    f_dir,
                    i_path_str,
                });

            const name = try arena.print("Import file '{s}'", .{i_abs_path});
            var i_progress = root_import_progress.?.start(name, 2);
            defer i_progress.end();

            if (file_table.fromPath(i_abs_path)) |file| {
                import.file = file;
                continue;
            }

            const i_source = readSourceFile(io, arena, i_abs_path);
            const i_handle = try file_table.addFile(.{
                .path = i_abs_path,
                .source = i_source,
            });
            import.file = i_handle;

            var f_lexer = lex.Lexer.init(arena, i_handle, &file_table);
            const f_tokens = try f_lexer.run(writer, i_progress);

            var f_parser = parse.Parser.init(
                arena,
                writer,
                io,
                f_tokens,
                &file_table,
                i_handle,
                lib_path,
                &i_progress,
            );
            file_table.files.items(.ast)[i_handle] = f_parser.run() catch std.process.exit(1);
        }
    }

    if (flags.ast) {
        for (file_table.files.items(.ast), 0..) |tast, i| {
            if (tast == null)
                continue;
            try writer.print("- ast of file {} (path {s})\n", .{ i, file_table.getPath(@intCast(i)) });
            try astprint.printAst(&file_table, tast.?.nodes, 1, writer);
        }
        try writer.flush();
        return;
    }

    var semas = try std.ArrayList(Sema).initCapacity(arena, file_table.len);
    var sema_progs = try std.ArrayList(std.Progress.Node).initCapacity(arena, file_table.len);

    for (0..file_table.len) |i| {
        const f_ast: Ast = file_table.files.items(.ast)[i].?;

        const name = try arena.print("Semantic Analysis {}", .{i});
        var checker_progress = root_progress.start(name, f_ast.nodes.len);
        try sema_progs.append(arena, checker_progress);

        try semas.append(arena, .init(
            arena,
            writer,
            &file_table,
            @intCast(i),
            &checker_progress,
        ));
    }

    for (0..file_table.len) |i| {
        file_table.files.items(.exports)[i] = .init(arena, @intCast(i));
        const table = &file_table.files.items(.exports)[i].?;

        const sema = &semas.items[i];
        try sema.runInit();

        sema.runPrecheck(table) catch process.exit(1);
    }

    for (0..file_table.len) |i| {
        const sema = &semas.items[i];
        sema.runCheck() catch process.exit(1);
    }

    if (flags.typedast) {
        for (file_table.files.items(.ast), 0..) |tast, i| {
            if (tast == null)
                continue;
            try writer.print("- ast of file {} (path {s})\n", .{ i, file_table.getPath(@intCast(i)) });
            try astprint.printAst(&file_table, tast.?.nodes, 1, writer);
        }
        try writer.flush();
        return;
    }

    // codegen
    var qbe_lock = Io.Mutex.init;

    var cwd_dir = Io.Dir.cwd();
    var target_dir = try cwd_dir.openDir(io, std.fs.path.dirname(abs_path) orelse ".", .{});

    var group: Io.Group = .init;
    for (file_table.files.items(.ast), 0..) |maybeast, i| {
        if (maybeast == null)
            break;
        const in_ssa = if (flags.@"emit-qbe") |q|
            try arena.dupeSentinel(u8, q, 0)
        else
            try arena.printSentinel(".temp_{d}.ssa", .{i}, 0);

        const out_asm = if (flags.out) |o|
            try arena.dupeSentinel(u8, o, 0)
        else
            try arena.printSentinel(".asm_{d}.s", .{i}, 0);

        group.async(io, codegenFileThread, .{
            init.gpa,
            in_ssa,
            out_asm,
            &target_dir,
            writer,
            io,
            &qbe_lock,
            &file_table,
            @intCast(i),
            &root_progress,
            flags,
        });
    }
    try group.await(io);

    // todo: turn .s to .o and link
}

fn readSourceFile(io: Io, gpa: Allocator, abs_path: []const u8) []u8 {
    if (!mem.eql(u8, fs.path.extension(abs_path), ".msh")) {
        log.err("file must have a .msh extension '{s}'", .{abs_path});
        process.exit(1);
    }

    const file = Io.Dir.cwd().openFile(io, abs_path, .{}) catch |err| {
        log.err("failed opening file '{s}': {}", .{ abs_path, err });
        process.exit(1);
    };
    defer file.close(io);

    const stat = file.stat(io) catch |err| {
        log.err("could not read stat of file '{s}: {}", .{ abs_path, err });
        process.exit(1);
    };

    const source = gpa.alloc(u8, stat.size) catch {
        log.err("ran out of memory while reading file '{s}'", .{abs_path});
        process.exit(1);
    };

    _ = file.readPositionalAll(io, source, 0) catch |err| {
        log.err("could not read file '{s}': {}", .{ abs_path, err });
        process.exit(1);
    };

    return source;
}

fn codegenFileThread(
    gpa: Allocator,
    path: [:0]const u8,
    out: [:0]const u8,
    dir: *Io.Dir,
    writer: *Io.Writer,
    io: Io,
    lock: *Io.Mutex,
    file_table: *FileTable,
    file: FileTable.Handle,
    root_progress: *const std.Progress.Node,
    flags: BuildFlags,
) void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    codegenFile(
        arena.allocator(),
        path,
        out,
        dir,
        writer,
        io,
        lock,
        file_table,
        file,
        root_progress,
        flags,
    ) catch {
        writer.print("codegen failed in file: {s}\n", .{file_table.getPath(file)}) catch {};
        writer.flush() catch {};
        process.exit(1);
    };
}

const compileSsa = @import("qbe_shim.zig").compileSsa;

fn codegenFile(
    arena: Allocator,
    path: [:0]const u8,
    out: [:0]const u8,
    dir: *Io.Dir,
    writer: *Io.Writer,
    io: Io,
    lock: *Io.Mutex,
    file_table: *FileTable,
    file: FileTable.Handle,
    root_progress: *const std.Progress.Node,
    flags: BuildFlags,
) !void {
    var in_file: Io.File = try dir.createFile(io, path, .{});

    var in_buf: [4096]u8 = undefined;
    var in_file_writer = in_file.writer(io, &in_buf);
    const in_writer = &in_file_writer.interface;

    const ast = &file_table.files.items(.ast)[file].?;

    const prog_name = try arena.print("Codegen: File {}", .{file});
    var codegen_progress = root_progress.start(prog_name, ast.nodes.len);
    var gen = try Codegen.init(
        arena,
        in_writer,
        &codegen_progress,
        file_table,
        file,
        flags,
    );
    try gen.run();
    codegen_progress.end();
    try in_writer.flush();

    if (flags.@"emit-qbe" != null) {
        in_file.close(io);
        return;
    }

    in_file.close(io);
    defer dir.deleteFile(io, path) catch |err| {
        writer.print("couldnt delete temp IL: {s}\n", .{@errorName(err)}) catch {};
        writer.flush() catch {};
    };

    lock.lockUncancelable(io);
    defer lock.unlock(io);

    try compileSsa(path, out);
}
