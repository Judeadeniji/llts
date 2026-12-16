const Node = @import("root.zig").Node;
const Location = @import("root.zig").Location;

pub const Declaration = struct {
    name: []const u8,
    value: *Node,
    is_const: bool = false,
    is_public: bool = false,
    type_annotation: ?*Node = null,
    loc: Location,
};

pub const Param = struct {
    name: []const u8,
    type_annotation: ?*Node = null,
    is_rest: bool = false,
    is_optional: bool = false,
    loc: Location,
};

pub const Params = struct {
    params: []Param,
    is_variadic: bool = false,
    loc: Location,
};

pub const FunctionDecl = struct {
    name: []const u8,
    params: *Node,
    body: *Node,
    return_type: ?*Node = null,
    is_public: bool = false,
    /// Struct-body only: type-level method (`Type.method`), no value receiver.
    is_static: bool = false,
    /// Internal only: for a method cloned from a generic struct template, the
    /// original template method node. Identity of the declared operation
    /// survives instantiation; never set from source syntax.
    origin: ?*Node = null,
    loc: Location,
};

pub const Block = struct {
    statements: []*Node,
    label: ?[]const u8 = null,
    loc: Location,
};

pub const Return = struct {
    return_value: ?*Node,
    loc: Location,
};

pub const Defer = struct {
    body: *Node,
    is_errdefer: bool = false,
    loc: Location,
};

pub const Break = struct {
    label: ?[]const u8 = null,
    value: ?*Node = null,
    loc: Location,
};

pub const Continue = struct {
    label: ?[]const u8 = null,
    /// Operand of a labeled `@switch` continue: `continue :sw new_value;`.
    /// Loops continue without a value (Zig semantics).
    value: ?*Node = null,
    loc: Location,
};

pub const If = struct {
    condition: *Node,
    pipe_value: ?*Node,
    body: *Node,
    else_body: ?*Node = null,
    label: ?[]const u8 = null,
    loc: Location,
};

pub const Capture = struct {
    name: []const u8,
    by_ref: bool = false,
};

pub const For = struct {
    expr: *Node,
    captures: []Capture,
    label: ?[]const u8 = null,
    body: *Node,
    loc: Location,
};

pub const SwitchProng = struct {
    patterns: []*Node,
    is_else: bool = false,
    body: *Node,
    loc: Location,
};

pub const Switch = struct {
    condition: *Node,
    prongs: []SwitchProng,
    label: ?[]const u8 = null,
    loc: Location,
};

pub const ExternKind = enum { func, data };

/// `@extern "c" @func name(params): ret;`
/// `@extern "c" name: type;` (data form).
pub const Extern = struct {
    /// Source name; module-qualified later.
    name: []const u8,
    /// Untouched link symbol. Always the original, unqualified source name.
    symbol: []const u8,
    /// ABI string; only "c" is accepted during registration.
    abi: []const u8,
    kind: ExternKind,
    /// Full signatures; parameter names and types are mandatory.
    params: []Param,
    /// null means `void`.
    return_type: ?*Node = null,
    /// Set only for the data form.
    data_type: ?*Node = null,
    is_c_variadic: bool = false,
    is_public: bool = false,
    loc: Location,
};

pub const StructField = struct {
    name: []const u8,
    type_annotation: ?*Node,
    is_public: bool = false,
    is_readonly: bool = false,
    default: ?*Node = null,
};

pub const StructDecl = struct {
    name: []const u8,
    fields: []StructField,
    methods: []*Node,
    /// `@struct Name(T: type)` — a generic struct template. Only type params
    /// are allowed; the declaration itself is never laid out or emitted, each
    /// distinct argument list gets its own instance (`Name(T)`).
    params: []Param = &.{},
    /// True when declared as `@extern "<abi>" @struct`.
    /// Tells the compiler and native emitter to use the specified ABI struct layout
    /// (e.g. "c", "sysv", "win64": strict declaration field order, natural ABI alignment padding,
    /// and total size padded to max field alignment).
    is_extern: bool = false,
    /// ABI string identifier (e.g. "c", "sysv", "win64") when is_extern is true.
    abi: ?[]const u8 = null,
    is_public: bool = false,
    loc: Location,
};

pub const EnumVariant = struct {
    name: []const u8,
    /// Optional initializer: a string or integer literal node.
    /// `null` means auto (numeric, auto-increment from previous).
    value: ?*Node = null,
};

pub const EnumDecl = struct {
    name: []const u8,
    variants: []const EnumVariant,
    /// Parsed so `@enum Name(T: type)` reports a clear error instead of a
    /// syntax error; enums carry no member types, so params are rejected.
    params: []Param = &.{},
    is_public: bool = false,
    loc: Location,
};

/// `@type Name = T` (distinct) or `@alias Name = T` (transparent).
pub const TypeDecl = struct {
    name: []const u8,
    type_expr: *Node,
    distinct: bool,
    is_public: bool = false,
    loc: Location,
};

/// `@error Name { A, B, … }` — closed typed error set.
pub const ErrorDecl = struct {
    name: []const u8,
    variants: []const []const u8,
    is_public: bool = false,
    loc: Location,
};
