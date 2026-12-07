//! LLTS Compiler Test Suite Runner
//! Comprehensive, in-process Zig tests across all stages of the compiler:
//! Scanner -> Parser -> Typechecker -> Compiler Analysis -> Pipeline / Native Backend

const std = @import("std");

pub const scanner_tests = @import("scanner_test.zig");
pub const parser_tests = @import("parser_test.zig");
pub const syntax_tests = @import("syntax_test.zig");
pub const typecheck_tests = @import("typecheck_test.zig");
pub const compiler_tests = @import("compiler_test.zig");
pub const pipeline_tests = @import("pipeline_test.zig");
pub const multi_error_tests = @import("multi_error_test.zig");
pub const package_tests = @import("package_test.zig");

test {
    std.testing.refAllDecls(@This());
}
