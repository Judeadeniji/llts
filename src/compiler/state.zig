const std = @import("std");
const ast = @import("../ast/root.zig");
pub const decls_mod = @import("decls.zig");
pub const DeclId = decls_mod.DeclId;
pub const DeclKind = decls_mod.DeclKind;
pub const const_eval = @import("const_eval.zig");
pub const ConstValue = const_eval.ConstValue;
const layout = @import("layout.zig");
const ir = @import("typecheck/ir.zig");
const reachability = @import("reachability.zig");
const package_mod = @import("../package/root.zig");
const resources = @import("../resources.zig");
const sys = @import("../io/sys.zig");

/// C-compatible type accepted in a native `@extern` signature.
pub const CType = union(enum) {
    /// Scalar C type; includes `void` for return positions only.
    scalar: ir.Type,
    c_str,
    optional_c_str,
    /// `*T`; the stored type is the full `ir.ptr`.
    ptr: ir.Type,
    /// `?*T`; the stored type is the full `ir.ptr` (not the optional union).
    optional_ptr: ir.Type,
    /// `@func(...)`; the stored type is `ir.func`.
    func_ptr: ir.Type,
    /// `?@func(...)`; the stored type is `ir.func` (not the optional union).
    optional_func_ptr: ir.Type,
};

pub const ExternParam = struct {
    name: []const u8,
    ctype: CType,
};

/// Compiler-registered builtin extern backing the `@spawn` intrinsic. It is a
/// language primitive, not a library declaration: `@spawn` lowers to it
/// directly, so spawning works with no imports and no `std`. The link symbol is
/// the runtime's fixed spawn entry.
pub const builtin_spawn_name = "__llts_spawn";
pub const builtin_spawn_symbol = "llts_pool_spawn";

pub const ExternInfo = struct {
    /// Module-qualified source name.
    source_name: []const u8,
    /// Untouched link symbol.
    symbol: []const u8,
    abi: []const u8,
    kind: ast.ExternKind,
    params: []ExternParam,
    /// Function return type; `void` for data symbols.
    ret: CType,
    /// C type of a data symbol.
    data_type: ?CType = null,
    is_c_variadic: bool,
    is_public: bool,
    loc: ast.Location,
    /// The `extern_decl` statement, retained for emitter diagnostics and type mapping.
    node: *ast.Node,
};

/// True when a C parameter type is an escaping task function (`@task(...)`
/// or `?@task(...)`): the callee may invoke it after the call returns, so
/// its captures must be sendable and its environment must outlive the call.
/// This is the *only* task-effect signal — derived from the declared type,
/// never from a declaration's name or identity.
pub fn ctypeIsEscapingTask(ct: CType) bool {
    return switch (ct) {
        .func_ptr => |t| ir.isEscapingFunc(t),
        .optional_func_ptr => |t| ir.isEscapingFunc(t),
        else => false,
    };
}

/// True when any parameter of `ext` has an escaping task type.
pub fn externHasEscapingTaskParam(ext: ExternInfo) bool {
    for (ext.params) |p| {
        if (ctypeIsEscapingTask(p.ctype)) return true;
    }
    return false;
}

pub fn cTypeEquals(a: CType, b: CType) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .scalar => |t| ir.typeEquals(t, b.scalar),
        .c_str, .optional_c_str => true,
        .ptr => |t| ir.typeEquals(t, b.ptr),
        .optional_ptr => |t| ir.typeEquals(t, b.optional_ptr),
        .func_ptr => |t| ir.typeEquals(t, b.func_ptr),
        .optional_func_ptr => |t| ir.typeEquals(t, b.optional_func_ptr),
    };
}

pub const SourceFile = struct {
    path: []const u8,
    text: []const u8,
};

/// Receiver passing mode for a recorded method call.
pub const ReceiverModeKind = enum { none, pointer, value };

/// Per-binding mutation/read facts recorded by the binding-facts analysis pass.
/// Keyed by declaration node, parameter pointer, for-node, or if-node.
pub const BindingFacts = struct {
    /// The binding is read at least once (drives `_ = x;` suppression).
    read: bool = false,
    /// The binding's place root is written (through pointer/index/member);
    /// drives `var` for struct/non-pointer locals and mutable param copies.
    assigned: bool = false,
    /// The binding is the direct LHS of an assignment (`x = …`); always
    /// implies `assigned = true`.  Drives `var` for all types.
    reassigned: bool = false,
};

/// A call target resolved by typecheck (see `CompilerState.call_targets`).
pub const CallTarget = struct {
    key: []const u8,
    receiver_mode: ReceiverModeKind = .none,
    generic_instance: ?[]const u8 = null,
    closure_id: ?u32 = null,
};

pub const FunctionDef = struct {
    node: *ast.Node,
    has_loop: bool = false,
    has_return: bool = false,
    calls: std.StringHashMap(void),
    return_type: ?[]const u8 = null,
    /// Canonical return type, dual-written while displays are migrated.
    return_ir: ?ir.Type = null,
    is_recursive: bool = false,
    param_irs: ?[]const ir.Type = null,
    rest_ir: ?ir.Type = null,
    is_variadic: bool = false,
    /// Struct whose body declares this method (null for free functions).
    owner_struct: ?StructId = null,
    param_is_optional: []bool = &.{},
    return_fn_target: ?[]const u8 = null,
    closure_ids: std.ArrayList(u32) = .empty,
};

pub const GenericCall = struct {
    instance: []const u8,
    /// The template's `function_decl` node.
    template: *ast.Node,
    /// Call arguments that exist at runtime. Type arguments may sit anywhere
    /// in the template (`create(a, T)` or `max(T, a, b)`); only the value
    /// positions are kept. Owned by `type_arena`.
    value_args: []*ast.Node,
    /// `obj.method(…)`: the receiver is an implicit leading argument of the
    /// instance, so the emitter passes `obj` before the value arguments.
    receiver: bool = false,
};

pub const PendingInstance = struct {
    name: []const u8,
    depth: u32,
    /// The call that created the instance (reported under errors inside it).
    site: ast.Location,
};

/// Canonical identity of one generic instantiation (design §4.3): the
/// template declaration plus one `ir.encodeType` key per type argument.
/// Serialized to bytes for hashing; full bytes are retained and compared, so
/// a hash collision cannot alias two instantiations.
pub const InstanceKey = struct {
    template: DeclId,
    args: []const []const u8,
};

/// What an instantiation produced. `name` is the binder/display key
/// (name-keyed maps until phase D); `decl` is the identity semantic
/// decisions follow. `result_ir` carries type-function results.
pub const InstanceRecord = struct {
    decl: DeclId,
    name: []const u8,
    result_ir: ?ir.Type = null,
};

/// Declaration kinds that live in a module namespace (phase D). Templates
/// share the namespace entry of their instantiated kind (a generic struct
/// template is found where its instances would be), and externs get their
/// own map so a function and an extern never alias.
pub const NamespaceKind = enum { struct_t, enum_t, error_set_t, typedef_t, func, extern_fn };

/// One module's namespace: short (unqualified) name -> declaration identity
/// (design phase D). Scope resolution is the writing module's namespace ->
/// the entry module (prelude) -> a program-wide unique candidate. Multiple
/// candidates are an ambiguity error, never a tie-break by module prefix
/// or registration order.
pub const Namespace = struct {
    module: []const u8,
    module_id: DeclId,
    structs: std.StringHashMap(DeclId),
    enums: std.StringHashMap(DeclId),
    error_sets: std.StringHashMap(DeclId),
    typedefs: std.StringHashMap(DeclId),
    funcs: std.StringHashMap(DeclId),
    externs: std.StringHashMap(DeclId),

    pub fn mapFor(self: *Namespace, kind: NamespaceKind) *std.StringHashMap(DeclId) {
        return switch (kind) {
            .struct_t => &self.structs,
            .enum_t => &self.enums,
            .error_set_t => &self.error_sets,
            .typedef_t => &self.typedefs,
            .func => &self.funcs,
            .extern_fn => &self.externs,
        };
    }

    pub fn mapForConst(self: *const Namespace, kind: NamespaceKind) *const std.StringHashMap(DeclId) {
        return switch (kind) {
            .struct_t => &self.structs,
            .enum_t => &self.enums,
            .error_set_t => &self.error_sets,
            .typedef_t => &self.typedefs,
            .func => &self.funcs,
            .extern_fn => &self.externs,
        };
    }

    pub fn deinit(self: *Namespace) void {
        self.structs.deinit();
        self.enums.deinit();
        self.error_sets.deinit();
        self.typedefs.deinit();
        self.funcs.deinit();
        self.externs.deinit();
    }
};

pub const FieldMetadata = struct {
    is_public: bool = false,
    is_readonly: bool = false,
    default: ?*ast.Node = null,
};

/// Dense identity for a struct declaration. Field and method privacy is
/// struct-scoped: a non-`pub` member belongs to this id, not to a module.
/// `StructId` is `DeclId`: one identity currency for every declaration
/// (design: docs/design/declaration-identity.md §4.1).
pub const StructId = DeclId;

pub const StructDef = struct {
    name: []const u8,
    /// Identity of the declaration; stable across re-layouts and re-parses.
    id: ?StructId = null,
    /// Source declaration node. Generic instances point at their template, so
    /// declaration identity survives instantiation without a name lookup.
    origin: ?*ast.Node = null,
    size: i32,
    /// Maximum natural field alignment for ABI layout; default 1.
    alignment: i32 = 1,
    /// Set to true for `@extern "<abi>" @struct` (extern ABI layout).
    is_extern: bool = false,
    /// Target ABI string (e.g. "c", "sysv", "win64").
    abi: ?[]const u8 = null,
    offsets: std.StringHashMap(i32),
    types: std.StringHashMap([]const u8),
    /// Canonical field types, dual-written while display types are migrated.
    field_irs: std.StringHashMapUnmanaged(ir.Type) = .{},
    /// Field modifiers and optional default expression AST nodes.
    field_metadata: std.StringHashMapUnmanaged(FieldMetadata) = .{},
    /// Declared field names in source order; used by emitter to preserve ABI order.
    field_names: [][]const u8 = &.{},
};

pub const EnumDef = struct {
    name: []const u8,
    /// Numeric enums: variant name → int value (auto-increment or explicit).
    /// String enums: variant name → ordinal (0, 1, …) — used for membership tests only.
    variants: std.StringHashMap(i32),
    /// Non-null for string enums: variant name → string value as declared.
    string_values: ?std.StringHashMap([]const u8) = null,

    pub fn isString(self: *const EnumDef) bool {
        return self.string_values != null;
    }
};

pub const UnionDef = struct {
    name: []const u8,
    size: i32,
    alignment: i32,
    tag_offset: ?i32 = null,
    discrim_field: ?[]const u8 = null,
    enum_name: ?[]const u8 = null,
    arm_names: [][]const u8,
    arm_irs: []ir.Type,
};

/// How to lower `@nameOf(x)` after typecheck.
pub const NameOfPlan = union(enum) {
    /// Known arm spelling (enum/error literal).
    fold: []const u8,
    /// Runtime enum discriminant → variant name.
    enum_type: []const u8,
    /// Runtime error object → code string.
    error_code,
    /// Any statically-known declaration name (function, variable, struct, typedef, …).
    /// The argument expression is evaluated for side-effects and discarded; the
    /// declaration's spelled name is pushed as a string constant.
    decl_name: []const u8,
};

/// `@error Name { A, B }` — closed error set. `origins` maps member → declaring set name
/// (same as `name` for a plain decl; component set for merges).
pub const ErrorSetDef = struct {
    name: []const u8,
    /// member → originating set name (for patterns `Origin.Member`).
    variants: std.StringHashMap([]const u8),
};

/// `@type` (distinct) or `@alias` (transparent) binding.
pub const TypeDef = struct {
    name: []const u8,
    /// Display string of the RHS (may name another typedef). Empty while `stub`.
    underlying: []const u8,
    /// Canonical IR for the RHS, dual-written while displays are migrated.
    ir: ?ir.Type = null,
    distinct: bool,
    /// Name reserved before RHS compile so field types may forward-ref it.
    stub: bool = false,
};

pub const ImportFrame = struct {
    /// File that contains the `@import`.
    path: []const u8,
    line: u32,
    column: u32,
    /// Path string passed to `@import(...)`.
    import_path: []const u8,
};

pub const ClosureCapture = struct {
    name: []const u8,
    ir_type: ir.Type,
    is_mutated: bool = false,
};

pub const ClosureInfo = struct {
    id: u32,
    name: []const u8,
    captures: []ClosureCapture,
    ret_ir: ir.Type,
    param_irs: []ir.Type,
    node: *ast.Node,
    escapes: bool = false,
    enclosing_fn: ?[]const u8 = null,
    child_closure_ids: std.ArrayList(u32) = .empty,
};

/// A variable that holds a closure literal: the declaration it was bound at and
/// the closure itself. Recorded per use, so the analysis can resolve a closure
/// handed to a call through a variable.
pub const ClosureValueRef = struct {
    decl_node: *ast.Node,
    closure_node: *ast.Node,
    id: u32,
};

pub const CompilerState = struct {
    allocator: std.mem.Allocator,
    debug: bool = true,
    strict: bool = false,
    /// Entry script path and text.
    file: []const u8 = "<anonymous>",
    source: []const u8 = "",
    /// All source files (entry + imports), owned copies.
    sources: std.ArrayList(SourceFile) = .empty,
    /// Names exported from imported modules, keyed by qualified spelling.
    exports: std.StringHashMap(void),
    functions: std.AutoHashMap(DeclId, FunctionDef),
    structs: std.AutoHashMap(DeclId, StructDef),
    /// Declaration identity table. Populated by registration sites;
    /// name-keyed maps above remain as binders during the migration to
    /// ID-keyed tables (phases B–D).
    decls: decls_mod.DeclTable,
    /// Declaration site of each named struct, keyed like `structs`, so
    /// diagnostics can point at where the fields were declared.
    struct_nodes: std.AutoHashMap(DeclId, *ast.Node),
    unions: std.AutoHashMap(DeclId, UnionDef),
    enums: std.AutoHashMap(DeclId, EnumDef),
    error_sets: std.AutoHashMap(DeclId, ErrorSetDef),
    typedefs: std.AutoHashMap(DeclId, TypeDef),
    /// `@type` / `@alias` declared inside a function body. Registered ahead of
    /// typecheck under a function-scoped key (see `local_types.zig`), so the
    /// statement itself compiles to nothing.
    local_type_decls: std.AutoHashMap(*const ast.TypeDecl, void),
    /// Functions with a `type` param or `: type` return (see `generics.zig`).
    /// Never typechecked or emitted; only their instances are.
    templates: std.AutoHashMap(DeclId, *ast.Node),
    /// Generic struct declarations (`@struct Name(T: type)`), keyed by their
    /// (possibly module-qualified) name. Never laid out or emitted; each
    /// distinct argument list instantiates one entry of `structs`.
    struct_templates: std.AutoHashMap(DeclId, *ast.Node),
    /// Instantiation identity (§4.3): canonical `InstanceKey` bytes →
    /// instance record. Never keyed by display text.
    instances: std.StringHashMapUnmanaged(InstanceRecord),
    /// Generic function instances registered in `functions`: name → DeclId.
    instance_fns: std.StringHashMapUnmanaged(DeclId),
    /// Call to a generic function → its instance.
    generic_calls: std.AutoHashMap(*ast.Node, GenericCall),
    /// Bare name → every `Type::name` / `module::name` function declaration.
    /// Built once
    /// before the call-graph walk so unqualified edges resolve in O(matches)
    /// instead of rescanning the whole function table per edge.
    method_index: std.StringHashMap(std.ArrayList(DeclId)),
    /// Per-module namespaces (phase D): module key -> short-name -> DeclId.
    /// Built by `buildNamespaces` after registration; the binder maps above
    /// stay as the storage the namespaces index into.
    namespaces: std.StringHashMap(Namespace),
    /// Instances created during typecheck, checked before typecheck ends.
    pending_instances: std.ArrayList(PendingInstance) = .empty,
    /// Methods of generic struct instances that exist but have not been called.
    /// They are registered as functions so calls resolve, but are only
    /// typechecked (and emitted) once something actually calls them — a method
    /// that does not hold for every element type must not break unrelated uses
    /// of the instance (`@sizeOf(Name(u8, 4))` must not typecheck `sum`).
    instance_methods: std.AutoHashMap(DeclId, PendingInstance) = undefined,
    /// Instantiation nesting of the code being checked (0 = not in an instance).
    instance_depth: u32 = 0,
    /// Typecheck only functions reachable from `main` / exported top-level code.
    /// The emitter only lowers reachable functions, so checking the rest was
    /// wasted work — a 2-line file importing the stdlib pulled in ~420 dead
    /// functions. Off for strict builds and for the LSP, which must still
    /// diagnose code nobody calls yet.
    typecheck_reachable_only: bool = false,
    /// Makes type-parameter alias keys unique per instantiation.
    instance_counter: u32 = 0,
    /// Owns the AST copies made for instances.
    generic_arena: std.heap.ArenaAllocator,
    /// Owns type IR for the lifetime of the compile so typecheck/codegen can
    /// share resolved types after analysis.
    type_arena: std.heap.ArenaAllocator,
    /// Owns heap allocations for compile-time evaluated constants (arrays, structs, tuples).
    comptime_arena: std.heap.ArenaAllocator,
    global_vars: std.StringHashMap(void),
    global_types: std.StringHashMap([]const u8),
    /// Canonical types for module-level bindings, dual-written while display
    /// strings are migrated out of typecheck/codegen.
    global_type_irs: std.StringHashMap(ir.Type),
    global_consts: std.StringHashMap(void),
    ready_global_consts: std.StringHashMap(void),
    const_values: std.StringHashMap(const_eval.ConstValue),
    comptime_node_values: std.AutoHashMap(*ast.Node, const_eval.ConstValue),
    native_globals: std.StringHashMap(void),
    /// Native `@extern` declarations keyed by module-qualified source name.
    externs: std.AutoHashMap(DeclId, ExternInfo),
    /// Extern call nodes → qualified extern name, filled by typecheck.
    extern_calls: std.AutoHashMap(*ast.Node, DeclId),
    owned: std.ArrayList([]const u8) = .empty,
    /// Loaded `llts.mod` manifests for bare `@import` resolution.
    packages: package_mod.Cache,
    /// Lazily loaded toolchain library set (`<home>/llts.mod`). Freed in `deinit`.
    toolchain: ?*package_mod.Toolchain = null,
    /// Module prefix (`std/log.lls`) of the declaration currently being
    /// resolved. Used to disambiguate bare type names that suffix-match
    /// structs from several modules (e.g. `Logger` in both `log` and `slog`).
    module_hint: ?[]const u8 = null,
    /// Imported module ASTs (own their arenas). Freed in `deinit`.
    module_docs: std.ArrayList(*ast.Document) = .empty,
    type_of_results: std.AutoHashMap(*ast.Node, []const u8),
    /// Canonical IR type for expression results, dual-written while display
    /// strings are migrated out of the typechecker.
    type_ir_of_results: std.AutoHashMap(*ast.Node, ir.Type),
    /// Resolved call target recorded by typecheck, keyed by the callee node
    /// (a `.primary` or `.member` node): function key plus, for methods, the
    /// receiver passing mode. The native emitter consumes this instead of
    /// re-resolving names, struct layout, and receiver shapes itself.
    call_targets: std.AutoHashMap(*ast.Node, CallTarget),
    /// Statically known function name aliases ($pick = lib.mul).
    fn_aliases: std.StringHashMap([]const u8),
    /// Call nodes whose return value is statically known to be a function name.
    call_return_targets: std.AutoHashMap(*ast.Node, []const u8),
    /// Type-valued node (`@typeOf(x)`, or a type name used as a value) → qualified
    /// display of the type it denotes. Filled by typecheck; read by `typeFromAst`
    /// so type-returning expressions work in every type position.
    type_call_results: std.AutoHashMap(*ast.Node, []const u8),
    /// Canonical IR type for type-valued nodes, dual-written while display
    /// strings are migrated out of the typechecker.
    type_call_ir_results: std.AutoHashMap(*ast.Node, ir.Type),
    /// `T == U` / `T != U` between types, folded at typecheck. Keyed by the
    /// binary's left operand node.
    type_eq_folds: std.AutoHashMap(*ast.Node, bool),
    /// `@if` whose condition folded to a compile-time bool (type comparisons,
    /// boolean literals, `!`/`&&`/`||` over those, and any condition that
    /// constant-evaluates). Keyed by the `if_expr` node. Live arm only is
    /// typechecked and emitted.
    comptime_if_folds: std.AutoHashMap(*ast.Node, bool),
    /// `@switch` whose scrutinee and patterns are all compile-time constants,
    /// mapped to the index (into `Switch.prongs`) of the selected prong. Only
    /// that prong's body is typechecked and emitted; the others are still
    /// parsed and their patterns checked.
    comptime_switch_folds: std.AutoHashMap(*ast.Node, usize),
    /// `@sizeOf(...)` resolved statically at typecheck (call node → bytes).
    size_of_results: std.AutoHashMap(*ast.Node, i32),
    /// `@sendable(...)` resolved statically at typecheck (call node → bool).
    sendable_results: std.AutoHashMap(*ast.Node, bool),
    /// `@alignOf(...)` resolved statically at typecheck (call node → alignment).
    align_of_results: std.AutoHashMap(*ast.Node, i32),
    /// `@nameOf` lowering plan per call node (variant spelling as declared).
    name_of_plans: std.AutoHashMap(*ast.Node, NameOfPlan),
    /// `@fieldCount(...)` resolved statically at typecheck.
    field_count_results: std.AutoHashMap(*ast.Node, i32),
    /// `@fieldName(...)` resolved statically at typecheck (call node → name).
    field_name_results: std.AutoHashMap(*ast.Node, []const u8),
    /// `@fieldOffset(...)` resolved statically at typecheck.
    field_offset_results: std.AutoHashMap(*ast.Node, i32),
    /// `@zeroed(T)` resolved type per call node (checked zeroable at typecheck).
    zeroed_results: std.AutoHashMap(*ast.Node, ir.Type),
    /// `@uninit(T)` resolved type per call node (uninitialized storage, no zero check).
    uninit_results: std.AutoHashMap(*ast.Node, ir.Type),
    for_is_cond: std.AutoHashMap(*const ast.For, void),
    /// Function name → true when the function may add bytes to the frame or
    /// immortal arena, directly or through any resolved callee. Populated by
    /// the allocation-facts pass and consumed by the native emitter's
    /// loop-watermark gate.
    alloc_facts: std.StringHashMap(bool),
    /// Function name → true when the function may spawn a task, directly or
    /// through any resolved callee. A loop that calls such a function must not
    /// rewind its immortal arena: the spawned closure environment can outlive
    /// the iteration even though the call itself returns normally.
    spawn_facts: std.StringHashMap(bool),
    /// Mutation/read facts per local declaration, populated by the
    /// binding-facts analysis pass and consumed by the native emitter.
    binding_facts: std.AutoHashMap(*ast.Node, BindingFacts),
    /// Mutation/read facts per function parameter (keyed by param struct ptr).
    param_facts: std.AutoHashMap(*const ast.Param, BindingFacts),
    /// Mutation/read facts for for-loop captures: for_expr Node → [2]BindingFacts
    /// (index 0 = element capture, index 1 = index capture if present).
    /// Keyed by *ast.Node (the .for_expr node) so the pointer is stable across
    /// traversal (not a stack copy of the interior ast.For struct).
    for_capture_facts: std.AutoHashMap(*const ast.Node, [2]BindingFacts),
    /// Mutation/read facts for @if pipe-value captures: if_expr Node → BindingFacts.
    /// Keyed by *ast.Node (the .if_expr node) for the same stability reason.
    if_capture_facts: std.AutoHashMap(*const ast.Node, BindingFacts),
    /// Control-flow termination per statement/expression node.
    /// A node terminates (true) if control flow cannot fall through past it
    /// (e.g. return, break, continue, call to never, or composite branch termination).
    terminates: std.AutoHashMap(*ast.Node, bool),
    /// Proven arithmetic operations: binary expression node → void.
    /// Present when an operation (+, -, *) is statically proven not to overflow its target width.
    proven_arithmetic: std.AutoHashMap(*ast.Node, void),
    /// Reachability analysis computed during `compiler.analyze`:
    /// maps reachable function and global names from main and top-level entry points.
    reachability: ?reachability.Result = null,
    /// Registered closures and their captured free variables.
    closures: std.AutoHashMap(*ast.Node, ClosureInfo),
    closure_counter: u32 = 0,
    top_level_closure_ids: std.ArrayList(u32) = .empty,
    devirtualized_closures: std.AutoHashMap(*ast.Node, u32),
    /// Initializer node of every local declaration whose address is taken by
    /// `&name` in its function body (computed by `binding_facts`). The storage
    /// must outlive the frame, so the emitter boxes the local in immortal heap
    /// instead of the Zig stack.
    addr_taken_decls: std.AutoHashMap(*const ast.Node, void),
    /// Initializer node of every local that is the root of an `&place`
    /// expression in its function body, whether or not the pointer escapes.
    /// An addressed binding must be writable storage the emitter can hand out
    /// (`var`, not `const`), independent of whether it also needs immortal
    /// storage (`addr_taken_decls`). Recorded by `binding_facts`.
    addressed_decls: std.AutoHashMap(*const ast.Node, void),
    /// Parameters that are the root of an `&place` expression. Same split as
    /// `addressed_decls` vs `addr_taken_params`.
    addressed_params: std.AutoHashMap(*const ast.Param, void),
    /// Parameters whose own storage (`&param`) escapes the function. The native
    /// backend copies parameters into locals, so those copies need the same
    /// immortal boxing as address-taken locals.
    addr_taken_params: std.AutoHashMap(*const ast.Param, void),
    /// Parameters through which a function keeps a pointer it was given. A
    /// caller only has to keep the pointee alive (box its local) when the callee
    /// appears here; the set is closed transitively by `binding_facts`.
    escaping_params: std.AutoHashMap(*const ast.Param, void),
    /// Local slice bindings declared outside a loop and reassigned inside one,
    /// where the old value can be reclaimed (`keep = b`). The emitter deep-
    /// copies assignments into a binding-owned slot and frees the previous one.
    /// Computed by `recycle_facts`; excludes addressed, captured, and published
    /// bindings (see the pass for the exact rule).
    owned_decls: std.AutoHashMap(*const ast.Node, void),
    /// Instance parameters that every call site fills with the same closure
    /// literal, mapped to that closure's id. Recorded by the analysis pass so
    /// the emitter can call the trampoline directly instead of the fat pointer.
    closure_params: std.AutoHashMap(*const ast.Param, u32),
    /// Expressions that name a local bound to a closure literal, mapped to that
    /// declaration and closure. A parameter fed such a variable is as specific
    /// as one fed the literal itself, as long as the binding stays put.
    closure_value_ids: std.AutoHashMap(*ast.Node, ClosureValueRef),
    /// Member expressions (`obj.field`) whose field always holds one closure
    /// literal, mapped to that closure. `decl_node` is the local that owns the
    /// aggregate; an entry survives only while that local is never mutated.
    closure_member_ids: std.AutoHashMap(*ast.Node, ClosureValueRef),
    /// Index expressions (`arr[0]`) whose element always holds one closure
    /// literal, mapped to that closure. Keys are plain element reads of a local
    /// array literal at a compile-time constant index; an entry survives only
    /// while that local is never mutated.
    closure_index_ids: std.AutoHashMap(*ast.Node, ClosureValueRef),
    /// Last AST location seen while compiling — used when a CompileError has no explicit loc.
    diag_path: []const u8 = "",
    diag_line: u32 = 0,
    diag_column: u32 = 0,
    /// Message + location of the last compile failure (owned by the state).
    /// Lets editors/LSP surface type errors without scraping stderr.
    last_error_message: []const u8 = "",
    last_error_path: []const u8 = "",
    last_error_line: u32 = 0,
    last_error_column: u32 = 0,
    /// Active `@import` chain (outermost first). Used while loading modules.
    import_stack: std.ArrayList(ImportFrame) = .empty,
    /// Resolved module path → import site that loaded it (survives after load for compile errors).
    import_from: std.StringHashMap(ImportFrame),
    /// Max loop iterations allowed during constant evaluation.
    comptime_max_loop_iterations: usize = const_eval.DEFAULT_COMPTIME_MAX_LOOP_ITERATIONS,
    /// Variant of the builtin `TargetArch` enum for the target being compiled
    /// (from `--target`, else the host). `@targetArch()` yields it.
    target_arch: []const u8 = "Unknown",
    /// Variant of the builtin `TargetOs` enum for the target being compiled.
    target_os: []const u8 = "Unknown",
    /// Variant of the builtin `TargetFamily` enum (`Unix`, `Windows`, `Wasm`).
    target_family: []const u8 = "Unknown",
    /// Pointer width of the target in bits: `32` or `64`.
    target_bits: i64 = 64,
    /// Normalized target triple (`aarch64-linux`, `x86_64-windows`, …) or the
    /// host triple when `--target` is absent.
    target_triple: []const u8 = "",

    /// Register a source file; returns its index. Dedupes by path.
    /// Owns copies of path and text so they survive after imports are freed.
    pub fn addSource(self: *CompilerState, path: []const u8, text: []const u8) !u16 {
        for (self.sources.items, 0..) |s, i| {
            if (std.mem.eql(u8, s.path, path)) return @intCast(i);
        }
        if (self.sources.items.len >= 65536) return error.TooManyConstants;
        const owned_path = try self.allocator.dupe(u8, path);
        errdefer self.allocator.free(owned_path);
        const owned_text = try self.allocator.dupe(u8, text);
        errdefer self.allocator.free(owned_text);
        try self.sources.append(self.allocator, .{ .path = owned_path, .text = owned_text });
        return @intCast(self.sources.items.len - 1);
    }

    pub fn sourceAt(self: *const CompilerState, idx: u16) SourceFile {
        if (idx < self.sources.items.len) return self.sources.items[idx];
        return .{ .path = self.file, .text = self.source };
    }

    /// Type IR allocator with compile-lifetime ownership.
    pub fn typeAlloc(self: *CompilerState) ir.TypeAlloc {
        return .{ .allocator = self.type_arena.allocator() };
    }

    /// Comptime values allocator with compile-lifetime ownership.
    pub fn comptimeAlloc(self: *CompilerState) std.mem.Allocator {
        return self.comptime_arena.allocator();
    }

    /// Runtime builtins and native extern functions are terminal callables: they
    /// have no LLTS body to typecheck, reach, or emit.
    pub fn isNativeCallable(self: *const CompilerState, name: []const u8) bool {
        if (self.native_globals.contains(name)) return true;
        const ext = self.externDefByName(name) orelse return false;
        return ext.kind == .func;
    }

    /// True when `name` is a native extern data symbol.
    pub fn isExternData(self: *const CompilerState, name: []const u8) bool {
        const ext = self.externDefByName(name) orelse return false;
        return ext.kind == .data;
    }

    /// Intern the identity of the struct declared under `name`. Never parsed
    /// out of a type spelling: the declaration sites are the only callers.
    pub fn structId(self: *CompilerState, name: []const u8) std.mem.Allocator.Error!StructId {
        // Prefer existing .struct_instance (instantiated generic) over .struct_t,
        // ensuring one canonical id per binder name.
        if (self.decls.lookup(.struct_instance, name)) |id| return id;
        if (self.decls.lookup(.struct_t, name)) |id| return id;
        return self.decls.intern(.struct_t, name, null);
    }

    /// Identity of the declaration `(kind, name)`, interned on first sight.
    /// Registration/binding sites only — analyses must not mint identities
    /// from spellings they merely encounter. (Phase A populates this from
    /// `structId()`; phases B–D move the remaining kinds here.)
    pub fn declIdFor(self: *CompilerState, kind: DeclKind, name: []const u8) !DeclId {
        return self.decls.intern(kind, name, null);
    }

    pub fn structDeclId(self: *CompilerState, name: []const u8) !DeclId {
        // Prefer existing .struct_instance (instantiated generic) over .struct_t,
        // ensuring one canonical id per binder name.
        if (self.decls.lookup(.struct_instance, name)) |id| return id;
        if (self.decls.lookup(.struct_t, name)) |id| return id;
        return self.decls.intern(.struct_t, name, null);
    }

    pub fn enumDeclId(self: *CompilerState, name: []const u8) !DeclId {
        return self.decls.intern(.enum_t, name, null);
    }

    pub fn typedefDeclId(self: *CompilerState, name: []const u8) !DeclId {
        return self.decls.intern(.typedef_t, name, null);
    }

    pub fn errorSetDeclId(self: *CompilerState, name: []const u8) !DeclId {
        return self.decls.intern(.error_set_t, name, null);
    }

    pub fn unionDeclId(self: *CompilerState, name: []const u8) !DeclId {
        return self.decls.intern(.union_t, name, null);
    }

    pub fn funcDeclId(self: *CompilerState, name: []const u8) !DeclId {
        return self.decls.intern(.func, name, null);
    }

    pub fn externDeclId(self: *CompilerState, name: []const u8) !DeclId {
        return self.decls.intern(.extern_fn, name, null);
    }

    /// Identity of a generic struct instance, linked to its template so
    /// capability lookup can follow `decl.template`.
    pub fn instanceStructId(self: *CompilerState, template_name: []const u8, instance_name: []const u8) !DeclId {
        const tmpl = try self.structDeclId(template_name);
        const id = try self.decls.intern(.struct_instance, instance_name, null);
        self.decls.setTemplate(id, tmpl);
        return id;
    }

    /// Identity of an enum variant. The variant's display name is
    /// `"<Enum>.<Variant>"`, parented on the enum declaration.
    pub fn enumVariantDeclId(self: *CompilerState, enum_name: []const u8, variant: []const u8) !DeclId {
        const enm = try self.enumDeclId(enum_name);
        return self.variantDeclId(.enum_variant, enm, variant);
    }

    pub fn errorVariantDeclId(self: *CompilerState, set_name: []const u8, variant: []const u8) !DeclId {
        const set = try self.errorSetDeclId(set_name);
        return self.variantDeclId(.error_variant, set, variant);
    }

    fn variantDeclId(self: *CompilerState, kind: DeclKind, parent: DeclId, variant: []const u8) !DeclId {
        const key = try std.fmt.allocPrint(self.allocator, "{s}.{s}", .{ self.decls.displayName(parent), variant });
        if (self.decls.lookup(kind, key)) |id| {
            self.allocator.free(key);
            return id;
        }
        const id = try self.decls.intern(kind, key, null);
        self.decls.setParent(id, parent);
        try self.owned.append(self.allocator, key);
        return id;
    }

    // ── ID-keyed accessors (phase B two-hop through the binder maps) ──

    pub fn structDefById(self: *CompilerState, id: DeclId) ?*StructDef {
        return self.structs.getPtr(id);
    }

    // ── Binder resolution for structs (phase D.5; see error sets) ──
    // Instances share this storage under `.struct_instance` identities.

    pub fn structIdExact(self: *const CompilerState, name: []const u8) ?DeclId {
        // A def-less `.struct_t` twin can exist under an instance's name
        // (`ir.namedType` interns `.struct_t` for any nominal spelling, e.g.
        // a `Group(K, V)` display probed before instantiation). Prefer the
        // kind that actually carries a StructDef; never let the twin shadow
        // the registered instance.
        if (self.decls.lookup(.struct_instance, name)) |id| {
            if (self.structs.contains(id)) return id;
        }
        if (self.decls.lookup(.struct_t, name)) |id| {
            if (self.structs.contains(id)) return id;
        }
        return null;
    }

    pub fn hasStructExact(self: *const CompilerState, name: []const u8) bool {
        return self.structIdExact(name) != null;
    }

    pub fn structIdByName(self: *const CompilerState, name: []const u8) ?DeclId {
        if (self.structIdExact(name)) |id| return id;
        return switch (self.resolveScoped(.struct_t, name, self.currentModuleKey())) {
            .found => |id| if (self.structs.contains(id)) id else null,
            else => null,
        };
    }

    pub fn structDefByName(self: *const CompilerState, name: []const u8) ?StructDef {
        const id = self.structIdByName(name) orelse return null;
        return self.structs.get(id);
    }

    pub fn structDefPtrByName(self: *const CompilerState, name: []const u8) ?*StructDef {
        const id = self.structIdExact(name) orelse return null;
        return @constCast(self).structs.getPtr(id);
    }

    pub fn funcDefById(self: *CompilerState, id: DeclId) ?*FunctionDef {
        return self.functions.getPtr(id);
    }

    // ── Binder resolution for functions (phase D.5; see error sets) ──

    pub fn funcIdExact(self: *const CompilerState, name: []const u8) ?DeclId {
        const id = self.decls.lookup(.func, name) orelse return null;
        return if (self.functions.contains(id)) id else null;
    }

    pub fn hasFuncExact(self: *const CompilerState, name: []const u8) bool {
        return self.funcIdExact(name) != null;
    }

    pub fn funcIdByName(self: *const CompilerState, name: []const u8) ?DeclId {
        if (self.funcIdExact(name)) |id| return id;
        return switch (self.resolveScoped(.func, name, self.currentModuleKey())) {
            .found => |id| if (self.functions.contains(id)) id else null,
            else => null,
        };
    }

    pub fn funcDefByName(self: *const CompilerState, name: []const u8) ?FunctionDef {
        const id = self.funcIdByName(name) orelse return null;
        return self.functions.get(id);
    }

    pub fn funcDefPtrByName(self: *const CompilerState, name: []const u8) ?*FunctionDef {
        const id = self.funcIdExact(name) orelse return null;
        return @constCast(self).functions.getPtr(id);
    }

    // ── Binder resolution for externs (phase D.5; see error sets) ──
    // Function externs carry `.extern_fn` identities, data externs
    // `.extern_data`; both live in the `.extern_fn` namespace kind.

    pub fn externIdExact(self: *const CompilerState, name: []const u8) ?DeclId {
        const id = self.decls.lookup(.extern_fn, name) orelse
            self.decls.lookup(.extern_data, name) orelse return null;
        return if (self.externs.contains(id)) id else null;
    }

    pub fn hasExternExact(self: *const CompilerState, name: []const u8) bool {
        return self.externIdExact(name) != null;
    }

    pub fn externIdByName(self: *const CompilerState, name: []const u8) ?DeclId {
        if (self.externIdExact(name)) |id| return id;
        return switch (self.resolveScoped(.extern_fn, name, self.currentModuleKey())) {
            .found => |id| if (self.externs.contains(id)) id else null,
            else => null,
        };
    }

    pub fn externDefByName(self: *const CompilerState, name: []const u8) ?ExternInfo {
        const id = self.externIdByName(name) orelse return null;
        return self.externs.get(id);
    }

    pub fn externDefPtrByName(self: *const CompilerState, name: []const u8) ?*ExternInfo {
        const id = self.externIdExact(name) orelse return null;
        return @constCast(self).externs.getPtr(id);
    }

    // ── Binder resolution for template/node registries (phase D.5) ──

    pub fn hasStructTemplateExact(self: *const CompilerState, name: []const u8) bool {
        const id = self.decls.lookup(.struct_t, name) orelse return false;
        return self.struct_templates.contains(id);
    }

    pub fn structTemplateNodeByName(self: *const CompilerState, name: []const u8) ?*ast.Node {
        if (self.decls.lookup(.struct_t, name)) |id| {
            if (self.struct_templates.get(id)) |n| return n;
        }
        return switch (self.resolveScoped(.struct_t, name, self.currentModuleKey())) {
            .found => |id| self.struct_templates.get(id),
            else => null,
        };
    }

    pub fn hasFuncTemplateExact(self: *const CompilerState, name: []const u8) bool {
        const id = self.decls.lookup(.func, name) orelse return false;
        return self.templates.contains(id);
    }

    pub fn funcTemplateNodeByName(self: *const CompilerState, name: []const u8) ?*ast.Node {
        if (self.decls.lookup(.func, name)) |id| {
            if (self.templates.get(id)) |n| return n;
        }
        return switch (self.resolveScoped(.func, name, self.currentModuleKey())) {
            .found => |id| self.templates.get(id),
            else => null,
        };
    }

    pub fn structNodeByName(self: *const CompilerState, name: []const u8) ?*ast.Node {
        if (self.structIdExact(name)) |id| {
            if (self.struct_nodes.get(id)) |n| return n;
        }
        return switch (self.resolveScoped(.struct_t, name, self.currentModuleKey())) {
            .found => |id| self.struct_nodes.get(id),
            else => null,
        };
    }

    pub fn enumDefById(self: *CompilerState, id: DeclId) ?*EnumDef {
        return self.enums.getPtr(id);
    }

    // ── Binder resolution for enums (phase D.5; see error sets) ──

    pub fn enumIdExact(self: *const CompilerState, name: []const u8) ?DeclId {
        const id = self.decls.lookup(.enum_t, name) orelse return null;
        return if (self.enums.contains(id)) id else null;
    }

    pub fn hasEnumExact(self: *const CompilerState, name: []const u8) bool {
        return self.enumIdExact(name) != null;
    }

    pub fn enumIdByName(self: *const CompilerState, name: []const u8) ?DeclId {
        if (self.enumIdExact(name)) |id| return id;
        return switch (self.resolveScoped(.enum_t, name, self.currentModuleKey())) {
            .found => |id| if (self.enums.contains(id)) id else null,
            else => null,
        };
    }

    pub fn enumDefByName(self: *const CompilerState, name: []const u8) ?EnumDef {
        const id = self.enumIdByName(name) orelse return null;
        return self.enums.get(id);
    }

    pub fn errorSetDefById(self: *CompilerState, id: DeclId) ?*ErrorSetDef {
        return self.error_sets.getPtr(id);
    }

    // ── Binder resolution for error sets (phase D.5) ──
    // Storage is ID-keyed; these helpers are the sanctioned name->DeclId hop
    // (exact interned key first, then scoped resolution). Exact-only
    // predicates preserve the pre-rekey `contains` semantics at call sites
    // that intern by the name afterwards.

    pub fn errorSetIdExact(self: *const CompilerState, name: []const u8) ?DeclId {
        const id = self.decls.lookup(.error_set_t, name) orelse return null;
        return if (self.error_sets.contains(id)) id else null;
    }

    pub fn hasErrorSetExact(self: *const CompilerState, name: []const u8) bool {
        return self.errorSetIdExact(name) != null;
    }

    pub fn errorSetIdByName(self: *const CompilerState, name: []const u8) ?DeclId {
        if (self.errorSetIdExact(name)) |id| return id;
        return switch (self.resolveScoped(.error_set_t, name, self.currentModuleKey())) {
            .found => |id| if (self.error_sets.contains(id)) id else null,
            else => null,
        };
    }

    pub fn errorSetDefByName(self: *const CompilerState, name: []const u8) ?ErrorSetDef {
        const id = self.errorSetIdByName(name) orelse return null;
        return self.error_sets.get(id);
    }

    pub fn typedefDefById(self: *CompilerState, id: DeclId) ?*TypeDef {
        return self.typedefs.getPtr(id);
    }

    // ── Binder resolution for typedefs (phase D.5; see error sets) ──

    pub fn typedefIdExact(self: *const CompilerState, name: []const u8) ?DeclId {
        const id = self.decls.lookup(.typedef_t, name) orelse return null;
        return if (self.typedefs.contains(id)) id else null;
    }

    pub fn hasTypedefExact(self: *const CompilerState, name: []const u8) bool {
        return self.typedefIdExact(name) != null;
    }

    pub fn typedefIdByName(self: *const CompilerState, name: []const u8) ?DeclId {
        if (self.typedefIdExact(name)) |id| return id;
        return switch (self.resolveScoped(.typedef_t, name, self.currentModuleKey())) {
            .found => |id| if (self.typedefs.contains(id)) id else null,
            else => null,
        };
    }

    pub fn typedefDefByName(self: *const CompilerState, name: []const u8) ?TypeDef {
        const id = self.typedefIdByName(name) orelse return null;
        return self.typedefs.get(id);
    }

    pub fn typedefDefPtrByName(self: *const CompilerState, name: []const u8) ?*TypeDef {
        const id = self.typedefIdExact(name) orelse return null;
        // Storage is mutated through this pointer during compilation, so the
        // const view is only a typing convenience at call sites that already
        // hold `*CompilerState` semantics via the node being compiled.
        return @constCast(self).typedefs.getPtr(id);
    }

    pub fn unionDefById(self: *CompilerState, id: DeclId) ?*UnionDef {
        return self.unions.getPtr(id);
    }

    /// Display name of a declaration identity (diagnostics/printer only).
    pub fn declName(self: *const CompilerState, id: DeclId) []const u8 {
        return self.decls.displayName(id);
    }

    // ── Per-module namespaces (phase D) ──
    //
    // Binder step only: registration has already qualified every imported
    // declaration as `{module}::{short}` (entry-module declarations stay
    // bare). `buildNamespaces` indexes those keys by (module, short) and
    // records `Decl.parent` (module for top-level decls, struct for
    // methods). Resolution below answers "which declaration does this
    // unqualified spelling denote here?" — scope first, ambiguity as an
    // error signal, never a hidden tie-break.

    /// Split a qualified binder key into (module, short). Bare names belong
    /// to the entry module. Returns null for synthetic keys (instances,
    /// shape/tuple layouts) and function-scoped keys, which are not module
    /// declarations. The caller decides whether a short still containing
    /// `::` is a method (parent = struct) or a local scope (skip).
    fn splitQualified(self: *const CompilerState, name: []const u8) ?struct { module: []const u8, short: []const u8 } {
        if (name.len == 0) return null;
        if (name[0] == '{' or name[0] == '[') return null;
        if (std.mem.indexOfScalar(u8, name, '(') != null) return null;
        if (std.mem.indexOf(u8, name, "::")) |idx| {
            const module = name[0..idx];
            const short = name[idx + 2 ..];
            if (module.len == 0 or short.len == 0) return null;
            if (std.mem.indexOfScalar(u8, module, '<') != null) return null; // local scope key
            return .{ .module = module, .short = short };
        }
        return .{ .module = self.file, .short = name };
    }

    fn namespaceFor(self: *CompilerState, module: []const u8) !*Namespace {
        const gop = try self.namespaces.getOrPut(module);
        if (!gop.found_existing) {
            const mod_name = try std.fmt.allocPrint(self.allocator, "module:{s}", .{module});
            try self.owned.append(self.allocator, mod_name);
            const module_id = try self.decls.intern(.module, mod_name, null);
            gop.value_ptr.* = .{
                .module = module,
                .module_id = module_id,
                .structs = std.StringHashMap(DeclId).init(self.allocator),
                .enums = std.StringHashMap(DeclId).init(self.allocator),
                .error_sets = std.StringHashMap(DeclId).init(self.allocator),
                .typedefs = std.StringHashMap(DeclId).init(self.allocator),
                .funcs = std.StringHashMap(DeclId).init(self.allocator),
                .externs = std.StringHashMap(DeclId).init(self.allocator),
            };
        }
        return gop.value_ptr;
    }

    fn registerInNamespace(self: *CompilerState, kind: NamespaceKind, qualified: []const u8, id: DeclId) !void {
        const parts = self.splitQualified(qualified) orelse return;
        if (std.mem.indexOf(u8, parts.short, "::") != null) {
            // Method (`Module::Struct::method`): parent is the struct decl.
            // Anything else with a second `::` is a function-scoped key.
            if (kind == .func) {
                if (std.mem.lastIndexOf(u8, qualified, "::")) |last| {
                    const struct_name = qualified[0..last];
                    const sid = self.decls.lookup(.struct_t, struct_name) orelse
                        self.decls.lookup(.struct_instance, struct_name);
                    if (sid) |s| self.decls.setParent(id, s);
                }
            }
            return;
        }
        const ns = try self.namespaceFor(parts.module);
        try ns.mapFor(kind).put(parts.short, id);
        self.decls.setParent(id, ns.module_id);
    }

    /// (Re)build every module namespace from the binder maps and record
    /// declaration parents. Idempotent; call after each registration phase
    /// that adds declarations (source types/functions, then externs).
    pub fn buildNamespaces(self: *CompilerState) !void {
        var existing = self.namespaces.iterator();
        while (existing.next()) |e| e.value_ptr.deinit();
        self.namespaces.clearRetainingCapacity();

        var sit = self.structs.keyIterator();
        while (sit.next()) |kid| {
            try self.registerInNamespace(.struct_t, self.declName(kid.*), kid.*);
        }
        var stit = self.struct_templates.keyIterator();
        while (stit.next()) |kid| {
            try self.registerInNamespace(.struct_t, self.declName(kid.*), kid.*);
        }
        var eit = self.enums.keyIterator();
        while (eit.next()) |kid| {
            try self.registerInNamespace(.enum_t, self.declName(kid.*), kid.*);
        }
        var rit = self.error_sets.keyIterator();
        while (rit.next()) |kid| {
            const qname = self.declName(kid.*);
            // Synthetic merged sets (`A&B`) are not source declarations.
            if (std.mem.indexOfScalar(u8, qname, '&') != null) continue;
            try self.registerInNamespace(.error_set_t, qname, kid.*);
        }
        var tit = self.typedefs.keyIterator();
        while (tit.next()) |kid| {
            try self.registerInNamespace(.typedef_t, self.declName(kid.*), kid.*);
        }
        var fit = self.functions.keyIterator();
        while (fit.next()) |kid| {
            try self.registerInNamespace(.func, self.declName(kid.*), kid.*);
        }
        var tmpl = self.templates.keyIterator();
        while (tmpl.next()) |kid| {
            try self.registerInNamespace(.func, self.declName(kid.*), kid.*);
        }
        var xit = self.externs.keyIterator();
        while (xit.next()) |kid| {
            try self.registerInNamespace(.extern_fn, self.declName(kid.*), kid.*);
        }
    }

    pub const ScopedResolution = union(enum) {
        found: DeclId,
        ambiguous: void,
        not_found: void,
    };

    /// How many distinct declarations answer to `short` in `kind`'s
    /// namespaces (diagnostics for ambiguity).
    pub fn scopedCandidateCount(self: *const CompilerState, kind: NamespaceKind, short: []const u8) usize {
        var count: usize = 0;
        var nit = self.namespaces.iterator();
        while (nit.next()) |e| {
            if (e.value_ptr.mapForConst(kind).contains(short)) count += 1;
        }
        return count;
    }

    /// Scope resolution for an unqualified spelling (phase D): the writing
    /// module's namespace first, then the entry module (prelude), then a
    /// program-wide unique candidate. More than one candidate is
    /// `.ambiguous` — callers with a diagnostic slot report it; soft
    /// lookups treat it as a miss. Adding a module can turn a unique
    /// resolution ambiguous, but can never silently rebind it.
    pub fn resolveScoped(self: *const CompilerState, kind: NamespaceKind, short: []const u8, module_key: ?[]const u8) ScopedResolution {
        if (short.len == 0) return .not_found;
        if (std.mem.indexOf(u8, short, "::") != null) return .not_found;
        if (std.mem.indexOfScalar(u8, short, '(') != null) return .not_found;

        if (module_key) |mk| {
            if (self.namespaces.get(mk)) |ns| {
                if (ns.mapForConst(kind).get(short)) |id| return .{ .found = id };
            }
        }
        // Prelude: the entry module's own declarations.
        if (self.file.len > 0) {
            if (self.namespaces.get(self.file)) |ns| {
                if (ns.mapForConst(kind).get(short)) |id| return .{ .found = id };
            }
        }
        var found: ?DeclId = null;
        var nit = self.namespaces.iterator();
        while (nit.next()) |e| {
            if (e.value_ptr.mapForConst(kind).get(short)) |id| {
                if (found != null and found.? != id) return .ambiguous;
                found = id;
            }
        }
        if (found) |id| return .{ .found = id };
        return .not_found;
    }

    /// Module key currently being resolved (set from declaration/call-site
    /// locations). Null when no location has been noted yet.
    pub fn currentModuleKey(self: *const CompilerState) ?[]const u8 {
        if (self.module_hint) |h| {
            if (h.len > 0) return h;
        }
        if (self.diag_path.len > 0) return self.diag_path;
        return null;
    }

    /// Module key of the module declaring `func_name`, via its stored
    /// `Decl.parent` (phase D). Null for methods (parent is the struct),
    /// instances, and unknown functions.
    pub fn moduleKeyOfFunc(self: *const CompilerState, func_name: []const u8) ?[]const u8 {
        const id = self.decls.lookup(.func, func_name) orelse return null;
        const d = self.decls.get(id) orelse return null;
        const parent = d.parent orelse return null;
        const pd = self.decls.get(parent) orelse return null;
        if (pd.kind != .module) return null;
        const name = pd.name;
        if (std.mem.startsWith(u8, name, "module:")) return name["module:".len..];
        return name;
    }

    /// Struct declaration owning `func_name` (a method), via stored
    /// `Decl.parent`. Null for module-level functions and unknowns.
    pub fn ownerStructOfFunc(self: *const CompilerState, func_name: []const u8) ?DeclId {
        const id = self.decls.lookup(.func, func_name) orelse return null;
        const d = self.decls.get(id) orelse return null;
        const parent = d.parent orelse return null;
        const pd = self.decls.get(parent) orelse return null;
        if (pd.kind == .struct_t or pd.kind == .struct_instance) return parent;
        return null;
    }

    /// Register the compiler-owned extern behind `@spawn`
    /// (`__llts_spawn` -> runtime symbol `llts_pool_spawn`). Its parameter is
    /// the escaping `@task` type, exactly as a user-declared extern would be;
    /// no library declaration is involved, so `@spawn` works in a file with
    /// no imports.
    pub fn registerBuiltinSpawnExtern(self: *CompilerState) !void {
        if (self.hasExternExact(builtin_spawn_name)) return;
        const ta = self.type_arena.allocator();
        const ret = try ta.create(ir.Type);
        ret.* = ir.TVoid;
        const task: ir.Type = .{ .func = .{
            .params = &.{},
            .ret = ret,
            .variadic = false,
            .param_is_optional = &.{},
            .escaping = true,
        } };
        // `params` is freed with the base allocator in `deinit`; the
        // synthetic node is arena-owned and freed with the type arena.
        const params = try self.allocator.alloc(ExternParam, 1);
        params[0] = .{ .name = "task", .ctype = .{ .func_ptr = task } };
        const node = try ta.create(ast.Node);
        node.* = .{ .extern_decl = .{
            .name = builtin_spawn_name,
            .symbol = builtin_spawn_symbol,
            .abi = "c",
            .kind = .func,
            .params = &.{},
            .loc = .{},
        } };
        const xid = try self.externDeclId(builtin_spawn_name);
        try self.externs.put(xid, .{
            .source_name = builtin_spawn_name,
            .symbol = builtin_spawn_symbol,
            .abi = "c",
            .kind = .func,
            .params = params,
            .ret = .{ .scalar = ir.TVoid },
            .is_c_variadic = false,
            .is_public = false,
            .loc = .{},
            .node = node,
        });
    }

    /// Set the target description from a target triple (`aarch64-linux-gnu`,
    /// `x86_64-unknown-linux-gnu`, `wasm32-wasi`, …). Every token is scanned so
    /// a vendor component does not hide the OS; unrecognized parts map to
    /// `Unknown`.
    pub fn setTargetTriple(self: *CompilerState, triple: []const u8) !void {
        if (self.target_triple.len > 0) self.allocator.free(@constCast(self.target_triple));
        self.target_triple = try self.allocator.dupe(u8, triple);

        var arch: ?[]const u8 = null;
        var os: ?[]const u8 = null;
        var it = std.mem.splitScalar(u8, triple, '-');
        while (it.next()) |tok| {
            if (tok.len == 0) continue;
            if (arch == null) {
                if (archVariantForToken(tok)) |v| arch = v;
            }
            if (os == null) {
                const base = if (std.mem.indexOfScalar(u8, tok, '.')) |dot| tok[0..dot] else tok;
                if (osVariantForToken(base)) |v| os = v;
            }
        }
        self.target_arch = arch orelse "Unknown";
        self.target_os = os orelse "Unknown";
        self.target_family = familyVariantForOs(self.target_os);
        self.target_bits = bitsForArch(self.target_arch);
    }

    pub fn targetArchTag(self: *const CompilerState) i32 {
        return enumTag(self, "TargetArch", self.target_arch, target_arch_variants);
    }

    pub fn targetOsTag(self: *const CompilerState) i32 {
        return enumTag(self, "TargetOs", self.target_os, target_os_variants);
    }

    pub fn targetFamilyTag(self: *const CompilerState) i32 {
        return enumTag(self, "TargetFamily", self.target_family, target_family_variants);
    }

    /// Lazily load the toolchain library set (`<home>/llts.mod`) once per state.
    pub fn getToolchain(self: *CompilerState) !?*package_mod.Toolchain {
        if (self.toolchain) |tc| return tc;
        const home_opt = resources.findHome(self.allocator) catch return null;
        const home = home_opt orelse return null;
        defer self.allocator.free(home);
        const loaded = package_mod.loadToolchain(self.allocator, home) catch return null;
        const tc = loaded orelse return null;
        const owned = try self.allocator.create(package_mod.Toolchain);
        owned.* = tc;
        self.toolchain = owned;
        return owned;
    }
};

pub fn create(allocator: std.mem.Allocator) !CompilerState {
    var max_iters: usize = const_eval.DEFAULT_COMPTIME_MAX_LOOP_ITERATIONS;
    if (sys.getenv("LLTS_COMPTIME_MAX_LOOP_ITERATIONS")) |env_val| {
        if (std.fmt.parseInt(usize, env_val, 10)) |v| {
            max_iters = v;
        } else |_| {}
    }

    var state: CompilerState = .{
        .allocator = allocator,
        .addr_taken_decls = std.AutoHashMap(*const ast.Node, void).init(allocator),
        .addressed_decls = std.AutoHashMap(*const ast.Node, void).init(allocator),
        .addressed_params = std.AutoHashMap(*const ast.Param, void).init(allocator),
        .addr_taken_params = std.AutoHashMap(*const ast.Param, void).init(allocator),
        .escaping_params = std.AutoHashMap(*const ast.Param, void).init(allocator),
        .owned_decls = std.AutoHashMap(*const ast.Node, void).init(allocator),
        .closure_params = std.AutoHashMap(*const ast.Param, u32).init(allocator),
        .closure_value_ids = std.AutoHashMap(*ast.Node, ClosureValueRef).init(allocator),
        .closure_member_ids = std.AutoHashMap(*ast.Node, ClosureValueRef).init(allocator),
        .closure_index_ids = std.AutoHashMap(*ast.Node, ClosureValueRef).init(allocator),
        .exports = std.StringHashMap(void).init(allocator),
        .comptime_max_loop_iterations = max_iters,
        .functions = std.AutoHashMap(DeclId, FunctionDef).init(allocator),
        .structs = std.AutoHashMap(DeclId, StructDef).init(allocator),
        .decls = decls_mod.DeclTable.init(allocator),
        .struct_nodes = std.AutoHashMap(DeclId, *ast.Node).init(allocator),
        .unions = std.AutoHashMap(DeclId, UnionDef).init(allocator),
        .enums = std.AutoHashMap(DeclId, EnumDef).init(allocator),
        .error_sets = std.AutoHashMap(DeclId, ErrorSetDef).init(allocator),
        .typedefs = std.AutoHashMap(DeclId, TypeDef).init(allocator),
        .local_type_decls = std.AutoHashMap(*const ast.TypeDecl, void).init(allocator),
        .templates = std.AutoHashMap(DeclId, *ast.Node).init(allocator),
        .struct_templates = std.AutoHashMap(DeclId, *ast.Node).init(allocator),
        .instances = .{},
        .instance_fns = .{},
        .generic_calls = std.AutoHashMap(*ast.Node, GenericCall).init(allocator),
        .instance_methods = std.AutoHashMap(DeclId, PendingInstance).init(allocator),
        .method_index = std.StringHashMap(std.ArrayList(DeclId)).init(allocator),
        .namespaces = std.StringHashMap(Namespace).init(allocator),
        .generic_arena = std.heap.ArenaAllocator.init(allocator),
        .type_arena = std.heap.ArenaAllocator.init(allocator),
        .comptime_arena = std.heap.ArenaAllocator.init(allocator),
        .global_vars = std.StringHashMap(void).init(allocator),
        .global_types = std.StringHashMap([]const u8).init(allocator),
        .global_type_irs = std.StringHashMap(ir.Type).init(allocator),
        .global_consts = std.StringHashMap(void).init(allocator),
        .ready_global_consts = std.StringHashMap(void).init(allocator),
        .const_values = std.StringHashMap(const_eval.ConstValue).init(allocator),
        .comptime_node_values = std.AutoHashMap(*ast.Node, const_eval.ConstValue).init(allocator),
        .native_globals = std.StringHashMap(void).init(allocator),
        .externs = std.AutoHashMap(DeclId, ExternInfo).init(allocator),
        .extern_calls = std.AutoHashMap(*ast.Node, DeclId).init(allocator),
        .packages = package_mod.Cache.init(allocator),
        .type_of_results = std.AutoHashMap(*ast.Node, []const u8).init(allocator),
        .type_ir_of_results = std.AutoHashMap(*ast.Node, ir.Type).init(allocator),
        .call_targets = std.AutoHashMap(*ast.Node, CallTarget).init(allocator),
        .fn_aliases = std.StringHashMap([]const u8).init(allocator),
        .call_return_targets = std.AutoHashMap(*ast.Node, []const u8).init(allocator),
        .type_call_results = std.AutoHashMap(*ast.Node, []const u8).init(allocator),
        .type_call_ir_results = std.AutoHashMap(*ast.Node, ir.Type).init(allocator),
        .type_eq_folds = std.AutoHashMap(*ast.Node, bool).init(allocator),
        .comptime_if_folds = std.AutoHashMap(*ast.Node, bool).init(allocator),
        .comptime_switch_folds = std.AutoHashMap(*ast.Node, usize).init(allocator),
        .size_of_results = std.AutoHashMap(*ast.Node, i32).init(allocator),
        .sendable_results = std.AutoHashMap(*ast.Node, bool).init(allocator),
        .align_of_results = std.AutoHashMap(*ast.Node, i32).init(allocator),
        .name_of_plans = std.AutoHashMap(*ast.Node, NameOfPlan).init(allocator),
        .field_count_results = std.AutoHashMap(*ast.Node, i32).init(allocator),
        .field_name_results = std.AutoHashMap(*ast.Node, []const u8).init(allocator),
        .field_offset_results = std.AutoHashMap(*ast.Node, i32).init(allocator),
        .zeroed_results = std.AutoHashMap(*ast.Node, ir.Type).init(allocator),
        .uninit_results = std.AutoHashMap(*ast.Node, ir.Type).init(allocator),
        .for_is_cond = std.AutoHashMap(*const ast.For, void).init(allocator),
        .alloc_facts = std.StringHashMap(bool).init(allocator),
        .spawn_facts = std.StringHashMap(bool).init(allocator),
        .binding_facts = std.AutoHashMap(*ast.Node, BindingFacts).init(allocator),
        .param_facts = std.AutoHashMap(*const ast.Param, BindingFacts).init(allocator),
        .for_capture_facts = std.AutoHashMap(*const ast.Node, [2]BindingFacts).init(allocator),
        .if_capture_facts = std.AutoHashMap(*const ast.Node, BindingFacts).init(allocator),
        .terminates = std.AutoHashMap(*ast.Node, bool).init(allocator),
        .proven_arithmetic = std.AutoHashMap(*ast.Node, void).init(allocator),
        .closures = std.AutoHashMap(*ast.Node, ClosureInfo).init(allocator),
        .devirtualized_closures = std.AutoHashMap(*ast.Node, u32).init(allocator),
        .import_from = std.StringHashMap(ImportFrame).init(allocator),
    };
    try state.native_globals.put("print", {});
    try state.native_globals.put("panic", {});
    try state.native_globals.put("assert", {});
    try state.native_globals.put("error", {});
    try state.registerBuiltinSpawnExtern();
    try putStruct(&state, "string", &.{ .{ "ptr", "int" }, .{ "len", "int" } });
    try putStruct(&state, "error", &.{.{ "message", "string" }});
    try putEnum(&state, "TargetArch", target_arch_variants);
    try putEnum(&state, "TargetOs", target_os_variants);
    try putEnum(&state, "TargetFamily", target_family_variants);
    // Default to the host target; `compiler.analyze` overrides this from
    // `--target` when one is given.
    const builtin = @import("builtin");
    const host_arch = @tagName(builtin.target.cpu.arch);
    const host_os = @tagName(builtin.os.tag);
    state.target_arch = archVariantForToken(host_arch) orelse "Unknown";
    state.target_os = osVariantForToken(host_os) orelse "Unknown";
    state.target_family = familyVariantForOs(state.target_os);
    state.target_bits = @intCast(@sizeOf(usize) * 8);
    state.target_triple = try std.fmt.allocPrint(state.allocator, "{s}-{s}", .{ host_arch, host_os });
    return state;
}

/// Variants of the builtin `TargetArch` enum (see `@targetArch`).
pub const target_arch_variants: []const []const u8 = &.{
    "X86_64", "Aarch64", "X86",       "Arm",       "Riscv64", "Riscv32",
    "Wasm32", "Wasm64",  "PowerPc64", "PowerPc32", "S390x",   "Unknown",
};

/// Variants of the builtin `TargetOs` enum (see `@targetOs`).
pub const target_os_variants: []const []const u8 = &.{
    "Linux",     "Macos",   "Windows", "Freebsd", "Openbsd", "Netbsd",
    "Dragonfly", "Solaris", "Android", "Ios",     "Wasi",    "Emscripten",
    "Uefi",      "Plan9",   "Unknown",
};

/// Variants of the builtin `TargetFamily` enum (see `@targetFamily`).
pub const target_family_variants: []const []const u8 = &.{
    "Unix", "Windows", "Wasm", "Unknown",
};

/// `TargetFamily` variant implied by a `TargetOs` variant name.
pub fn familyVariantForOs(os_variant: []const u8) []const u8 {
    if (std.mem.eql(u8, os_variant, "Windows")) return "Windows";
    if (std.mem.eql(u8, os_variant, "Wasi") or std.mem.eql(u8, os_variant, "Emscripten")) return "Wasm";
    if (std.mem.eql(u8, os_variant, "Linux") or std.mem.eql(u8, os_variant, "Macos") or
        std.mem.eql(u8, os_variant, "Freebsd") or std.mem.eql(u8, os_variant, "Openbsd") or
        std.mem.eql(u8, os_variant, "Netbsd") or std.mem.eql(u8, os_variant, "Dragonfly") or
        std.mem.eql(u8, os_variant, "Solaris") or std.mem.eql(u8, os_variant, "Android") or
        std.mem.eql(u8, os_variant, "Ios") or std.mem.eql(u8, os_variant, "Plan9")) return "Unix";
    return "Unknown";
}

/// Pointer width in bits implied by a `TargetArch` variant name.
pub fn bitsForArch(arch_variant: []const u8) i64 {
    if (std.mem.eql(u8, arch_variant, "X86") or std.mem.eql(u8, arch_variant, "Arm") or
        std.mem.eql(u8, arch_variant, "Riscv32") or std.mem.eql(u8, arch_variant, "Wasm32") or
        std.mem.eql(u8, arch_variant, "PowerPc32")) return 32;
    return 64;
}

fn putEnum(state: *CompilerState, name: []const u8, variants: []const []const u8) !void {
    var map = std.StringHashMap(i32).init(state.allocator);
    errdefer map.deinit();
    for (variants, 0..) |variant, i| try map.put(variant, @intCast(i));
    const eid = try state.enumDeclId(name);
    try state.enums.put(eid, .{ .name = name, .variants = map });
}

fn enumTag(state: *const CompilerState, enum_name: []const u8, variant: []const u8, variants: []const []const u8) i32 {
    if (state.enumDefByName(enum_name)) |def| {
        if (def.variants.get(variant)) |tag| return tag;
    }
    for (variants, 0..) |v, i| {
        if (std.mem.eql(u8, v, variant)) return @intCast(i);
    }
    return 0;
}

/// Map a target-triple arch token (or a host `Cpu.Arch` tag name) to a
/// `TargetArch` variant.
pub fn archVariantForToken(tok: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, tok, "x86_64")) return "X86_64";
    if (std.mem.startsWith(u8, tok, "aarch64")) return "Aarch64";
    if (std.mem.eql(u8, tok, "x86") or std.mem.eql(u8, tok, "i386") or
        std.mem.eql(u8, tok, "i486") or std.mem.eql(u8, tok, "i586") or
        std.mem.eql(u8, tok, "i686")) return "X86";
    if (std.mem.startsWith(u8, tok, "arm") or std.mem.startsWith(u8, tok, "thumb")) return "Arm";
    if (std.mem.startsWith(u8, tok, "riscv64")) return "Riscv64";
    if (std.mem.startsWith(u8, tok, "riscv32")) return "Riscv32";
    if (std.mem.startsWith(u8, tok, "wasm64")) return "Wasm64";
    if (std.mem.startsWith(u8, tok, "wasm32")) return "Wasm32";
    if (std.mem.startsWith(u8, tok, "powerpc64") or std.mem.startsWith(u8, tok, "ppc64")) return "PowerPc64";
    if (std.mem.startsWith(u8, tok, "powerpc") or std.mem.startsWith(u8, tok, "ppc")) return "PowerPc32";
    if (std.mem.eql(u8, tok, "s390x")) return "S390x";
    return null;
}

/// Map a target-triple OS token (or a host `Os.Tag` tag name) to a
/// `TargetOs` variant. Any version/ABI suffix is already stripped by callers.
pub fn osVariantForToken(tok: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, tok, "linux")) return "Linux";
    if (std.mem.eql(u8, tok, "macos") or std.mem.eql(u8, tok, "darwin")) return "Macos";
    if (std.mem.eql(u8, tok, "windows")) return "Windows";
    if (std.mem.eql(u8, tok, "freebsd")) return "Freebsd";
    if (std.mem.eql(u8, tok, "openbsd")) return "Openbsd";
    if (std.mem.eql(u8, tok, "netbsd")) return "Netbsd";
    if (std.mem.eql(u8, tok, "dragonfly")) return "Dragonfly";
    if (std.mem.eql(u8, tok, "solaris")) return "Solaris";
    if (std.mem.eql(u8, tok, "android")) return "Android";
    if (std.mem.eql(u8, tok, "ios")) return "Ios";
    if (std.mem.eql(u8, tok, "wasi")) return "Wasi";
    if (std.mem.eql(u8, tok, "emscripten")) return "Emscripten";
    if (std.mem.eql(u8, tok, "uefi")) return "Uefi";
    if (std.mem.eql(u8, tok, "plan9")) return "Plan9";
    return null;
}

fn putStruct(state: *CompilerState, name: []const u8, fields: []const struct { []const u8, []const u8 }) !void {
    var types = std.StringHashMap([]const u8).init(state.allocator);
    var field_irs: std.StringHashMapUnmanaged(ir.Type) = .{};
    var specs: std.ArrayList(layout.FieldSpec) = .empty;
    defer specs.deinit(state.allocator);
    for (fields) |f| {
        const t = try ir.namedType(&state.decls, f[1]);
        const disp = try ir.displayTypeQualifiedAlloc(state.allocator, &state.decls, t);
        try state.owned.append(state.allocator, disp);
        try types.put(f[0], disp);
        try field_irs.put(state.allocator, f[0], t);
        try specs.append(state.allocator, .{ .name = f[0], .type_name = f[1] });
    }
    const laid = try layout.layoutFields(state.allocator, specs.items);
    const sid = try state.structId(name);
    try state.structs.put(sid, .{ .id = sid, .name = name, .size = laid.size, .offsets = laid.offsets, .types = types, .field_irs = field_irs });
}

/// Record a compile failure for later inspection (LSP/editors). The message
/// and path are duped into the state's allocator.
pub fn setLastError(self: *CompilerState, message: []const u8, path: []const u8, line: u32, column: u32) void {
    if (self.last_error_message.len > 0) self.allocator.free(self.last_error_message);
    if (self.last_error_path.len > 0) self.allocator.free(self.last_error_path);
    self.last_error_message = self.allocator.dupe(u8, message) catch "";
    self.last_error_path = self.allocator.dupe(u8, path) catch "";
    self.last_error_line = line;
    self.last_error_column = column;
}

pub fn clearLastError(self: *CompilerState) void {
    if (self.last_error_message.len > 0) self.allocator.free(self.last_error_message);
    if (self.last_error_path.len > 0) self.allocator.free(self.last_error_path);
    self.last_error_message = "";
    self.last_error_path = "";
    self.last_error_line = 0;
    self.last_error_column = 0;
}

/// Free compiler tables and owned source copies.
pub fn deinit(self: *CompilerState) void {
    if (self.target_triple.len > 0) self.allocator.free(@constCast(self.target_triple));
    if (self.toolchain) |tc| {
        tc.deinit();
        self.allocator.destroy(tc);
    }
    self.decls.deinit();
    self.packages.deinit();
    for (self.module_docs.items) |mod_doc| {
        mod_doc.deinit();
        self.allocator.destroy(mod_doc);
    }
    self.module_docs.deinit(self.allocator);
    for (self.sources.items) |s| {
        self.allocator.free(s.path);
        self.allocator.free(s.text);
    }
    self.sources.deinit(self.allocator);
    self.exports.deinit();
    for (self.owned.items) |s| self.allocator.free(s);
    self.owned.deinit(self.allocator);
    var mit = self.method_index.iterator();
    while (mit.next()) |e| {
        e.value_ptr.deinit(self.allocator);
    }
    self.method_index.deinit();
    var nsit = self.namespaces.iterator();
    while (nsit.next()) |e| e.value_ptr.deinit();
    self.namespaces.deinit();
    var fit = self.functions.iterator();
    while (fit.next()) |e| {
        e.value_ptr.calls.deinit();
        e.value_ptr.closure_ids.deinit(self.allocator);
    }
    self.functions.deinit();
    var sit = self.structs.iterator();
    while (sit.next()) |e| {
        e.value_ptr.offsets.deinit();
        e.value_ptr.types.deinit();
        e.value_ptr.field_irs.deinit(self.allocator);
        e.value_ptr.field_metadata.deinit(self.allocator);
        if (e.value_ptr.field_names.len > 0) self.allocator.free(e.value_ptr.field_names);
    }
    self.structs.deinit();
    self.struct_nodes.deinit();
    self.unions.deinit();
    var eit = self.enums.iterator();
    while (eit.next()) |e| {
        e.value_ptr.variants.deinit();
        if (e.value_ptr.string_values) |*sv| sv.deinit();
    }
    self.enums.deinit();
    var esit = self.error_sets.iterator();
    while (esit.next()) |e| {
        e.value_ptr.variants.deinit();
    }
    self.error_sets.deinit();
    self.typedefs.deinit();
    self.local_type_decls.deinit();
    self.templates.deinit();
    self.struct_templates.deinit();
    self.instances.deinit(self.allocator);
    self.instance_fns.deinit(self.allocator);
    self.generic_calls.deinit();
    self.pending_instances.deinit(self.allocator);
    self.instance_methods.deinit();
    self.generic_arena.deinit();
    self.type_arena.deinit();
    self.comptime_arena.deinit();
    self.global_vars.deinit();
    self.global_types.deinit();
    self.global_type_irs.deinit();
    self.global_consts.deinit();
    self.ready_global_consts.deinit();
    self.const_values.deinit();
    self.comptime_node_values.deinit();
    self.native_globals.deinit();
    var exit = self.externs.valueIterator();
    while (exit.next()) |e| self.allocator.free(e.params);
    self.externs.deinit();
    self.extern_calls.deinit();
    self.type_of_results.deinit();
    self.type_ir_of_results.deinit();
    self.call_targets.deinit();
    self.fn_aliases.deinit();
    self.call_return_targets.deinit();
    self.type_call_results.deinit();
    self.type_call_ir_results.deinit();
    self.type_eq_folds.deinit();
    self.comptime_if_folds.deinit();
    self.comptime_switch_folds.deinit();
    self.size_of_results.deinit();
    self.sendable_results.deinit();
    self.align_of_results.deinit();
    self.name_of_plans.deinit();
    self.field_count_results.deinit();
    self.field_name_results.deinit();
    self.field_offset_results.deinit();
    self.zeroed_results.deinit();
    self.uninit_results.deinit();
    self.for_is_cond.deinit();
    self.alloc_facts.deinit();
    self.spawn_facts.deinit();
    self.binding_facts.deinit();
    self.param_facts.deinit();
    self.for_capture_facts.deinit();
    self.if_capture_facts.deinit();
    self.terminates.deinit();
    self.proven_arithmetic.deinit();
    if (self.reachability) |*r| r.deinit();
    self.import_stack.deinit(self.allocator);
    self.import_from.deinit();
    if (self.last_error_message.len > 0) self.allocator.free(self.last_error_message);
    if (self.last_error_path.len > 0) self.allocator.free(self.last_error_path);
    var cit = self.closures.valueIterator();
    while (cit.next()) |c| {
        c.child_closure_ids.deinit(self.allocator);
    }
    self.closures.deinit();
    self.top_level_closure_ids.deinit(self.allocator);
    self.devirtualized_closures.deinit();
    self.addr_taken_decls.deinit();
    self.addressed_decls.deinit();
    self.addressed_params.deinit();
    self.addr_taken_params.deinit();
    self.escaping_params.deinit();
    self.owned_decls.deinit();
    self.closure_params.deinit();
    self.closure_value_ids.deinit();
    self.closure_member_ids.deinit();
    self.closure_index_ids.deinit();
}
