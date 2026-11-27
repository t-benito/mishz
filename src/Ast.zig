const std = @import("std");

const FileTable = @import("FileTable.zig");
const FileHandle = FileTable.Handle;
const Token = @import("lex.zig").Token;
const TypeHandle = @import("Sema/Type.zig").Type.Handle;

pub const SourceHandle = u32;

pub const Tag = enum {
    integer,
    string,
    false,
    true,
    identifier,
    builtin,
    property_access,
    const_access,
    array_access,
    binary_op_add,
    binary_op_sub,
    binary_op_mul,
    binary_op_div,
    binary_op_eq,
    binary_op_not_eq,
    binary_op_gt,
    binary_op_lt,
    binary_op_lt_eq,
    binary_op_gt_eq,
    binary_op_bit_and,
    binary_op_bit_or,
    binary_op_bit_xor,
    binary_op_bit_not,
    binary_op_bit_left,
    binary_op_bit_right,
    unary_op_at,
    unary_op_neg,
    unary_op_not,
    unary_op_decr,
    unary_op_incr,
    assign,
    assign_add,
    assign_sub,
    assign_mul,
    assign_div,
    call,
    struct_init,
    field_init,
    block,
    let_stmt,
    let_mut_stmt,
    fn_stmt,
    param,
    ret_stmt,
    if_stmt,
    for_stmt,
    struct_stmt,
    struct_field,
    pub_stmt,
    cast,
    import,
    import_collection, // block
};

// external so Data is less bytes
pub const FnStmt = struct {
    return_type: *Type,
    name: Token.Handle,
    params: []*Node,
    generics: []*Type,
    body: []*Node,
};

pub const ImportStmt = struct {
    path: Token.Handle,
    is_lib: bool,

    alias: ?Token.Handle,
    uses: []const Use = &.{},

    file: ?FileHandle = null,

    pub const Use = struct {
        symbol: Token.Handle,
        alias: ?Token.Handle,
    };
};

pub const Data = union {
    token: Token.Handle,
    builtin: struct {
        name: Token.Handle,
        args: []*Node,
    },
    property_access: struct {
        target: *Node,
        name: Token.Handle,
    },
    array_access: struct {
        target: *Node,
        value: *Node,
    },
    binary_op: struct {
        left: *Node,
        right: *Node,
    },
    unary_op: struct {
        right: *Node,
    },
    assignment: struct {
        target: *Node,
        right: *Node,
    },
    call: struct {
        args: []*Node,
        callee: *Node,
    },
    struct_init: struct {
        name: ?*Node,
        fields: []*Node,
    },
    field_init: struct {
        name: Token.Handle,
        val: *Node,
    },
    block: struct {
        body: []*Node,
    },
    let_stmt: struct {
        name: Token.Handle,
        ty: ?*Type,
        val: *Node,
    },
    fn_stmt: *FnStmt,
    param: struct {
        name: Token.Handle,
        ty: *Type,
    },
    ret_stmt: struct {
        val: ?*Node,
    },
    if_stmt: struct {
        cond: *Node,
        body: *Node,
        else_branch: ?*Node,
    },
    for_stmt: struct {
        vari: ?*Node,
        cond: ?*Node,
        incr: ?*Node,
        body: *Node,
    },
    struct_stmt: struct {
        name: Token.Handle,
        fields: []*Node,
    },
    struct_field: struct {
        name: Token.Handle,
        @"pub": bool,
        mut: bool,
        ty: *Type,
    },
    pub_stmt: struct {
        stmt: *Node,
    },
    cast: struct {
        expr: *Node,
        ty: *Type,
    },
    import_stmt: *ImportStmt,
};

pub const Node = struct {
    data: Data,
    tag: Tag,
    start: SourceHandle,
    end: SourceHandle,

    /// the resolved type,
    /// this gets filled in by sema on nodes that need it
    ty: ?TypeHandle = null,

    /// Returns the type, if not existant panics
    pub fn getTy(self: *const Node) TypeHandle {
        return self.ty orelse std.debug.panic(
            "node (tag {s}), span {} - {} got unexpected null type",
            .{ @tagName(self.tag), self.start, self.end },
        );
    }
};

/// base ast type node, gets resolved at sema
pub const Type = struct {
    tag: Type.Tag,
    data: Type.Data,

    pub const Tag = enum {
        named,
        ptr,
        slice,
        array,
        @"fn",
    };

    pub const Data = union {
        named: struct {
            path: []const Token.Handle,
            generics: []const *const Type,
        },
        ptr: struct {
            inner: *const Type,
        },
        slice: struct {
            inner: *const Type,
        },
        array: struct {
            inner: *const Type,
            length: *Node,
        },
        @"fn": struct {
            return_type: *const Type,
            params: []const *const Type,
        },
    };
};

comptime {
    const mode = @import("builtin").mode;
    testSize(Token, 12);
    testSize(Node, if (mode == .debug) 64 else 56);
    testSize(Ast, 32);
}

fn testSize(comptime T: type, size: comptime_int) void {
    if (@sizeOf(T) == size)
        return;
    @compileError(std.fmt.comptimePrint(
        "You messed with the sizes! expected size {} for type {s}, got {}",
        .{ size, @typeName(T), @sizeOf(T) },
    ));
}

pub const Ast = @This();

tokens: []Token,
nodes: []*Node,
