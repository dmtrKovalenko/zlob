//! Additional edge case tests for zlob
//!
//! Tests for:
//! - ZLOB_NOESCAPE flag behavior
//! - Nested brace expansion
//! - Character class edge cases
//! - Various corner cases

const std = @import("std");
const testing = std.testing;
const zlob = @import("zlob");
const zlob_flags = @import("zlob_flags");
const c_lib = @import("c_lib");
const fnmatch = zlob.fnmatch;
const test_utils = @import("test_utils");
const testMatchPathsOnly = test_utils.testMatchPathsOnly;
const zlobIsomorphicTest = test_utils.zlobIsomorphicTest;
const TestResult = test_utils.TestResult;

test "filesystem: oversized directory prefixes and path joins are skipped" {
    const long: [4097]u8 = @splat('x');
    const io = std.Io.Threaded.global_single_threaded.io();
    for ([_][]const u8{ long ++ "/?", long ++ "/**/*", long ++ "**", long ++ "/{a,b}/*", "*/" ++ long }) |pattern| {
        const result = try zlob.match(testing.allocator, io, pattern, .{ .brace = true, .doublestar_recursive = true });
        try testing.expect(result == null);
    }
}

test "suffix: long literals" {
    const suffix: [65536]u8 = @splat('x');
    var pattern = try zlob.compilePattern(testing.allocator, "*" ++ suffix, .{});
    defer pattern.deinit();
    try testing.expect(!pattern.matches("x", .{}));
    try testing.expect(pattern.matches(&suffix, .{}));
}

test "suffix: empty literal" {
    const empty = zlob.suffix_match.SuffixMatch.new("");
    try testing.expect(empty.match("x"));
}

/// Helper to call fnmatch with default options
fn fnmatchFull(pattern: []const u8, string: []const u8) bool {
    return fnmatch.fnmatch(pattern, string, .{});
}

test "fnmatch - reversed range is skipped (empty)" {
    // [z-a] with z > a results in an empty range (implementation skips invalid ranges)
    // POSIX says behavior is undefined; this implementation skips the range
    try testing.expect(!fnmatchFull("[z-a]", "z")); // Doesn't match 'z'
    try testing.expect(!fnmatchFull("[z-a]", "-")); // Doesn't match '-'
    try testing.expect(!fnmatchFull("[z-a]", "a")); // Doesn't match 'a'
    try testing.expect(!fnmatchFull("[z-a]", "m")); // Doesn't match anything
}

test "fnmatch - bracket with exclamation mark as second char" {
    // [a!b] matches a, !, or b (! is literal when not first)
    try testing.expect(fnmatchFull("[a!b]", "a"));
    try testing.expect(fnmatchFull("[a!b]", "!"));
    try testing.expect(fnmatchFull("[a!b]", "b"));
    try testing.expect(!fnmatchFull("[a!b]", "c"));
}

test "fnmatch - bracket with caret as second char" {
    // [a^b] matches a, ^, or b (^ is literal when not first)
    try testing.expect(fnmatchFull("[a^b]", "a"));
    try testing.expect(fnmatchFull("[a^b]", "^"));
    try testing.expect(fnmatchFull("[a^b]", "b"));
    try testing.expect(!fnmatchFull("[a^b]", "c"));
}

test "fnmatch - negated bracket with closing bracket first" {
    // [!]abc] means NOT ], a, b, or c
    try testing.expect(!fnmatchFull("[!]abc]", "]"));
    try testing.expect(!fnmatchFull("[!]abc]", "a"));
    try testing.expect(!fnmatchFull("[!]abc]", "b"));
    try testing.expect(!fnmatchFull("[!]abc]", "c"));
    try testing.expect(fnmatchFull("[!]abc]", "d"));
    try testing.expect(fnmatchFull("[!]abc]", "x"));
}

test "fnmatch - bracket with hyphen in middle position" {
    // [a-c-e] should match a, b, c (range), -, e
    try testing.expect(fnmatchFull("[a-c-e]", "a"));
    try testing.expect(fnmatchFull("[a-c-e]", "b"));
    try testing.expect(fnmatchFull("[a-c-e]", "c"));
    try testing.expect(fnmatchFull("[a-c-e]", "-"));
    try testing.expect(fnmatchFull("[a-c-e]", "e"));
    try testing.expect(!fnmatchFull("[a-c-e]", "d"));
}

test "fnmatch - only closing bracket in class" {
    // []] matches only ]
    try testing.expect(fnmatchFull("[]]", "]"));
    try testing.expect(!fnmatchFull("[]]", "["));
    try testing.expect(!fnmatchFull("[]]", "a"));
}

test "fnmatch - bracket with backslash" {
    // [\\] matches backslash (escaped)
    try testing.expect(fnmatchFull("[\\\\]", "\\"));
    try testing.expect(!fnmatchFull("[\\\\]", "a"));
}

// ============================================================================
// Pattern edge cases
// ============================================================================

test "fnmatch - pattern with only special chars" {
    try testing.expect(fnmatchFull("*?*", "ab"));
    try testing.expect(fnmatchFull("*?*", "a"));
    try testing.expect(!fnmatchFull("*?*", ""));

    try testing.expect(fnmatchFull("?*?", "ab"));
    try testing.expect(!fnmatchFull("?*?", "a"));

    try testing.expect(fnmatchFull("**?**", "x"));
}

test "fnmatch - very long pattern with wildcards" {
    // Pattern: prefix*suffix with long prefix and suffix
    const pattern = "abcdefghij*klmnopqrst";
    try testing.expect(fnmatchFull(pattern, "abcdefghijXXXklmnopqrst"));
    try testing.expect(fnmatchFull(pattern, "abcdefghijklmnopqrst"));
    try testing.expect(!fnmatchFull(pattern, "abcdefghijklmnopqrs")); // Missing 't'
    try testing.expect(!fnmatchFull(pattern, "bcdefghijXXXklmnopqrst")); // Missing 'a'
}

test "fnmatch - alternating wildcards and literals" {
    try testing.expect(fnmatchFull("a*b*c*d", "abcd"));
    try testing.expect(fnmatchFull("a*b*c*d", "aXbYcZd"));
    try testing.expect(fnmatchFull("a*b*c*d", "aXXXbYYYcZZZd"));
    try testing.expect(!fnmatchFull("a*b*c*d", "abcde")); // Extra 'e' at end
    try testing.expect(!fnmatchFull("a*b*c*d", "Xabcd")); // Missing 'a' at start
}

test "fnmatch - unicode in pattern and string" {
    // Basic unicode support
    try testing.expect(fnmatchFull("*.txt", "file.txt"));
    // Note: Full unicode support depends on implementation
}

// ============================================================================
// matchPaths edge cases
// ============================================================================

test "matchPaths - pattern starting with dot" {
    const files = [_][]const u8{
        ".hidden",
        ".gitignore",
        "visible.txt",
        ".config/settings",
    };

    var result = try zlob.matchPaths(testing.allocator, ".*", &files, 0);
    defer result.deinit();

    try testing.expectEqual(@as(usize, 3), result.len());
}

test "matchPaths - double star in matchPaths" {
    const files = [_][]const u8{
        "a/b/c/d.txt",
        "a/x.txt",
        "b.txt",
    };

    var result = try zlob.matchPaths(testing.allocator, "**/*.txt", &files, zlob_flags.ZLOB_DOUBLESTAR_RECURSIVE);
    defer result.deinit();

    try testing.expectEqual(@as(usize, 3), result.len());
}

test "matchPaths - pattern ending with slash" {
    const files = [_][]const u8{
        "dir/",
        "dir/file.txt",
        "other/",
    };

    var result = try zlob.matchPaths(testing.allocator, "*/", &files, 0);
    defer result.deinit();

    // Should match directory entries ending with /
    try testing.expectEqual(@as(usize, 2), result.len());
}

test "deep wildcard traversal can reach an existing file without recursive stack growth" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const dots: [400][2]u8 = @splat("./".*);
    const pattern = "sr?/" ++ std.mem.asBytes(&dots) ++ "fnmatch.zig";
    var result = std.mem.zeroes(zlob.zlob_t);
    defer c_lib.zlobfree(&result);
    try testing.expectEqual(0, c_lib.zlob(pattern, 0, null, &result));
    try testing.expectEqual(@as(usize, 1), result.zlo_pathc);
    try testing.expectEqualStrings("src/" ++ std.mem.asBytes(&dots) ++ "fnmatch.zig", std.mem.span(result.zlo_pathv[0]));
}

test "wildcard pattern with more components than the inline budget" {
    // globWithWildcardDirsOptimized collects components into a 64-entry stack
    // array. Anything deeper has to spill to the heap rather than run off the
    // end of it.
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    for (0..100) |_| {
        @memcpy(buf[n..][0..3], "a*/");
        n += 3;
    }
    @memcpy(buf[n..][0..3], "x.c");
    n += 3;
    buf[n] = 0;
    const pattern: [:0]const u8 = buf[0..n :0];

    var pzlob: zlob.zlob_t = std.mem.zeroes(zlob.zlob_t);
    const result = c_lib.zlob(pattern.ptr, zlob_flags.ZLOB_RECOMMENDED, null, &pzlob);
    defer c_lib.zlobfree(&pzlob);

    // Nothing on disk is 101 directories deep; the point is that it neither
    // corrupts the stack nor mis-reports the outcome.
    try testing.expectEqual(zlob_flags.ZLOB_NOMATCH, result);
}
