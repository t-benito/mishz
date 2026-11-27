const std = @import("std");
const Allocator = std.mem.Allocator;
const StringHashMapUnmanaged = std.StringHashMapUnmanaged;

const Ast = @import("../Ast.zig");

const typet = @import("Type.zig");
const Type = typet.Type;

const Token = @import("../lex.zig").Token;
const ErrorLogger = @import("../error.zig").ErrorLogger;

const FileHandle = @import("../FileTable.zig").Handle;

pub const Symbol = @This();

pub const Scope = struct {
    parent: ?*const Scope = null,
    symbols: StringHashMapUnmanaged(Symbol) = .empty,
    kind: Scope.Kind = .{ .root = 0 },

    pub const Kind = union(enum) {
        root: u0,
        function: Type.Handle,
        loop: u0,
    };

    pub fn lookup(self: *const Scope, target: []const u8) ?Symbol {
        var curr: ?*const Scope = self;
        while (curr) |s| : (curr = s.parent) {
            if (s.symbols.get(target)) |sym| {
                return sym;
            }
        }
        return null;
    }

    pub fn lookupPtr(self: *const Scope, target: []const u8) ?*Symbol {
        var curr: ?*const Scope = self;
        while (curr) |s| : (curr = s.parent) {
            if (s.symbols.getPtr(target)) |sym| {
                return sym;
            }
        }
        return null;
    }

    /// Panics if there is none since thats a compiler bug
    pub fn enclosingFn(self: *const Scope) *const Scope {
        var curr: ?*const Scope = self;
        while (curr) |s| : (curr = s.parent) {
            if (s.kind != .function)
                continue;
            return s;
        }
        @panic("unexpted no enclosing function");
    }

    pub fn define(self: *Scope, name: []const u8, sym: Symbol, allocator: Allocator) !void {
        if (self.lookup(name) != null) {
            return error.AlreadyDefined;
        }
        try self.symbols.put(allocator, name, sym);
    }
};

ty: Type.Handle,
kind: Kind,
data: Data = .empty,
mut: bool = false,
used: bool = false,
is_pub: bool = false,
root: Token.Handle,
file: FileHandle,

pub const Kind = enum {
    variable,
    param,
    function,
    module,
    type,
};

// just in case theres ever more
pub const Data = union(enum(u8)) {
    empty: void,
    module: FileHandle,
};
