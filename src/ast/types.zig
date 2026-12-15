const Node = @import("root.zig").Node;
const Location = @import("root.zig").Location;

/// `[]T` or `[N]T` in a type position.
pub const ArrayType = struct {
    elem: *Node,
    /// null = unsized slice `[]T`.
    length_text: ?[]const u8 = null,
    is_const: bool = false,
    loc: Location,
};

/// `[T, U, …]` fixed heterogeneous product in a type position.
pub const TupleType = struct {
    elems: []*Node,
    loc: Location,
};

/// `T | U` in a type position.
pub const UnionType = struct {
    left: *Node,
    right: *Node,
    loc: Location,
};

/// `T & U` in a type position (shape intersection; lowered to a merged shape).
pub const IntersectType = struct {
    left: *Node,
    right: *Node,
    loc: Location,
};

/// `*T` in a type position (pointer to pointee).
pub const PointerType = struct {
    elem: *Node,
    loc: Location,
};

/// `@func(T, U): R` in a type position (types only — no param names).
/// `@task(T, U): R` is the same shape with `is_escaping`: the value may be
/// invoked after the call that received it returns (spawn, timer, event
/// loop), so it must be lowered with an immortal environment and sendable
/// captures — for *any* callee, never by callee name.
pub const FuncType = struct {
    params: []*Node,
    return_type: ?*Node = null,
    is_variadic: bool = false,
    is_escaping: bool = false,
    loc: Location,
};

/// `{ field: T; … }` anonymous object / shape type.
pub const ShapeField = struct {
    name: []const u8,
    type_annotation: ?*Node,
};

pub const ShapeType = struct {
    fields: []ShapeField,
    loc: Location,
};
