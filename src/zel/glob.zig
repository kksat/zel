//! Glob matching for rule include/exclude patterns.
//!
//! Supported syntax:
//!   `**` matches any number of path segments (including none)
//!   `*`  matches any characters except `/` within one segment
//!   `?`  matches a single character except `/`
//! Everything else matches literally. Patterns match paths relative to the
//! directory containing the `.zel` folder the rule came from.

const std = @import("std");

pub fn matches(pattern: []const u8, path: []const u8) bool {
    return matchSegs(std.mem.splitScalar(u8, pattern, '/'), std.mem.splitScalar(u8, path, '/'));
}

fn matchSegs(pat: std.mem.SplitIterator(u8, .scalar), path: std.mem.SplitIterator(u8, .scalar)) bool {
    var p = pat;
    var s = path;
    const p_seg = p.next() orelse return s.next() == null;
    if (std.mem.eql(u8, p_seg, "**")) {
        // `**` matches zero or more segments: try consuming 0..n path
        // segments.
        var rest = s;
        while (true) {
            if (matchSegs(p, rest)) return true;
            if (rest.next() == null) return false;
        }
    }
    const s_seg = s.next() orelse return false;
    if (!matchSeg(p_seg, s_seg)) return false;
    return matchSegs(p, s);
}

fn matchSeg(pattern: []const u8, seg: []const u8) bool {
    return matchChars(pattern, seg);
}

fn matchChars(pat: []const u8, str: []const u8) bool {
    if (pat.len == 0) return str.len == 0;
    if (std.mem.eql(u8, pat, "*")) return true;
    if (pat[0] == '*') {
        // '*' matches any run of non-'/' characters (already segmented).
        var i: usize = 0;
        while (i <= str.len) : (i += 1) {
            if (matchChars(pat[1..], str[i..])) return true;
        }
        return false;
    }
    if (str.len == 0) return false;
    if (pat[0] == '?') return matchChars(pat[1..], str[1..]);
    if (pat[0] != str[0]) return false;
    return matchChars(pat[1..], str[1..]);
}
