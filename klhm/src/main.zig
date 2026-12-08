const std = @import("std");
const print = std.debug.print;

const data = @import("data.zig");
const tokens = @import("tokens.zig");
const symbols = @import("symbols.zig").symbol_map;
const build_options = @import("build_options");

const compress = if (!build_options.no_compression) @import("compress.zig") else null;

const Errors = error{
    ImbalancedParentheses,
    UnexpectedToken,
    OutOfTokens,
    UnsupportedPlatform,
    UnsupportedCmd,
    NonBenchmarkCmd,
};

const Commands = enum {
    assert,
    check_sat,
    check_sat_assuming,
    declare_const,
    declare_datatype,
    declare_datatypes,
    declare_fun,
    declare_sort,
    define_fun,
    define_fun_rec,
    define_funs_rec,
    define_sort,
    echo,
    exit,
    get_assertions,
    get_assignment,
    get_info,
    get_model,
    get_option,
    get_proof,
    get_unsat_assumptions,
    get_unsat_core,
    get_value,
    pop,
    push,
    reset,
    reset_assertions,
    set_info,
    set_logic,
    set_option,
};

const CmdMap = std.StaticStringMap(Commands).initComptime(.{
    .{ "assert", .assert },
    .{ "check-sat", .check_sat },
    .{ "check-sat-assuming", .check_sat_assuming },
    .{ "declare-const", .declare_const },
    .{ "declare-datatype", .declare_datatype },
    .{ "declare-datatypes", .declare_datatypes },
    .{ "declare-fun", .declare_fun },
    .{ "declare-sort", .declare_sort },
    .{ "define-fun", .define_fun },
    .{ "define-fun-rec", .define_fun_rec },
    .{ "define-funs-rec", .define_funs_rec },
    .{ "define-sort", .define_sort },
    .{ "echo", .echo },
    .{ "exit", .exit },
    .{ "get-assertions", .get_assertions },
    .{ "get-assignment", .get_assignment },
    .{ "get-info", .get_info },
    .{ "get-model", .get_model },
    .{ "get-option", .get_option },
    .{ "get-proof", .get_proof },
    .{ "get-unsat-assumptions", .get_unsat_assumptions },
    .{ "get-unsat-core", .get_unsat_core },
    .{ "get-value", .get_value },
    .{ "pop", .pop },
    .{ "push", .push },
    .{ "reset", .reset },
    .{ "reset-assertions", .reset_assertions },
    .{ "set-info", .set_info },
    .{ "set-logic", .set_logic },
    .{ "set-option", .set_option },
});

const Attribute = enum {
    smt_lib_version,
    license,
    category,
    status,
    source,
};

const AttrMap = std.StaticStringMap(Attribute).initComptime(.{
    .{ ":smt-lib-version", .smt_lib_version },
    .{ ":license", .license },
    .{ ":category", .category },
    .{ ":status", .status },
    .{ ":source", .source },
});

fn skip_rest_of_term(
    tokenIt: *tokens.TokenIterator,
) !usize {
    var level: usize = 1;

    while (true) {
        if (tokenIt.next()) |token| {
            switch (token.type) {
                tokens.TokenType.Opening => {
                    level += 1;
                },
                tokens.TokenType.Closing => {
                    level -= 1;
                    if (level == 0)
                        return tokenIt.pos;
                },
                else => {},
            }
        } else return Errors.OutOfTokens;
    }
    return Errors.OutOfTokens;
}

// Reads an term (returns to the same level), and updates benchmark data
fn read_term(
    tokenIt: *tokens.TokenIterator,
    query: *data.QueryData,
) !usize {
    var level: usize = 0;

    while (true) {
        if (tokenIt.next()) |token| {
            switch (token.type) {
                tokens.TokenType.Opening => {
                    level += 1;
                },
                tokens.TokenType.Closing => {
                    if (level > query.maxTermDepth)
                        query.maxTermDepth = level;
                    level -= 1;
                    if (level == 0)
                        return tokenIt.pos;
                },
                tokens.TokenType.Symbol => {
                    if (symbols.get(token.span)) |idx| {
                        query.symbolFrequency[idx] += 1;
                    }
                    if (level == 0)
                        return tokenIt.pos;
                },
                else => {
                    if (level == 0)
                        return tokenIt.pos;
                },
            }
        } else return Errors.OutOfTokens;
    }
    return Errors.OutOfTokens;
}

fn get_string(tokenIt: *tokens.TokenIterator) ![]const u8 {
    if (tokenIt.next()) |token| {
        if (token.type != tokens.TokenType.String)
            return error.UnexpectedToken;
        return token.span;
    }
    return error.UnexpectedToken;
}

fn print_subproblem(
    out: anytype,
    str: []u8,
    scopes: *std.ArrayList(data.Scope),
    command: []const u8,
) !void {
    for (scopes.items) |scope| {
        var i: usize = 0;
        while (i < scope.intervals.items.len) : ({
            i += 2;
        }) {
            const start = scope.intervals.items[i];
            const end = scope.intervals.items[i + 1];
            try out.print("{s}", .{str[start..end]});
        }
    }
    try out.print("{s}\n", .{command});
}

pub fn main(init: std.process.Init) !u8 {
    var area = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer area.deinit();
    const allocator = area.allocator();

    const io = std.Io.Threaded.global_single_threaded.io();

    var stdout_buffer: [4096]u8 = undefined;
    const stdout_stream = std.Io.File.stdout();
    var stdout_writer = std.Io.File.writer(stdout_stream, io, &stdout_buffer);
    const stdout = &stdout_writer.interface;

    _ = try stdout.write("[\n");

    if (.windows == @import("builtin").os.tag) {
        print("Windows is not supported.\n", .{});
        return Errors.UnsupportedPlatform;
    }

    const args = try init.minimal.args.toSlice(allocator);
    if (args.len < 2) {
        print("Klammerhammer -- Extract SMT-LIB metadata\n\n", .{});
        print("Usage:\n", .{});
        print("\tklhm FILENAME\n", .{});
        return 1;
    }

    const file = try std.Io.Dir.cwd().openFile(io, args[1], .{});
    defer file.close(io);

    const stat = try file.stat(io);
    const ptr = try std.posix.mmap(
        null,
        stat.size,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE },
        file.handle,
        0,
    );
    defer std.posix.munmap(ptr);

    var tokenIt = tokens.TokenIterator{ .data = ptr };

    var zstd = if (!build_options.no_compression) (try compress.init()) else .{};
    if (!build_options.no_compression) {
        defer zstd.deinit();
    }

    var benchmarkData: data.BenchmarkData = .{};
    benchmarkData.size = ptr.len;

    var scopes: std.ArrayListAligned(data.Scope, null) = .empty;
    defer scopes.deinit(allocator);
    try scopes.append(allocator, data.Scope{ .intervals = .empty });
    var top = &scopes.items[scopes.items.len - 1];
    try top.intervals.append(allocator, 0);

    var idx: usize = 0;
    while (true) {
        if (tokenIt.next()) |token| {
            if (token.type != tokens.TokenType.Opening) {
                return Errors.UnexpectedToken;
            }
        } else break;
        idx = tokenIt.pos;
        const level_start_idx = idx - 1;

        if (tokenIt.next()) |token| {
            if (CmdMap.get(token.span)) |cmd| {
                switch (cmd) {
                    .set_logic => {
                        if (tokenIt.next()) |logicToken| {
                            benchmarkData.logic = logicToken.span;
                            idx = try skip_rest_of_term(&tokenIt);
                        } else break;
                    },
                    .set_info => {
                        if (tokenIt.next()) |attrToken| {
                            if (AttrMap.get(attrToken.span)) |attr| {
                                switch (attr) {
                                    .smt_lib_version => {
                                        try if (tokenIt.next()) |x| {
                                            if (x.type != tokens.TokenType.Symbol)
                                                return Errors.UnexpectedToken;
                                            benchmarkData.smt_lib_version = x.span;
                                        } else Errors.OutOfTokens;
                                    },
                                    .license => {
                                        const str = try get_string(&tokenIt);
                                        if (str.len > 150) {
                                            // TODO
                                            // This is a bad hack, There should be
                                            // a proper detection routine here.
                                            benchmarkData.license = "CMU SoSy Lab";
                                        } else {
                                            benchmarkData.license = str;
                                        }
                                    },
                                    .category => {
                                        const str = try get_string(&tokenIt);
                                        benchmarkData.category = str;
                                    },
                                    .status => {
                                        try if (tokenIt.next()) |x| {
                                            if (x.type != tokens.TokenType.Symbol)
                                                return Errors.UnexpectedToken;
                                            top.data.status = x.span;
                                        } else Errors.OutOfTokens;
                                    },
                                    .source => {
                                        const str = try get_string(&tokenIt);
                                        benchmarkData.set_source(str);
                                    },
                                }
                            }
                        } else break;
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .assert => {
                        top.data.assertsCount += 1;
                        _ = try read_term(&tokenIt, &top.data);
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .declare_fun => {
                        _ = tokenIt.next(); // name
                        _ = tokenIt.next(); // Skip (
                        if (tokenIt.peek()) |tkn| {
                            if (tkn.type == tokens.TokenType.Closing) {
                                top.data.declareConstCount += 1;
                                _ = tokenIt.next(); // Consume
                            } else {
                                top.data.declareFunCount += 1;
                                idx = try skip_rest_of_term(&tokenIt);
                            }
                            idx = try skip_rest_of_term(&tokenIt);
                        } else break;
                    },
                    .declare_const => {
                        top.data.declareConstCount += 1;
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .declare_sort => {
                        top.data.declareSortCount += 1;
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .define_fun => {
                        _ = tokenIt.next(); // name
                        _ = tokenIt.next(); // Skip (
                        if (tokenIt.peek()) |tkn| {
                            if (tkn.type == tokens.TokenType.Closing) {
                                top.data.constantFunCount += 1;
                                _ = tokenIt.next(); // Consume
                            } else {
                                top.data.defineFunCount += 1;
                                idx = try skip_rest_of_term(&tokenIt);
                            }
                        } else return Errors.OutOfTokens;
                        // Return sort of the defined function
                        _ = try read_term(&tokenIt, &top.data);
                        // Definition
                        _ = try read_term(&tokenIt, &top.data);
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .define_fun_rec => {
                        top.data.defineFunRecCount += 1;
                        _ = tokenIt.next(); // name
                        _ = try read_term(&tokenIt, &top.data); // In
                        _ = try read_term(&tokenIt, &top.data); // out sort
                        _ = try read_term(&tokenIt, &top.data); // Definition
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .define_funs_rec => {
                        var count: usize = 0;
                        _ = tokenIt.next(); // Opening (
                        while (true) {
                            if (tokenIt.peek()) |tkn| {
                                if (tkn.type == tokens.TokenType.Closing) {
                                    _ = tokenIt.next();
                                    break;
                                } else {
                                    _ = try read_term(&tokenIt, &top.data); //Signature
                                    count += 1;
                                }
                            } else return Errors.OutOfTokens;
                        }
                        top.data.defineFunRecCount += count;
                        _ = try read_term(&tokenIt, &top.data); //Definition
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .declare_datatype => {
                        top.data.declareDatatypeCount += 1;
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .declare_datatypes => {
                        _ = tokenIt.next(); // Opening (
                        while (true) {
                            if (tokenIt.peek()) |tkn| {
                                if (tkn.type == tokens.TokenType.Closing) {
                                    _ = tokenIt.next();
                                    break;
                                } else {
                                    _ = try read_term(&tokenIt, &top.data); //Signature
                                    top.data.declareDatatypeCount += 1;
                                }
                            } else return Errors.OutOfTokens;
                        }
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .define_sort => {
                        top.data.defineSortCount += 1;
                        idx = try skip_rest_of_term(&tokenIt);
                    },
                    .push => {
                        const old_idx = top.intervals.items[top.intervals.items.len - 1];
                        top.data.normalizedSize += (level_start_idx - old_idx);

                        try top.intervals.append(allocator, level_start_idx);

                        if (tokenIt.next()) |tkn| {
                            if (tkn.type == tokens.TokenType.Symbol) {
                                const num = try std.fmt.parseInt(usize, tkn.span, 10);
                                for (0..num) |_| {
                                    const new = data.Scope{
                                        .intervals = .empty,
                                        .data = top.data,
                                    };
                                    try scopes.append(allocator, new);
                                    top = &scopes.items[scopes.items.len - 1];
                                }
                            } else {
                                return Errors.UnexpectedToken;
                            }
                        } else return Errors.OutOfTokens;
                        idx = try skip_rest_of_term(&tokenIt);
                        try top.intervals.append(allocator, idx);
                    },
                    .pop => {
                        try top.intervals.append(allocator, level_start_idx);

                        if (tokenIt.next()) |tkn| {
                            if (tkn.type == tokens.TokenType.Symbol) {
                                const num = try std.fmt.parseInt(usize, tkn.span, 10);
                                for (0..num) |_| {
                                    top.intervals.deinit(allocator);
                                    _ = scopes.pop();
                                    top = &scopes.items[scopes.items.len - 1];
                                }
                            } else {
                                return Errors.UnexpectedToken;
                            }
                        } else return Errors.OutOfTokens;

                        idx = try skip_rest_of_term(&tokenIt);
                        try top.intervals.append(allocator, idx);
                    },
                    .check_sat, .check_sat_assuming => {
                        const old_idx = top.intervals.items[top.intervals.items.len - 1];

                        try top.intervals.append(allocator, level_start_idx);
                        idx = try skip_rest_of_term(&tokenIt);

                        benchmarkData.queryCount += 1;
                        // With check-sat we have to use the idx after the command,
                        // because we want to take its size into account.
                        top.data.normalizedSize += (idx - old_idx);
                        if (!build_options.no_compression) {
                            top.data.compressedSize = try zstd.compressedSizeIntervalls(
                                ptr,
                                &scopes,
                                ptr[level_start_idx..idx],
                            );
                        }

                        try top.data.print(stdout);
                        // try print_subproblem(stdout, ptr, &scopes, ptr[level_start_idx..idx]);
                        _ = try stdout.write(",\n");
                        try stdout.flush();

                        try top.intervals.append(allocator, idx);
                    },
                    .exit => {
                        break;
                    },
                    .reset_assertions => {
                        return if (build_options.benchmark_commands)
                            Errors.NonBenchmarkCmd
                        else
                            Errors.UnsupportedCmd;
                    },
                    else => {
                        // Unkown command, fail or do nothing
                        if (build_options.benchmark_commands) {
                            return Errors.NonBenchmarkCmd;
                        } else {
                            idx = try skip_rest_of_term(&tokenIt);
                        }
                    },
                }
            } else {
                idx = try skip_rest_of_term(&tokenIt);
            }
        } else {
            return Errors.OutOfTokens;
        }
    }

    benchmarkData.isIncremental = benchmarkData.queryCount > 1;
    if (!build_options.no_compression) {
        benchmarkData.compressedSize = try zstd.compressedSizeSlice(ptr);
    }
    try benchmarkData.print(stdout);
    _ = try stdout.write("\n]\n");
    try stdout.flush();
    return 0;
}
