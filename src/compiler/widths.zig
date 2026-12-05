//! Shared integer / float width table.
//! Canonical definitions live in the native runtime (`src/runtime/widths.zig`);
//! this module re-exports them so compiler imports stay stable.

pub const Width = @import("../runtime/widths.zig").Width;
pub const fromName = @import("../runtime/widths.zig").fromName;
pub const displayName = @import("../runtime/widths.zig").displayName;
pub const i64Fits = @import("../runtime/widths.zig").i64Fits;
pub const i128Fits = @import("../runtime/widths.zig").i128Fits;
pub const isWidening = @import("../runtime/widths.zig").isWidening;
pub const isNarrowing = @import("../runtime/widths.zig").isNarrowing;
