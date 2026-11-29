const std = @import("std");
const BadName = 1; // noqa
fn bad_function_name() void {} // noqa: fn-camel-case
const Other = 2; // zel: noqa
const Third = 3; // noqa: unused-decl, var-snake-case
const Fourth = 4;
const Fifth = 5;
// noqa-file: var-snake-case
