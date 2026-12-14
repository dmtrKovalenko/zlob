const std = @import("std");
const mem = std.mem;
const Allocator = std.mem.Allocator;
const pattern_context = @import("pattern_context.zig");
const PatternContext = pattern_context.PatternContext;

pub fn findClosingBrace(pattern: []const u8, start: usize) ?usize {
    var depth: usize = 1;
    var i = start;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '{') {
            depth += 1;
        } else if (pattern[i] == '}') {
            depth -= 1;
            if (depth == 0) return i;
        } else if (pattern[i] == '\\' and i + 1 < pattern.len) {
            i += 1; // Skip escaped character
        }
    }
    return null;
}

// Bound both the recursion stack and the cartesian product of alternatives.
// Resource exhaustion uses the same error as an allocator failure.
const ExpansionBudget = struct {
    const max_depth = 64;
    remaining: usize = 65536,
    bytes: usize = 16 * 1024 * 1024,
};

pub fn expandBraces(allocator: Allocator, pattern: []const u8) ![][]const u8 {
    var budget = ExpansionBudget{};
    return expandWithBudget(allocator, pattern, &budget);
}

fn expandWithBudget(allocator: Allocator, pattern: []const u8, budget: *ExpansionBudget) ![][]const u8 {
    var results = std.ArrayList([]const u8).empty;
    errdefer {
        for (results.items) |item| allocator.free(item);
        results.deinit(allocator);
    }
    try recursivelyExpandBraces(allocator, pattern, &results, budget, 0);
    return results.toOwnedSlice(allocator);
}

fn firstBrace(pattern: []const u8) ?struct { open: usize, close: usize } {
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        if (pattern[i] == '\\' and i + 1 < pattern.len) {
            i += 1;
        } else if (pattern[i] == '{') {
            return .{ .open = i, .close = findClosingBrace(pattern, i + 1) orelse return null };
        }
    }
    return null;
}

fn recursivelyExpandBraces(
    allocator: Allocator,
    pattern: []const u8,
    results: *std.ArrayList([]const u8),
    budget: *ExpansionBudget,
    depth: usize,
) !void {
    const brace = firstBrace(pattern) orelse {
        if (budget.remaining == 0) return error.OutOfMemory;
        budget.remaining -= 1;
        try results.ensureUnusedCapacity(allocator, 1);
        results.appendAssumeCapacity(try allocator.dupe(u8, pattern));
        return;
    };
    if (depth == ExpansionBudget.max_depth) return error.OutOfMemory;
    const prefix = pattern[0..brace.open];
    const suffix = pattern[brace.close + 1 ..];
    var start = brace.open + 1;
    var nested: usize = 0;
    var i = start;
    while (i <= brace.close) : (i += 1) {
        if (i != brace.close) {
            switch (pattern[i]) {
                '\\' => {
                    i += 1;
                    continue;
                },
                '{' => nested += 1,
                '}' => nested -= 1,
                else => {},
            }
            if (pattern[i] != ',' or nested != 0) continue;
        }
        const alt = pattern[start..i];
        const len = prefix.len + alt.len + suffix.len;
        if (len > budget.bytes) return error.OutOfMemory;
        budget.bytes -= len;
        const next = try mem.concat(allocator, u8, &.{ prefix, alt, suffix });
        defer allocator.free(next);
        try recursivelyExpandBraces(allocator, next, results, budget, depth + 1);
        start = i + 1;
    }
}

pub fn containsBraces(pattern: []const u8) bool {
    const vec_len = std.simd.suggestVectorLength(u8) orelse 16;

    if (pattern.len >= vec_len) {
        const Vec = @Vector(vec_len, u8);
        const MaskInt = @Int(.unsigned, vec_len);
        const brace_vec: Vec = @splat('{');
        var i: usize = 0;
        while (i + vec_len <= pattern.len) : (i += vec_len) {
            const chunk: Vec = pattern[i..][0..vec_len].*;
            const mask = @as(MaskInt, @bitCast(chunk == brace_vec));
            if (mask != 0) return true;
        }
        // Handle remainder
        for (pattern[i..]) |c| {
            if (c == '{') return true;
        }
        return false;
    }
    // Fallback for short patterns
    for (pattern) |c| {
        if (c == '{') return true;
    }
    return false;
}

pub const BracedComponent = struct {
    /// The raw text of this component (may contain {a,b} braces)
    text: []const u8,
    /// If this component has braces, the expanded alternatives
    /// e.g., for "{a,b}" -> ["a", "b"], for "*.rs" -> null
    alternatives: ?[][]const u8,
    /// Pre-computed pattern contexts for alternatives (avoids re-computing during matching)
    pattern_contexts: ?[]PatternContext,
    /// Whether this is the last component (filename or dir)
    is_last: bool,
};

pub const BracedPattern = struct {
    allocator: Allocator,
    components: []BracedComponent,
    has_recursive: bool,

    pub fn deinit(self: *BracedPattern) void {
        for (self.components) |comp| {
            if (comp.pattern_contexts) |contexts| {
                self.allocator.free(contexts);
            }
            if (comp.alternatives) |alts| {
                for (alts) |alt| {
                    self.allocator.free(alt);
                }
                self.allocator.free(alts);
            }
        }
        self.allocator.free(self.components);
    }

    pub fn parse(allocator: Allocator, pattern: []const u8) !BracedPattern {
        var components = std.ArrayList(BracedComponent).empty;
        errdefer {
            for (components.items) |comp| {
                if (comp.pattern_contexts) |contexts| allocator.free(contexts);
                if (comp.alternatives) |alts| {
                    for (alts) |alt| allocator.free(alt);
                    allocator.free(alts);
                }
            }
            components.deinit(allocator);
        }

        var budget = ExpansionBudget{};
        var has_recursive = false;

        // Split by /
        var start: usize = 0;

        var i: usize = 0;
        while (i <= pattern.len) : (i += 1) {
            if (i == pattern.len or pattern[i] == '/') {
                if (i > start) {
                    const comp_text = pattern[start..i];
                    const is_last = i == pattern.len;

                    // Check for **
                    if (mem.eql(u8, comp_text, "**")) {
                        has_recursive = true;
                    }

                    try components.ensureUnusedCapacity(allocator, 1);
                    const alts = if (firstBrace(comp_text) != null) try expandWithBudget(allocator, comp_text, &budget) else null;
                    errdefer if (alts) |items| {
                        for (items) |item| allocator.free(item);
                        allocator.free(items);
                    };

                    // Pre-compute pattern contexts for ALL alternatives (key optimization!)
                    const pattern_contexts_val = if (alts) |alternatives| blk: {
                        const contexts = try allocator.alloc(PatternContext, alternatives.len);
                        for (alternatives, 0..) |alt, idx| {
                            contexts[idx] = PatternContext.init(alt);
                        }
                        break :blk contexts;
                    } else null;

                    components.appendAssumeCapacity(.{
                        .text = comp_text,
                        .alternatives = alts,
                        .pattern_contexts = pattern_contexts_val,
                        .is_last = is_last,
                    });
                }
                start = i + 1;
            }
        }

        return BracedPattern{
            .components = try components.toOwnedSlice(allocator),
            .has_recursive = has_recursive,
            .allocator = allocator,
        };
    }
};

pub const OptimizationResult = union(enum) {
    no_braces,
    fallback,
    single_walk: BracedPattern,
    pub fn deinit(self: *OptimizationResult) void {
        switch (self.*) {
            .single_walk => |*parsed| parsed.deinit(),
            .no_braces, .fallback => {},
        }
    }
};

/// Analyze a pattern and determine the optimal strategy for globbing.
pub fn analyzeBracedPattern(allocator: Allocator, pattern: []const u8) !OptimizationResult {
    // Check if pattern contains braces at all
    if (!containsBraces(pattern)) {
        return .no_braces;
    }

    const parsed = try BracedPattern.parse(allocator, pattern);

    return .{ .single_walk = parsed };
}

test "BracedPattern.parse - simple" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var parsed = try BracedPattern.parse(allocator, "src/**/*.rs");
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 3), parsed.components.len);
    try testing.expect(parsed.has_recursive);
}

test "BracedPattern.parse - with braces" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var parsed = try BracedPattern.parse(allocator, "{src,lib}/**/*.{rs,toml}");
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 3), parsed.components.len);

    // First component should have alternatives
    try testing.expect(parsed.components[0].alternatives != null);
    try testing.expectEqual(@as(usize, 2), parsed.components[0].alternatives.?.len);
    try testing.expectEqualStrings("src", parsed.components[0].alternatives.?[0]);
    try testing.expectEqualStrings("lib", parsed.components[0].alternatives.?[1]);

    // Last component should have alternatives
    try testing.expect(parsed.components[2].alternatives != null);
    try testing.expectEqual(@as(usize, 2), parsed.components[2].alternatives.?.len);
    try testing.expectEqualStrings("*.rs", parsed.components[2].alternatives.?[0]);
    try testing.expectEqualStrings("*.toml", parsed.components[2].alternatives.?[1]);
}

test "BracedPattern.parse - cargo pattern" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var parsed = try BracedPattern.parse(allocator, "**/Cargo.{toml,lock}");
    defer parsed.deinit();

    try testing.expectEqual(@as(usize, 2), parsed.components.len);
    try testing.expectEqualStrings("**", parsed.components[0].text);
    try testing.expect(parsed.components[0].alternatives == null);
    try testing.expectEqualStrings("Cargo.{toml,lock}", parsed.components[1].text);
    try testing.expect(parsed.components[1].alternatives != null);
    try testing.expectEqual(@as(usize, 2), parsed.components[1].alternatives.?.len);
    try testing.expectEqualStrings("Cargo.toml", parsed.components[1].alternatives.?[0]);
    try testing.expectEqualStrings("Cargo.lock", parsed.components[1].alternatives.?[1]);
    try testing.expect(parsed.has_recursive);
}

test "analyzePatternForGlob - single_walk with alternatives" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Pattern like **/*.{rs,toml} should use single_walk
    var result = try analyzeBracedPattern(allocator, "**/*.{rs,toml}");
    defer result.deinit();

    try testing.expect(result == .single_walk);

    const parsed = result.single_walk;
    try testing.expectEqual(@as(usize, 2), parsed.components.len);
    try testing.expect(parsed.has_recursive);

    // Last component should have alternatives
    const last_comp = parsed.components[1];
    try testing.expect(last_comp.alternatives != null);
    try testing.expectEqual(@as(usize, 2), last_comp.alternatives.?.len);
}

test "analyzePatternForGlob - dir alternatives uses single_walk" {
    const testing = std.testing;
    const allocator = testing.allocator;

    // Pattern like {src,lib}/**/*.rs should use single_walk with pre-doublestar components
    var result = try analyzeBracedPattern(allocator, "{src,lib}/**/*.rs");
    defer result.deinit();

    // Directory-level braces now use single_walk for optimized single tree traversal
    try testing.expect(result == .single_walk);

    // Verify the parsed pattern has correct structure
    const parsed = result.single_walk;
    try testing.expectEqual(@as(usize, 3), parsed.components.len);
    // First component should have alternatives
    try testing.expect(parsed.components[0].alternatives != null);
    try testing.expectEqual(@as(usize, 2), parsed.components[0].alternatives.?.len);
}

test "analyzePatternForGlob - no braces returns no_braces strategy" {
    const testing = std.testing;
    const allocator = testing.allocator;

    var result = try analyzeBracedPattern(allocator, "**/*.rs");
    defer result.deinit();

    try testing.expect(result == .no_braces);
}

test "brace expansion bounds depth, alternatives and generated bytes" {
    const allocator = std.testing.allocator;
    const opens: [65]u8 = @splat('{');
    const closes: [65]u8 = @splat('}');
    try std.testing.expectError(error.OutOfMemory, expandBraces(allocator, &(opens ++ closes)));
    try std.testing.expectError(error.OutOfMemory, BracedPattern.parse(allocator, &(opens ++ closes)));
    var count = ExpansionBudget{ .remaining = 3 };
    try std.testing.expectError(error.OutOfMemory, expandWithBudget(allocator, "{a,b}{c,d}", &count));
    var bytes = ExpansionBudget{ .bytes = 3 };
    try std.testing.expectError(error.OutOfMemory, expandWithBudget(allocator, "{ab,cd}", &bytes));
}
