const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const ProgNode = std.Progress.Node;
const Io = std.Io;
const Writer = Io.Writer;

const BuildFlags = @import("Compilation.zig").BuildFlags;

const qbe = @import("qbe");
const Fn = qbe.Function;
const Block = qbe.Block;
const Module = qbe.Module;
const Linkage = qbe.Linkage;
const Arg = qbe.Argument;
const Value = qbe.Value;
const Stmt = qbe.Statement;
const Instr = qbe.Instr;
const TypeDef = qbe.TypeDef;

const layoutt = @import("layout.zig");
const Field = layoutt.Field;
const Struct = layoutt.Struct;
const StructDef = layoutt.Struct.Def;

const Ast = @import("Ast.zig");
const Node = Ast.Node;
const FileTable = @import("FileTable.zig");
const FileHandle = FileTable.Handle;
const Token = @import("lex.zig").Token;
const typet = @import("Sema/Type.zig");
const Type = typet.Type;

pub const Codegen = @This();

const Err = (Writer.Error || Allocator.Error || error{ InvalidCharacter, Overflow });

allocator: Allocator,
writer: *Writer,
mod: Module,
pub_link: Linkage,
priv_link: Linkage,
file_table: *FileTable,
file: FileHandle,
globals: ArrayList([]const u8),

prev: *ProgNode,
flags: BuildFlags,

/// Shorthand for `self.file_table.asts[self.file]`
ast: *const Ast,

pointer_width: qbe.Type = .long,
slice_def: ?StructDef = null,

temp_counter: usize = 0,

pub fn init(
    allocator: Allocator,
    writer: *Writer,
    root: *ProgNode,
    file_table: *FileTable,
    file: FileHandle,
    flags: BuildFlags,
) !Codegen {
    return Codegen{
        .allocator = allocator,
        .writer = writer,
        .mod = .init(allocator),
        .pub_link = .public(),
        .priv_link = .private(),
        .file_table = file_table,
        .file = file,
        .globals = ArrayList([]const u8).initCapacity(allocator, 25) catch ArrayList([]const u8).empty,
        .prev = root,
        .flags = flags,
        .ast = &file_table.files.items(.ast)[file].?,
    };
}

pub fn run(self: *Codegen) !void {
    try self.emitPre();
    for (self.ast.nodes) |node| {
        try self.emitTopLevel(node, false);
        self.temp_counter = 0;
    }
    var format_node = self.prev.start("Qbe Format", 0);
    try self.mod.format(self.writer);
    try self.writer.flush();
    format_node.end();
}

fn emitPre(self: *Codegen) !void {
    self.slice_def = try .init(
        self.allocator,
        &self.mod,
        "___.slice",
        &.{
            .{ .name = "ptr", .ty = self.pointer_width },
            .{ .name = "len", .ty = self.pointer_width },
        },
    );
}

fn emitTopLevel(self: *Codegen, node: *Node, public: bool) !void {
    switch (node.tag) {
        .fn_stmt => try self.emitFn(node, public),
        .pub_stmt => try self.emitTopLevel(node.data.pub_stmt.stmt, true), // TODO: why is there a seg fault?
        .import,
        .import_collection,
        => {}, // skip
        else => unreachable, // TODO
    }
}

fn mangleFnName(self: *Codegen, original: []const u8) ![]const u8 {
    const mangled = try self.allocator.print("___.f{}.{s}", .{ self.file, original });
    return mangled;
}

fn emitFn(self: *Codegen, node: *Node, public: bool) !void {
    const fun = node.data.fn_stmt;

    var args = try ArrayList(Arg).initCapacity(
        self.allocator,
        fun.params.len,
    );
    for (fun.params) |param| {
        const arg = Arg{
            .ty = self.qbeType(param.getTy()).?,
            .val = .{
                .temporary = self.file_table.spanStr(
                    self.file,
                    param.start,
                    param.end,
                ),
            },
        };
        try args.append(self.allocator, arg);
    }
    const qbe_type = self.qbeType(node.getTy());

    const qbe_fn = try self.mod.addFunction(Fn.init(
        if (public) self.pub_link else self.priv_link,
        self.file_table.tokenStr(self.ast.tokens[fun.name], self.file),
        try args.toOwnedSlice(self.allocator),
        qbe_type,
        self.allocator,
    ));

    var start_block = try qbe_fn.addBlock("entry");
    for (fun.body) |stmt| {
        try self.emitStmt(stmt, start_block, qbe_fn);
    }
    if (qbe_type == null)
        try start_block.addInstr(.{ .ret = null });
}

fn emitStmt(self: *Codegen, node: *Node, block: *Block, fun: *Fn) Err!void {
    if (self.flags.@"keep-source") {
        const source = self.file_table.getSource(self.file);
        const src = source[node.start..node.end];

        const end =
            if (mem.findScalar(u8, src, '\n')) |n|
                n
            else
                src.len;

        try (try fun.lastBlock()).addComment(src[0..end]);
    }
    switch (node.tag) {
        .let_stmt,
        .let_mut_stmt,
        => try self.emitLet(node, block),
        .if_stmt,
        => try self.emitIf(node, block, fun),
        .block,
        => try self.emitBlock(node, block, fun),
        else => std.debug.panic("TODO (statement): {s}", .{@tagName(node.tag)}),
    }
}

fn emitLet(self: *Codegen, node: *Node, block: *Block) !void {
    const let = &node.data.let_stmt;
    const name = self.file_table.tokenStr(
        self.ast.tokens[let.name],
        self.file,
    );

    const v = Value{ .temporary = name };
    try block.assignInstr(
        v,
        self.qbeType(node.getTy()).?,
        try self.emitExpr(let.val, block),
    );
}

fn emitIf(self: *Codegen, node: *Node, block: *Block, fun: *Fn) !void {
    const @"if" = &node.data.if_stmt;

    const temp = try self.nextTemp();

    try block.assignInstr(
        temp,
        self.qbeType(@"if".cond.getTy()).?,
        try self.emitExpr(@"if".cond, block),
    );

    const then_b = try self.nextBlock(fun);
    const else_b = try self.nextBlock(fun);

    try block.addInstr(.{
        .jnz = .{
            .cond = temp,
            .non_zero = then_b.label,
            .zero = else_b.label,
        },
    });

    try self.emitStmt(@"if".body, then_b, fun);
    if (fun.return_ty == null) {
        try then_b.addInstr(.{ .ret = null });
        try else_b.addInstr(.{ .ret = null });
    }

    if (@"if".else_branch) |el| {
        try self.emitStmt(el, else_b, fun);
    }
}

fn emitBlock(self: *Codegen, node: *Node, block: *Block, fun: *Fn) !void {
    for (node.data.block.body) |stmt| {
        try self.emitStmt(stmt, block, fun);
    }
}

pub fn nextTemp(self: *Codegen) !Value {
    const name = try self.allocator.print("___.t{d}", .{self.temp_counter});
    self.temp_counter += 1;
    return .{ .temporary = name };
}

pub fn nextBlock(self: *Codegen, fun: *Fn) !*Block {
    const name = try self.allocator.print("b{d}", .{self.temp_counter});
    self.temp_counter += 1;
    return fun.addBlock(name);
}

fn qbeType(_: *Codegen, ty: Type.Handle) ?qbe.Type {
    return switch (ty) {
        .i8 => .signed_byte,
        .u8 => .unsigned_byte,
        .i16 => .signed_halfword,
        .u16 => .unsigned_halfword,
        .i32, .u32, .bool => .word,
        .i64, .u64 => .long,
        .f32 => .single,
        .f64 => .double,
        .void => null,
        else => unreachable, // TODO: aggregate types
    };
}

fn emitExpr(self: *Codegen, node: *Node, block: *Block) !Instr {
    switch (node.tag) {
        .identifier => {
            const name = self.file_table.spanStr(
                self.file,
                node.start,
                node.end,
            );
            return .{
                .copy = .{ .temporary = name },
            };
        },
        .integer => {
            const str_int = self.file_table.spanStr(
                self.file,
                node.start,
                node.end,
            );
            const int = try std.fmt.parseInt(i64, str_int, 0);
            return .{
                .copy = .{ .@"const" = @bitCast(int) },
            };
        },
        .string => {
            const str = try self.slice_def.?.@"struct".stackAlloc(self, block);
            return .{ .copy = str }; // TODO
        },
        .binary_op_add => {
            const bop = &node.data.binary_op;

            const lhs = try self.nextTemp();
            const ty = self.qbeType(bop.left.getTy()).?;

            try block.assignInstr(
                lhs,
                ty,
                try self.emitExpr(bop.left, block),
            );

            const rhs = try self.nextTemp();
            try block.assignInstr(
                rhs,
                ty,
                try self.emitExpr(bop.right, block),
            );

            const dst = try self.nextTemp();
            try block.assignInstr(dst, ty, .{
                .add = .{
                    .lhs = lhs,
                    .rhs = rhs,
                },
            });
            return Instr{ .copy = dst };
        },
        .binary_op_eq => { // TODO: this is alot of repition...
            const bop = &node.data.binary_op;

            const lhs = try self.nextTemp();
            const ty = self.qbeType(node.getTy()).?;

            try block.assignInstr(
                lhs,
                ty,
                try self.emitExpr(bop.left, block),
            );
            const rhs = try self.nextTemp();
            try block.assignInstr(
                rhs,
                ty,
                try self.emitExpr(bop.left, block),
            );

            const dst = try self.nextTemp();
            try block.assignInstr(dst, ty, .{
                .cmp = .{
                    .cmp = .eq,
                    .lhs = lhs,
                    .rhs = rhs,
                    .ty = ty,
                },
            });
            return Instr{ .copy = dst };
        },
        else => std.debug.panic("TODO (expression): {s}", .{@tagName(node.tag)}),
    }
    return .{ .copy = .{ .@"const" = 1 } };
}
