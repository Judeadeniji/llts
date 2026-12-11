const std = @import("std");

pub const TokenType = enum {
    keyword,
    identifier,
    v_register,
    compiler_keyword,
    string,
    /// Fenced multiline template (` ``` ` … ` ``` `). `value` is the raw body
    /// (escapes uncooked). `template_parts` splits text / `${…}` holes.
    template,
    number,
    hex,
    octal,
    binary,
    boolean,
    delimiter,
    type_decl,
    bin_op,
    unary_op,
    assign_op,
    eof,
};

/// Structural delimiters. Dual-typed `|`/`*`/`**`/`&` stay `.bin_op` with an `Op`
/// tag; `checkDelim` accepts those ops as delimiters where needed.
pub const Delim = enum {
    none,
    comma,
    semicolon,
    colon,
    lparen,
    rparen,
    lbrace,
    rbrace,
    lbracket,
    rbracket,
    dot,
    question,
    dot_question,
    ellipsis,
};

/// Binary / unary / assign operators. `TokenType` still distinguishes the role.
pub const Op = enum {
    none,
    // binary
    plus,
    minus,
    star,
    slash,
    percent,
    caret,
    eq_eq,
    not_eq,
    gt,
    gt_eq,
    lt,
    lt_eq,
    amp_amp,
    pipe_pipe,
    star_star,
    pipe_gt,
    dot_dot,
    fat_arrow,
    question_question,
    amp,
    pipe,
    tilde,
    lt_lt,
    gt_gt,
    plus_percent,
    minus_percent,
    star_percent,
    // assign
    assign,
    plus_eq,
    minus_eq,
    star_eq,
    star_star_eq,
    slash_eq,
    percent_eq,
    caret_eq,
    amp_amp_eq,
    pipe_pipe_eq,
    amp_eq,
    pipe_eq,
    tilde_eq,
    lt_lt_eq,
    gt_gt_eq,
    // unary-only spelling (binary minus/tilde share enums above)
    bang,
};

/// Language keywords and `@` compiler symbols (bare name, no `@`).
pub const Word = enum {
    none,
    // keywords
    @"true",
    @"false",
    @"return",
    pub_,
    @"break",
    @"continue",
    @"defer",
    @"errdefer",
    @"error",
    @"null",
    static,
    @"const",
    // compiler / intrinsics (subset used by parser switches; others stay `.none`
    // with value-based lookup until call sites migrate)
    import,
    func,
    @"for",
    @"if",
    @"else",
    @"switch",
    @"struct",
    @"enum",
    type,
    alias,
    @"extern",
    comptime_,
    new,
    @"asm",
    as,
    typeOf,
    isError,
    sizeOf,
    alignOf,
    zeroed,
    nameOf,
    fieldCount,
    fieldName,
    fieldType,
    fieldOffset,
    addrOf,
    sliceOf,
    bytesOf,
    fromBytes,
    ptrFromInt,
    memcpy,
    memset,
    fail,
    targetArch,
    targetOs,
    targetFamily,
    targetBits,
    targetTriple,
    constCast,
    alignCast,
};

/// One slice of a fenced template body: plain text or a single-expression hole.
pub const TemplatePart = struct {
    is_hole: bool,
    /// Text part: raw body slice (escapes still raw). Hole: source between
    /// `${` and the matching `}` (no surrounding braces).
    value: []const u8,
    line: u32,
    column: u32,
    /// When true, `value` was allocated by the scanner and must be freed.
    owned_value: bool = false,
};

pub const Token = struct {
    type: TokenType,
    value: []const u8,
    line: u32,
    column: u32,
    /// Owned by `ScanResult` for `.template` tokens; null otherwise.
    template_parts: ?[]TemplatePart = null,
    delim: Delim = .none,
    op: Op = .none,
    word: Word = .none,
    /// When true, `value` was allocated by the scanner (cooked strings /
    /// template bodies that could not borrow from source) and must be freed.
    owned_value: bool = false,
};

pub const ScanResult = struct {
    tokens: std.ArrayList(Token),
    allocator: std.mem.Allocator,
};

const delim_map = std.StaticStringMap(Delim).initComptime(.{
    .{ ",", .comma },
    .{ ";", .semicolon },
    .{ ":", .colon },
    .{ "(", .lparen },
    .{ ")", .rparen },
    .{ "{", .lbrace },
    .{ "}", .rbrace },
    .{ "[", .lbracket },
    .{ "]", .rbracket },
    .{ ".", .dot },
    .{ "?", .question },
    .{ ".?", .dot_question },
    .{ "...", .ellipsis },
});

const op_map = std.StaticStringMap(Op).initComptime(.{
    .{ "+", .plus },
    .{ "-", .minus },
    .{ "*", .star },
    .{ "/", .slash },
    .{ "%", .percent },
    .{ "^", .caret },
    .{ "==", .eq_eq },
    .{ "!=", .not_eq },
    .{ ">", .gt },
    .{ ">=", .gt_eq },
    .{ "<", .lt },
    .{ "<=", .lt_eq },
    .{ "&&", .amp_amp },
    .{ "||", .pipe_pipe },
    .{ "**", .star_star },
    .{ "|>", .pipe_gt },
    .{ "..", .dot_dot },
    .{ "=>", .fat_arrow },
    .{ "??", .question_question },
    .{ "&", .amp },
    .{ "|", .pipe },
    .{ "~", .tilde },
    .{ "<<", .lt_lt },
    .{ ">>", .gt_gt },
    .{ "+%", .plus_percent },
    .{ "-%", .minus_percent },
    .{ "*%", .star_percent },
    .{ "=", .assign },
    .{ "+=", .plus_eq },
    .{ "-=", .minus_eq },
    .{ "*=", .star_eq },
    .{ "**=", .star_star_eq },
    .{ "/=", .slash_eq },
    .{ "%=", .percent_eq },
    .{ "^=", .caret_eq },
    .{ "&&=", .amp_amp_eq },
    .{ "||=", .pipe_pipe_eq },
    .{ "&=", .amp_eq },
    .{ "|=", .pipe_eq },
    .{ "~=", .tilde_eq },
    .{ "<<=", .lt_lt_eq },
    .{ ">>=", .gt_gt_eq },
    .{ "!", .bang },
});

const word_map = std.StaticStringMap(Word).initComptime(.{
    .{ "true", .@"true" },
    .{ "false", .@"false" },
    .{ "return", .@"return" },
    .{ "pub", .pub_ },
    .{ "break", .@"break" },
    .{ "continue", .@"continue" },
    .{ "defer", .@"defer" },
    .{ "errdefer", .@"errdefer" },
    .{ "error", .@"error" },
    .{ "null", .@"null" },
    .{ "static", .static },
    .{ "const", .@"const" },
    .{ "import", .import },
    .{ "func", .func },
    .{ "for", .@"for" },
    .{ "if", .@"if" },
    .{ "else", .@"else" },
    .{ "switch", .@"switch" },
    .{ "struct", .@"struct" },
    .{ "enum", .@"enum" },
    .{ "type", .type },
    .{ "alias", .alias },
    .{ "extern", .@"extern" },
    .{ "comptime", .comptime_ },
    .{ "new", .new },
    .{ "asm", .@"asm" },
    .{ "as", .as },
    .{ "typeOf", .typeOf },
    .{ "isError", .isError },
    .{ "sizeOf", .sizeOf },
    .{ "alignOf", .alignOf },
    .{ "zeroed", .zeroed },
    .{ "nameOf", .nameOf },
    .{ "fieldCount", .fieldCount },
    .{ "fieldName", .fieldName },
    .{ "fieldType", .fieldType },
    .{ "fieldOffset", .fieldOffset },
    .{ "addrOf", .addrOf },
    .{ "sliceOf", .sliceOf },
    .{ "bytesOf", .bytesOf },
    .{ "fromBytes", .fromBytes },
    .{ "ptrFromInt", .ptrFromInt },
    .{ "memcpy", .memcpy },
    .{ "memset", .memset },
    .{ "fail", .fail },
    .{ "targetArch", .targetArch },
    .{ "targetOs", .targetOs },
    .{ "targetFamily", .targetFamily },
    .{ "targetBits", .targetBits },
    .{ "targetTriple", .targetTriple },
    .{ "constCast", .constCast },
    .{ "alignCast", .alignCast },
});

pub fn delimFromValue(value: []const u8) Delim {
    return delim_map.get(value) orelse .none;
}

pub fn opFromValue(value: []const u8) Op {
    return op_map.get(value) orelse .none;
}

pub fn wordFromValue(value: []const u8) Word {
    return word_map.get(value) orelse .none;
}

pub fn valueFromDelim(d: Delim) []const u8 {
    return switch (d) {
        .none => "",
        .comma => ",",
        .semicolon => ";",
        .colon => ":",
        .lparen => "(",
        .rparen => ")",
        .lbrace => "{",
        .rbrace => "}",
        .lbracket => "[",
        .rbracket => "]",
        .dot => ".",
        .question => "?",
        .dot_question => ".?",
        .ellipsis => "...",
    };
}
