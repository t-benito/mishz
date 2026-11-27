const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const ArrayList = std.ArrayList;
const Io = std.Io;
const Writer = Io.Writer;
const ProgNode = std.Progress.Node;

const Ast = @import("../Ast.zig");
const Node = Ast.Node;
const Data = Ast.Data;
const Tag = Ast.Tag;
const err = @import("../error.zig");
const ErrorLogger = err.ErrorLogger;
const Error = err.Error;
const Note = err.Note;
const FileTable = @import("../FileTable.zig");
const FileHandle = FileTable.Handle;
const ExportTable = FileTable.ExportTable;
const lex = @import("../lex.zig");
const Token = lex.Token;
const typet = @import("Type.zig");
const Type = typet.Type;
const StructType = typet.StructType;
const Symbol = @import("Symbol.zig");
const Scope = Symbol.Scope;

pub const SemaError = enum(u8) {
    MismatchedTypes = 0,
    AlreadyDefined = 1,
    UnknownIdentifier = 2,
    NotSupportedType = 3,
    ExpectedType = 4,
    UnusedWarning = 5,
};

const Err = error{ SemaError, AlreadyDefined } || Allocator.Error || Writer.Error;

pub const Sema = @This();

allocator: Allocator,
writer: *Io.Writer,

ast: *Ast,
logger: ErrorLogger,
file_table: *FileTable,
file: FileHandle,
prev: *const ProgNode,

scope: Scope,

pub fn init(allocator: Allocator, writer: *Io.Writer, file_table: *FileTable, file: FileHandle, root: *const ProgNode) Sema {
    return Sema{
        .allocator = allocator,
        .writer = writer,
        .ast = &file_table.files.items(.ast)[file].?,
        .logger = .init(allocator, file_table, file),
        .file_table = file_table,
        .file = file,
        .prev = root,
        .scope = .{},
    };
}

fn define(self: *Sema, name: []const u8, sym: Symbol, node: *const Node) !void {
    self.scope.define(name, sym, self.allocator) catch |erro| {
        switch (erro) {
            error.AlreadyDefined => try self.logger.add(.{
                .start = node.start,
                .end = node.end,
                .kind = .{ .SemaError = .AlreadyDefined },
                .message = try self.allocator.print("{s} with name '{s}' already defined", .{
                    switch (sym.kind) {
                        .function => "function",
                        .module => "module",
                        .param, .variable => "variable",
                        .type => "type",
                    },
                    name,
                }),
            }),
            else => {},
        }
        return error.SemaError;
    };
}

fn definePrimitive(self: *Sema, name: []const u8, ty: Type.Handle) !void {
    try self.scope.define(name, .{
        .file = 0,
        .root = 0,
        .kind = .type,
        .ty = ty,
    }, self.allocator);
}

pub fn runInit(self: *Sema) !void {
    try self.definePrimitive("i8", .i8);
    try self.definePrimitive("i16", .i16);
    try self.definePrimitive("i32", .i32);
    try self.definePrimitive("i64", .i64);
    try self.definePrimitive("u8", .u8);
    try self.definePrimitive("u16", .u16);
    try self.definePrimitive("u32", .u32);
    try self.definePrimitive("u64", .u64);
    try self.definePrimitive("f32", .f32);
    try self.definePrimitive("f64", .f64);
    try self.definePrimitive("bool", .bool);
    try self.definePrimitive("void", .void);
}

pub fn runPrecheck(self: *Sema, table: *ExportTable) !void {
    for (self.ast.nodes) |node| {
        self.precheckTop(node, table, false) catch {};
    }
    const logger_snapshot = self.logger;
    if (try self.logger.dump(self.allocator, self.writer)) {
        return error.SemaError;
    }
    self.logger = logger_snapshot;
}

pub fn runCheck(self: *Sema) !void {
    for (self.ast.nodes) |node| {
        self.checkTop(node) catch {};
    }
    if (try self.logger.dump(self.allocator, self.writer)) {
        return error.SemaError;
    }
}

fn astTypeToHandle(self: *Sema, ast_type: *const Ast.Type) !Type.Handle {
    switch (ast_type.tag) {
        .named => {
            const named = &ast_type.data.named;
            std.debug.assert(named.path.len > 0);

            const root = named.path[0];
            const name = self.file_table.tokenHStr(root, self.file);

            var sym = self.scope.lookup(name) orelse {
                try self.logger.add(.{
                    .start = self.ast.tokens[root].start,
                    .end = self.ast.tokens[root].end,
                    .kind = .{ .SemaError = .UnknownIdentifier },
                    .message = try self.allocator.print(
                        "use of undeclared const '{s}'",
                        .{name},
                    ),
                });
                return error.SemaError;
            };

            for (named.path[1..]) |id| {
                const this_name = self.file_table.tokenHStr(id, self.file);
                const exports: *ExportTable = &self.file_table.files.items(.exports)[sym.data.module].?;

                sym = exports.get(this_name) orelse {
                    try self.logger.add(.{
                        .start = self.ast.tokens[root].start,
                        .end = self.ast.tokens[root].end,
                        .kind = .{ .SemaError = .UnknownIdentifier },
                        .message = try self.allocator.print(
                            "module has no member called '{s}'",
                            .{this_name},
                        ),
                    });
                    return error.SemaError;
                };

                if (sym.kind != .module) {
                    try self.logger.add(.{
                        .start = self.ast.tokens[root].start,
                        .end = self.ast.tokens[root].end,
                        .kind = .{ .SemaError = .UnknownIdentifier },
                        .message = try self.allocator.print(
                            "cannot use '::' on '{s}'",
                            .{name},
                        ),
                        .help = "try using '.'",
                    });
                    return error.SemaError;
                }
            }

            if (sym.kind != .type) {
                try self.logger.add(.{
                    .start = self.ast.tokens[sym.root].start,
                    .end = self.ast.tokens[sym.root].end,
                    .kind = .{ .SemaError = .ExpectedType },
                    .message = "expected a type",
                });
                return error.SemaError;
            }

            return sym.ty;
        },
        .ptr => {
            const inner = try self.astTypeToHandle(ast_type.data.ptr.inner);
            return try self.file_table.getOrAddType(.{
                .ptr = .{
                    .inner = inner,
                },
            });
        },
        .array => {
            const inner = try self.astTypeToHandle(ast_type.data.array.inner);
            return try self.file_table.getOrAddType(.{ .array = .{
                .inner = inner,
                .length = ast_type.data.array.length,
            } });
        },
        .slice => {
            const inner = try self.astTypeToHandle(ast_type.data.slice.inner);
            return try self.file_table.getOrAddType(.{
                .slice = .{
                    .inner = inner,
                },
            });
        },
        .@"fn" => {
            const fun = &ast_type.data.@"fn";

            const returns = try self.astTypeToHandle(fun.return_type);
            var params = try ArrayList(Type.Handle).initCapacity(self.allocator, fun.params.len);

            for (fun.params) |param| {
                try params.append(self.allocator, try self.astTypeToHandle(param));
            }

            return try self.file_table.getOrAddType(.{
                .@"fn" = .{
                    .return_type = returns,
                    .params = try params.toOwnedSlice(self.allocator),
                },
            });
        },
    }
}

fn precheckTop(self: *Sema, node: *Node, table: *ExportTable, is_pub: bool) Err!void {
    switch (node.tag) {
        .fn_stmt => {
            node.ty = try self.astTypeToHandle(node.data.fn_stmt.return_type);

            const name = self.file_table.tokenHStr(
                node.data.fn_stmt.name,
                self.file,
            );

            const sym = Symbol{
                .kind = .function,
                .root = node.data.fn_stmt.name,
                .file = self.file,
                .ty = node.getTy(),
                .mut = false,
                .is_pub = is_pub,
            };

            try self.define(name, sym, node);
            try table.add(name, sym);
        },
        .import => {
            const import = node.data.import_stmt;

            const name = if (import.alias) |alias|
                self.file_table.tokenHStr(alias, self.file)
            else
                std.fs.path.basename(self.file_table.tokenHStr(import.path, self.file));

            try self.define(name, .{
                .kind = .module,
                .root = import.path,
                .file = self.file,
                .ty = .void,
                .data = .{ .module = import.file.? },
            }, node);
        },
        .pub_stmt => try self.precheckTop(node.data.pub_stmt.stmt, table, true),
        else => unreachable, // TODO
    }
}

fn checkTop(self: *Sema, node: *Node) Err!void {
    switch (node.tag) {
        .fn_stmt => {
            const prev_scope = self.scope;
            self.scope = .{
                .parent = &prev_scope,
                .kind = .{ .function = node.getTy() },
            };
            defer self.scope = prev_scope;

            for (node.data.fn_stmt.body) |stmt| {
                try self.checkStmt(stmt);
            }
            try self.onExitScope();
        },
        .import => {}, // should aready be handled in precheck?
        else => unreachable, // TODO
    }
}

fn onExitScope(self: *Sema) !void {
    var iter = self.scope.symbols.valueIterator();
    while (iter.next()) |sym| {
        if (sym.used or sym.kind != .variable)
            continue;

        const name = self.file_table.tokenHStr(sym.root, self.file);
        const intentional = name.len > 0 and name[0] == '_';

        if (intentional)
            continue;

        try self.logger.add(.{
            .start = self.ast.tokens[sym.root].start,
            .end = self.ast.tokens[sym.root].end,
            .kind = .{ .SemaError = .UnusedWarning },
            .severity = .warn,
            .message = try self.allocator.print(
                "local variable '{s}' is never used",
                .{name},
            ),
            .help = "if this is intentional, prefix it with an underscore",
        });
    }
}

fn checkStmt(self: *Sema, node: *Node) Err!void {
    switch (node.tag) {
        .let_stmt,
        .let_mut_stmt,
        => try self.checkLet(node),
        .ret_stmt => try self.checkRet(node),
        .if_stmt => try self.checkIf(node),
        .block => try self.loopBlock(node),
        else => unreachable, // TODO
    }
}

fn loopBlock(self: *Sema, node: *Node) !void {
    for (node.data.block.body) |stmt| {
        try self.checkStmt(stmt);
    }
}

fn checkLet(self: *Sema, node: *Node) !void {
    const let = &node.data.let_stmt;
    const mut = node.tag == .let_mut_stmt;

    const ty = try self.checkExpr(let.val);
    if (let.ty != null and ty != try self.astTypeToHandle(let.ty.?)) {
        try self.logger.add(.{
            .start = node.start,
            .end = node.end,
            .kind = .{ .SemaError = .MismatchedTypes },
            .message = try self.allocator.print(
                "mismatched type: expected '{s}', got '{s}'",
                .{
                    try node.getTy().allocName(self.file_table, self.allocator),
                    try ty.allocName(self.file_table, self.allocator),
                },
            ),
        });
        return error.SemaError;
    }
    node.ty = ty;

    const name = self.file_table.tokenStr(self.ast.tokens[let.name], self.file);
    try self.define(name, .{
        .root = let.name,
        .file = self.file,
        .kind = .variable,
        .ty = ty,
        .mut = mut,
    }, node);
}

fn checkRet(self: *Sema, node: *Node) !void {
    const exp_ty = self.scope.enclosingFn().kind.function;
    if (node.data.ret_stmt.val) |val| {
        const got_ty = try self.checkExpr(val);
        if (exp_ty != got_ty) {
            try self.logger.add(.{
                .start = node.start,
                .end = node.end,
                .kind = .{ .SemaError = .MismatchedTypes },
                .message = try self.allocator.print(
                    "mismatched return type '{s}' and function type '{s}'",
                    .{
                        try got_ty.allocName(self.file_table, self.allocator),
                        try exp_ty.allocName(self.file_table, self.allocator),
                    },
                ),
            });
            return error.SemaError;
        }
    } else if (exp_ty != .void) {
        try self.logger.add(.{
            .start = node.start,
            .end = node.end,
            .kind = .{ .SemaError = .MismatchedTypes },
            .message = "expected non-void return type",
        });
        return error.SemaError;
    }
    node.ty = exp_ty;
}

fn checkIf(self: *Sema, node: *Node) !void {
    const if_node = &node.data.if_stmt;

    const cond_ty = try self.checkExpr(if_node.cond);
    if (cond_ty != .bool) {
        try self.logger.add(.{
            .start = if_node.cond.start,
            .end = if_node.cond.end,
            .kind = .{ .SemaError = .MismatchedTypes },
            .message = try self.allocator.print(
                "expected bool in if statement condition, got '{s}'",
                .{try cond_ty.allocName(self.file_table, self.allocator)},
            ),
        });
        return error.SemaError;
    }

    const prev_scope = self.scope;
    self.scope = .{
        .parent = &prev_scope,
    };
    try self.checkStmt(if_node.body);
    try self.onExitScope();
    self.scope = prev_scope;

    if (if_node.else_branch) |else_b| {
        self.scope = .{
            .parent = &prev_scope,
        };
        defer self.scope = prev_scope;
        try self.checkStmt(else_b);
    }
}

fn checkExpr(self: *Sema, node: *Node) Err!Type.Handle {
    switch (node.tag) {
        .binary_op_add,
        .binary_op_bit_and,
        .binary_op_bit_left,
        .binary_op_bit_not,
        .binary_op_bit_or,
        .binary_op_bit_right,
        .binary_op_bit_xor,
        .binary_op_div,
        .binary_op_mul,
        .binary_op_sub,
        => return try self.checkBinaryOp(node, false),
        .binary_op_eq,
        .binary_op_not_eq,
        .binary_op_lt,
        .binary_op_lt_eq,
        .binary_op_gt,
        .binary_op_gt_eq,
        => return try self.checkBinaryOp(node, true),
        .integer => return makeNodeTy(node, .i32),
        .false,
        .true,
        => return makeNodeTy(node, .bool),
        .identifier => return try self.checkIdentifier(node),
        else => unreachable, // TODO
    }
}

/// helper to make the two liners in checkExpr one liners
fn makeNodeTy(node: *Node, ty: Type.Handle) Type.Handle {
    node.ty = ty;
    return ty;
}

fn checkBinaryOp(self: *Sema, node: *Node, comparison: bool) !Type.Handle {
    const binary_op = &node.data.binary_op;

    const lhs_ty = try self.checkExpr(binary_op.left);
    const rhs_ty = try self.checkExpr(binary_op.right);

    if (lhs_ty != rhs_ty) {
        try self.logger.add(.{
            .start = node.start,
            .end = node.end,
            .kind = .{ .SemaError = .MismatchedTypes },
            .message = try self.allocator.print(
                "mismatched types '{s}' and '{s}' in binary expression",
                .{
                    try lhs_ty.allocName(self.file_table, self.allocator),
                    try rhs_ty.allocName(self.file_table, self.allocator),
                },
            ),
        });
    }
    if (!lhs_ty.isNum()) {
        try self.logger.add(.{
            .start = node.start,
            .end = node.end,
            .kind = .{ .SemaError = .NotSupportedType },
            .message = try self.allocator.print(
                "operator not supported for type '{s}'",
                .{try lhs_ty.allocName(self.file_table, self.allocator)},
            ),
        });
        return error.SemaError;
    }

    return makeNodeTy(node, if (comparison) .bool else lhs_ty);
}

fn checkIdentifier(self: *Sema, node: *Node) !Type.Handle {
    std.debug.assert(node.tag == .identifier); // who knows?

    const name = self.file_table.tokenHStr(
        node.data.token,
        self.file,
    );
    var sym = self.scope.lookupPtr(name) orelse {
        try self.logger.add(.{
            .start = node.start,
            .end = node.end,
            .kind = .{ .SemaError = .UnknownIdentifier },
            .message = try self.allocator.print(
                "usage of undefined identifier '{s}'",
                .{name},
            ),
            .help = if (try self.suggestIdentifier(name)) |sug|
                try self.allocator.print("did you mean '{s}'?", .{sug})
            else
                null,
        });
        return error.SemaError;
    };

    node.ty = sym.ty;
    sym.used = true;
    return sym.ty;
}

pub fn identifierDist(self: *Sema, a: []const u8, b: []const u8) !usize {
    if (a.len == 0) return b.len;
    if (b.len == 0) return a.len;

    const cols = b.len + 1;
    const cells = (a.len + 1) * cols;

    // allocate only if size is greater than 64
    var s_buf: [64]usize = undefined;
    const h_buf: ?[]usize = if (cells > s_buf.len)
        try self.allocator.alloc(usize, cells)
    else
        null;
    // TODO: free? or let arena catch it?
    const mat = if (h_buf) |buf| buf else s_buf[0..cells];

    for (0..a.len + 1) |i| mat[i * cols] = i;
    for (0..b.len + 1) |i| mat[i] = i;

    for (a, 0..) |ac, i| {
        const row = i + 1;
        for (b, 0..) |bc, j| {
            const col = j + 1;
            const cost: usize = @intFromBool(std.ascii.toLower(ac) != std.ascii.toLower(bc));

            var min = @min(
                mat[(row - 1) * cols + col] + 1,
                @min(
                    mat[row * cols + (col - 1)] + 1,
                    mat[(row - 1) * cols + (col - 1)],
                ),
            );
            if (i > 0 and
                j > 0 and
                std.ascii.toLower(ac) == std.ascii.toLower(b[j - 1]) and
                std.ascii.toLower(a[i - 1]) == std.ascii.toLower(bc))
            {
                min = @min(min, mat[(row - 2) * cols + (col - 2)] + cost);
            }

            mat[row * cols + col] = min;
        }
    }

    return mat[a.len * cols + b.len];
}

pub fn suggestIdentifier(self: *Sema, unknown: []const u8) !?[]const u8 {
    if (unknown.len < 3)
        return null;
    const max_dist: usize = @min(3, @max(1, unknown.len / 3));

    var best_name: ?[]const u8 = null;
    var best_dist: usize = max_dist + 1;

    var iter = self.scope.symbols.keyIterator();

    while (iter.next()) |name| {
        const len_diff = if (unknown.len > name.len)
            unknown.len - name.len
        else
            name.len - unknown.len;
        if (len_diff >= best_dist)
            continue;

        const dist = try self.identifierDist(unknown, name.*);
        if (dist < best_dist) {
            best_dist = dist;
            best_name = name.*;
            if (dist == 0)
                break;
        }
    }

    return best_name;
}
