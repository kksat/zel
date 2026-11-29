const std = @import("std");

pub fn compute() !u32 {
    return 42;
}

pub fn readFile() void {
    const data = std.fs.cwd().readFileAlloc(std.heap.page_allocator, "x.txt", 1024) catch null;
    _ = data;
}
