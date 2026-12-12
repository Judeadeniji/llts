//! Glob matching for byte strings, without allocation or recursion.
//! Vendored from libglob v0.3.0 (MIT): https://github.com/xcaeser/libglob
//!
//! - `*` matches zero or more bytes and `?` exactly one.
//! - `[abc]` and `[a-z]` match one byte in the set or range; `[!abc]` and `[^abc]`
//!   match one byte outside it. `-` is literal at either edge of a class or when escaped.
//! - `\x` matches `x` literally.

const std = @import("std");
const expect = std.testing.expect;
const expectError = std.testing.expectError;

pub const Options = struct {
    /// `*`, `?` and `[...]` never match `/`; `/` must be matched literally.
    pathname: bool = false,
    /// A leading `.` (at text start, or after `/` when `pathname` is set) must be
    /// matched by a literal `.` or `\.` in the pattern.
    period: bool = false,
    /// ASCII-only case folding.
    ignore_case: bool = false,
    /// `\` escapes the next pattern byte, inside and outside brackets.
    escapes: bool = true,
};

pub const ParseError = error{ UnclosedBracket, EmptyBracket, InvalidRange, TrailingBackslash };

/// Reports whether `text` matches `pattern`, or why `pattern` is malformed.
/// Matching is byte-oriented and takes O(pattern.len * text.len) time at worst.
pub fn match(pattern: []const u8, text: []const u8, options: Options) ParseError!bool {
    try validate(pattern, options);

    const specials: []const u8 = if (options.escapes) "*?[\\" else "*?[";
    var p: usize = 0;
    var t: usize = 0;
    // Only the latest star is ever retried. It resumes the pattern at `star_p`, has consumed
    // the text up to `star_t`, and cannot consume `text[star_end]`, the next `/` under `pathname`.
    // When `star_byte` follows it literally, the star can only stop where that byte occurs.
    var star_p: ?usize = null;
    var star_t: usize = 0;
    var star_end: usize = text.len;
    var star_byte: ?u8 = null;
    while (true) {
        if (p < pattern.len and pattern[p] == '*') {
            while (p < pattern.len and pattern[p] == '*') p += 1;
            star_p = p;
            star_t = t;
            if (options.pathname) star_end = std.mem.findScalarPos(u8, text, t, '/') orelse text.len;
            const tail = pattern[p..];
            if (std.mem.findAny(u8, tail, specials)) |special| {
                const exact = special > 0 and !(options.ignore_case and std.ascii.isAlphabetic(tail[0]));
                star_byte = if (exact) tail[0] else null;
                continue;
            }
            // A literal tail: the last star must consume exactly what precedes it.
            if (text.len - t < tail.len) return false;
            const tail_t = text.len - tail.len;
            if (tail_t > star_end or (tail_t > t and !wildcardMatches(text, t, options))) return false;
            return eql(tail, text[tail_t..], options);
        }
        if (p == pattern.len and t == text.len) return true;
        if (p < pattern.len and t < text.len) step: {
            if (pattern[p] == '?' or pattern[p] == '[') {
                if (!wildcardMatches(text, t, options)) break :step;
                p = if (pattern[p] == '?') p + 1 else matchClass(pattern, p, text[t], options) orelse break :step;
                t += 1;
            } else {
                // A run of literal bytes, or one escaped byte.
                const escaped = options.escapes and pattern[p] == '\\';
                const start = p + @intFromBool(escaped);
                const end = if (escaped) p + 2 else std.mem.findAnyPos(u8, pattern, p, specials) orelse pattern.len;
                const n = end - start;
                if (text.len - t < n or !eql(pattern[start..end], text[t..][0..n], options)) break :step;
                p = end;
                t += n;
            }
            continue;
        }

        p = star_p orelse return false;
        if (star_t == star_end or !wildcardMatches(text, star_t, options)) return false;
        star_t += 1;
        if (star_byte) |byte| star_t = std.mem.findScalarPos(u8, text[0..star_end], star_t, byte) orelse star_end;
        t = star_t;
    }
}

fn validate(pattern: []const u8, options: Options) ParseError!void {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        switch (pattern[i]) {
            '\\' => if (options.escapes) {
                i += 1;
                if (i == pattern.len) return error.TrailingBackslash;
            },
            '[' => {
                const negated = i + 1 < pattern.len and (pattern[i + 1] == '!' or pattern[i + 1] == '^');
                const body = i + 1 + @intFromBool(negated);
                if (body < pattern.len and pattern[body] == ']') return error.EmptyBracket;
                const end = classEnd(pattern, body, options) orelse return error.UnclosedBracket;
                var j = body;
                while (j < end) {
                    const lo, const hi = classItem(pattern[0..end], &j, options);
                    if (lo > hi) return error.InvalidRange;
                }
                i = end;
            },
            else => {},
        }
    }
}

/// Returns the index after the class at `pattern[start]` if the class matches `c`.
fn matchClass(pattern: []const u8, start: usize, c: u8, options: Options) ?usize {
    const negated = pattern[start + 1] == '!' or pattern[start + 1] == '^';
    const body = start + 1 + @intFromBool(negated);
    const end = classEnd(pattern, body, options).?;
    var i = body;
    const matched = while (i < end) {
        const lo, const hi = classItem(pattern[0..end], &i, options);
        if (inRange(c, lo, hi, options)) break true;
    } else false;
    return if (matched != negated) end + 1 else null;
}

/// Returns the index of the `]` closing a class whose items start at `pattern[body]`.
fn classEnd(pattern: []const u8, body: usize, options: Options) ?usize {
    var i = body;
    while (i < pattern.len) : (i += 1) {
        switch (pattern[i]) {
            ']' => return i,
            '\\' => if (options.escapes) {
                i += 1;
            },
            else => {},
        }
    }
    return null;
}

/// Consumes one byte or `lo-hi` range from `class`, which ends before the closing `]`.
fn classItem(class: []const u8, i: *usize, options: Options) [2]u8 {
    const lo = classByte(class, i, options);
    if (i.* + 1 < class.len and class[i.*] == '-') {
        i.* += 1;
        return .{ lo, classByte(class, i, options) };
    }
    return .{ lo, lo };
}

fn classByte(class: []const u8, i: *usize, options: Options) u8 {
    if (options.escapes and class[i.*] == '\\') i.* += 1;
    const byte = class[i.*];
    i.* += 1;
    return byte;
}

/// Reports whether `*`, `?` or a class may match `text[i]`.
fn wildcardMatches(text: []const u8, i: usize, options: Options) bool {
    if (options.pathname and text[i] == '/') return false;
    return !(options.period and text[i] == '.' and (i == 0 or (options.pathname and text[i - 1] == '/')));
}

/// Under `ignore_case`, either case of `c` may fall in the range.
fn inRange(c: u8, lo: u8, hi: u8, options: Options) bool {
    if (lo <= c and c <= hi) return true;
    if (!options.ignore_case) return false;
    const other = if (std.ascii.isLower(c)) std.ascii.toUpper(c) else std.ascii.toLower(c);
    return lo <= other and other <= hi;
}

fn eql(a: []const u8, b: []const u8, options: Options) bool {
    return if (options.ignore_case) std.ascii.eqlIgnoreCase(a, b) else std.mem.eql(u8, a, b);
}

test "malformed patterns" {
    try expectError(error.UnclosedBracket, match("[", "a", .{}));
    try expectError(error.UnclosedBracket, match("[abc", "a", .{}));
    try expectError(error.UnclosedBracket, match("test[a-z", "a", .{}));
    try expectError(error.UnclosedBracket, match("[z-a\\]", "a", .{}));
    try expectError(error.EmptyBracket, match("[]", "a", .{}));
    try expectError(error.EmptyBracket, match("test[]", "a", .{}));
    try expectError(error.EmptyBracket, match("[!]", "a", .{}));
    try expectError(error.InvalidRange, match("[z-a]", "z", .{}));
    try expectError(error.TrailingBackslash, match("\\", "\\", .{}));
    try expectError(error.TrailingBackslash, match("test\\", "test", .{}));
}

test "valid patterns" {
    for ([_][]const u8{ "", "*.zig", "test_??.c", "[a-z]*", "\\*literal\\?", "![abc]", "[!a-z]", "[a\\]]", "[a-]" }) |pattern| {
        _ = try match(pattern, "", .{});
    }
}

test "literals and question marks" {
    try expect(try match("", "", .{}));
    try expect(!try match("", "a", .{}));
    try expect(!try match("a", "", .{}));
    try expect(try match("abc", "abc", .{}));
    try expect(!try match("abc", "abd", .{}));
    try expect(!try match("abc", "ab", .{}));
    try expect(!try match("ab", "abc", .{}));
    try expect(!try match("A", "a", .{}));
    try expect(try match("a?c", "abc", .{}));
    try expect(try match("?at", "Cat", .{}));
    try expect(!try match("?at", "at", .{}));
    try expect(!try match("?", "", .{}));
    try expect(!try match("??", "a", .{}));
    try expect(try match("!a", "!a", .{}));
    try expect(!try match("!*.tmp", "file.txt", .{}));
}

test "stars" {
    try expect(try match("*", "", .{}));
    try expect(try match("*", "abc", .{}));
    try expect(try match("a*", "a", .{}));
    try expect(try match("a*c", "ac", .{}));
    try expect(try match("a*c", "abbc", .{}));
    try expect(!try match("a*c", "abd", .{}));
    try expect(try match("a**b", "ab", .{}));
    try expect(try match("*a*b", "xaaab", .{}));
    try expect(try match("*?*?", "abcd", .{}));
    try expect(try match("src/*.zig", "src/main.zig", .{}));
    try expect(!try match("src/*.zig", "main.zig", .{}));
    try expect(try match("Law*", "Lawyer", .{}));
    try expect(!try match("Law*", "GrokLaw", .{}));
}

test "classes" {
    try expect(try match("[CB]at", "Cat", .{}));
    try expect(!try match("[CB]at", "cat", .{}));
    try expect(!try match("[CB]at", "CBat", .{}));
    try expect(try match("Letter[0-9]", "Letter5", .{}));
    try expect(!try match("Letter[0-9]", "Letters", .{}));
    try expect(!try match("Letter[0-9]", "Letter10", .{}));
    try expect(try match("[!a-c]", "z", .{}));
    try expect(!try match("[!a-c]", "b", .{}));
    try expect(try match("[^0-9]", "x", .{}));
    try expect(!try match("[^0-9]", "5", .{}));
    try expect(try match("[-a]", "-", .{}));
    try expect(try match("[a-]", "-", .{}));
    try expect(try match("[a\\]]", "]", .{}));
    try expect(try match("[a\\-c]", "-", .{}));
    try expect(!try match("[a\\-c]", "b", .{}));
}

test "escapes" {
    try expect(try match("\\*", "*", .{}));
    try expect(!try match("\\*", "a", .{}));
    try expect(try match("\\", "\\", .{ .escapes = false }));
    try expect(try match("\\*", "\\anything", .{ .escapes = false }));
}

test "pathname" {
    try expect(try match("src/*.zig", "src/lib/main.zig", .{}));
    try expect(!try match("src/*.zig", "src/lib/main.zig", .{ .pathname = true }));
    try expect(try match("src/?/main.zig", "src/x/main.zig", .{ .pathname = true }));
    try expect(!try match("src/?/main.zig", "src/x/y/main.zig", .{ .pathname = true }));
    try expect(!try match("[/]", "/", .{ .pathname = true }));
}

test "period" {
    try expect(try match("*", ".env", .{}));
    try expect(!try match("*", ".env", .{ .period = true }));
    try expect(!try match("?env", ".env", .{ .period = true }));
    try expect(!try match("[.]env", ".env", .{ .period = true }));
    try expect(try match(".*", ".env", .{ .period = true }));
    try expect(try match("\\.*", ".env", .{ .period = true }));
    try expect(try match("a*", "a.env", .{ .period = true }));
    try expect(!try match("src/*", "src/.env", .{ .pathname = true, .period = true }));
    try expect(try match("src/.*", "src/.env", .{ .pathname = true, .period = true }));
}

test "ignore_case" {
    try expect(try match("README.*", "readme.md", .{ .ignore_case = true }));
    try expect(try match("[A-Z]", "q", .{ .ignore_case = true }));
    try expect(try match("[!a-z]", "1", .{ .ignore_case = true }));
    try expect(!try match("[!a-z]", "Q", .{ .ignore_case = true }));
}

test "star skips to the next literal byte" {
    try expect(try match("a*c?", "abc/cd", .{}));
    try expect(!try match("a*c?", "abc/cd", .{ .pathname = true }));
    try expect(try match("*/?", "ab/c", .{ .pathname = true }));
    try expect(!try match("*/?", "a/b/c", .{ .pathname = true }));
    // A letter under `ignore_case` cannot be found by exact search.
    try expect(try match("*Z?", "xzy", .{ .ignore_case = true }));
}

test "star before a literal tail" {
    try expect(try match("*.zig", "src/main.zig", .{}));
    try expect(!try match("*.zig", "src/main.zig", .{ .pathname = true }));
    try expect(!try match("*.zig", "zig", .{}));
    try expect(try match("*.env", ".env", .{ .period = true }));
    try expect(!try match("*env", ".env", .{ .period = true }));
    try expect(try match("src/*.env", "src/.env", .{ .pathname = true, .period = true }));
    try expect(!try match("src/*env", "src/.env", .{ .pathname = true, .period = true }));
    try expect(try match("*.ZIG", "main.zig", .{ .ignore_case = true }));
    try expect(!try match("*.ZIG", "main.zig", .{}));
}

test "many stars stay bounded" {
    const repetitions = 512;
    var pattern: [repetitions * 2 + 1]u8 = undefined;
    var text: [repetitions]u8 = undefined;
    for (0..repetitions) |i| {
        pattern[i * 2] = '*';
        pattern[i * 2 + 1] = 'a';
    }
    pattern[pattern.len - 1] = 'b';
    @memset(&text, 'a');
    try expect(!try match(&pattern, &text, .{}));
    pattern[pattern.len - 1] = '?';
    try expect(!try match(&pattern, text[0 .. repetitions - 1], .{}));
}

test "arbitrary input terminates" {
    try std.testing.fuzz({}, struct {
        fn testOne(_: void, smith: *std.testing.Smith) anyerror!void {
            var pattern: [64]u8 = undefined;
            var text: [64]u8 = undefined;
            const options = smith.value(Options);
            const pattern_len = smith.slice(&pattern);
            const text_len = smith.slice(&text);
            _ = match(pattern[0..pattern_len], text[0..text_len], options) catch false;
        }
    }.testOne, .{});
}
