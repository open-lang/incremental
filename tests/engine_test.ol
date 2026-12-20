//! The engine: values, verification, cutoff, durability, explain, gc.
use index { DURABILITY_LOW, DURABILITY_MEDIUM, DURABILITY_HIGH, new_database, define_query, query_key, set_input, set_inputs, remove_input, peek_input, read_input, ask_query, get_query_value, get_query_values, explain_query, query_dependencies, queries_reading_input, query_statistics, reset_statistics, memo_size, drop_unread_entries }

// A counter of each body run, kept in the input "runs" (outside the db: a cell).
fn counting(runs, name, f) = define_query(name, (cx, a) => { cell.set(runs, map_set(cell.get(runs), name, (map_get(cell.get(runs), name) ?? 0) + 1)); f(cx, a) })
fn ran(runs, name) = map_get(cell.get(runs), name) ?? 0

test "a query is computed once and reused" {
    let runs = cell(#{})
    let LEN = counting(runs, "len", (cx, p) => str.length(read_input(cx, "file", p)))
    let d0 = set_input(new_database(), "file", "a", "hello")
    let (v1, d1) = get_query_value(d0, LEN, "a")
    let (v2, d2) = get_query_value(d1, LEN, "a")
    assert_eq(v1, 5)
    assert_eq(v2, 5)
    assert_eq(ran(runs, "len"), 1)
    assert_eq(query_statistics(d2).len.runs, 1)
    assert_eq(query_statistics(d2).len.hits, 1)
}

test "setting an equal value is no change" {
    let d0 = set_input(new_database(), "file", "a", "x")
    let d1 = set_input(d0, "file", "a", "x")
    assert_eq(d1.revision, d0.revision)
    assert_eq(peek_input(d1, "file", "a"), "x")
    let d2 = set_input(d1, "file", "a", "y")
    assert_eq(d2.revision, d0.revision + 1)
}

test "a change reruns only what read it, and early cutoff stops the rest" {
    let runs = cell(#{})
    let WORDS = counting(runs, "words", (cx, p) => len(filter(str.split(read_input(cx, "file", p), " "), (w) => w != "")))
    let BIG = counting(runs, "big", (cx, p) => ask_query(cx, WORDS, p) > 2)
    let OTHER = counting(runs, "other", (cx, p) => read_input(cx, "file", "b"))
    let d0 = new_database() |> set_input("file", "a", "one two three") |> set_input("file", "b", "B")
    let (big, d1) = get_query_value(d0, BIG, "a")
    let (o, d2) = get_query_value(d1, OTHER, "x")
    assert_eq(big, true)
    // more spaces: words reruns, its answer is equal, big doesn't
    let d3 = set_input(d2, "file", "a", "one  two  three")
    let (big2, d4) = get_query_value(d3, BIG, "a")
    let (o2, d5) = get_query_value(d4, OTHER, "x")
    assert_eq(big2, true)
    assert_eq(ran(runs, "words"), 2)
    assert_eq(ran(runs, "big"), 1)
    assert_eq(ran(runs, "other"), 1)
    assert_eq(query_statistics(d5).words.cutoffs, 1)
    let ex = explain_query(d5, BIG, "a")
    assert_eq(ex.ran, false)
    assert_eq(ex.how, "verified")
    let exw = explain_query(d5, WORDS, "a")
    assert_eq(exw.how, "recomputed")
    assert_eq(exw.cutoff, true)
    assert_eq(map(exw.chain, (s) => s.kind), ["input"])
    // a real change: the chain from big down to the file
    let d6 = set_input(d5, "file", "a", "one")
    let (big3, d7) = get_query_value(d6, BIG, "a")
    assert_eq(big3, false)
    let ex3 = explain_query(d7, BIG, "a")
    assert_eq(ex3.ran, true)
    assert_eq(ex3.how, "recomputed")
    assert_eq(map(ex3.chain, (s) => s.kind), ["query", "input"])
    assert_eq(ex3.chain[0].query, "words")
    assert_eq(ex3.chain[1].name, "a")
}

test "a query's own eq decides the cutoff" {
    let runs = cell(#{})
    let LOWER = counting(runs, "lower", (cx, k) => read_input(cx, "s", k))
    let LOWER_EQ = define_query("lower_eq", (cx, k) => ask_query(cx, LOWER, k), (a, b) => str.to_lower(a) == str.to_lower(b))
    let UP = counting(runs, "up", (cx, k) => str.to_upper(ask_query(cx, LOWER_EQ, k)))
    let d0 = set_input(new_database(), "s", 1, "abc")
    let (u, d1) = get_query_value(d0, UP, 1)
    let (u2, d2) = get_query_value(set_input(d1, "s", 1, "ABC"), UP, 1)
    assert_eq(u2, "ABC")
    assert_eq(ran(runs, "up"), 1)
    assert_eq(ran(runs, "lower"), 2)
}

test "durability: a low change skips checking what read only high inputs" {
    let runs = cell(#{})
    let STD = counting(runs, "std", (cx, n) => read_input(cx, "std", n) + "!")
    let BUF = counting(runs, "buf", (cx, n) => read_input(cx, "buf", n))
    let d0 = new_database() |> set_input("std", "core", "c", DURABILITY_HIGH) |> set_input("buf", "x", "1", DURABILITY_LOW)
    let (s, d1) = get_query_value(d0, STD, "core")
    let (b, d2) = get_query_value(d1, BUF, "x")
    let d3 = set_input(d2, "buf", "x", "2", DURABILITY_LOW)
    let (s2, d4) = get_query_value(d3, STD, "core")
    assert_eq(explain_query(d4, STD, "core").how, "durable")
    assert_eq(query_statistics(d4).std.verifies, 0)
    let (b2, d5) = get_query_value(d4, BUF, "x")
    assert_eq(b2, "2")
    // a high change reaches it
    let d6 = set_input(d5, "std", "core", "d", DURABILITY_HIGH)
    let (s3, d7) = get_query_value(d6, STD, "core")
    assert_eq(s3, "d!")
    assert_eq(ran(runs, "std"), 2)
}

test "a missing input read is seen when it is set later" {
    let Q = define_query("maybe", (cx, k) => read_input(cx, "f", k) ?? "none")
    let d0 = set_input(new_database(), "std", "x", 1, DURABILITY_HIGH)
    let (v, d1) = get_query_value(d0, Q, "k")
    assert_eq(v, "none")
    let (v2, d2) = get_query_value(set_input(d1, "f", "k", "here", DURABILITY_HIGH), Q, "k")
    assert_eq(v2, "here")
}

test "unset drops what read the input" {
    let Q = define_query("q", (cx, k) => read_input(cx, "f", k))
    let R = define_query("r", (cx, k) => ask_query(cx, Q, k))
    let (v, d1) = get_query_value(set_input(new_database(), "f", 1, "a"), R, 1)
    assert_eq(len(queries_reading_input(d1, "f", 1)), 1)
    let d2 = remove_input(d1, "f", 1)
    assert_eq(memo_size(d2), 1)
    let (v2, d3) = get_query_value(d2, R, 1)
    assert_eq(v2, ())
    assert_eq(explain_query(d3, R, 1).how, "recomputed")
}

test "deps lists what a query read, in order" {
    let A = define_query("a", (cx, k) => read_input(cx, "x", 1) + read_input(cx, "y", 2))
    let B = define_query("b", (cx, k) => ask_query(cx, A, k) * 2)
    let d0 = new_database() |> set_input("x", 1, 3) |> set_input("y", 2, 4)
    let (v, d1) = get_query_value(d0, B, ())
    assert_eq(v, 14)
    assert_eq(map(query_dependencies(d1, A, ()), (s) => s.input), ["x", "y"])
    assert_eq(map(query_dependencies(d1, B, ()), (s) => s.query), ["a"])
}

// A query that asks itself.
let CYC = define_query("cyc", (cx, k) => ask_query(cx, CYC, k))

test "a cycle raises, and the database is unchanged" {
    let r = attempt(() => get_query_value(new_database(), CYC, 1))
    assert_true(is_err(r))
    assert_true(str.contains(show(r), "cycle"))
}

test "a query that raises leaves no entry" {
    let BAD = define_query("bad", (cx, k) => if read_input(cx, "f", k) == () => raise("no file") else => 1)
    let d0 = new_database()
    let r = attempt(() => get_query_value(d0, BAD, "x"))
    assert_true(is_err(r))
    assert_eq(memo_size(d0), 0)
}

test "get_many answers several in one computation" {
    let SQ = define_query("sq", (cx, k) => read_input(cx, "n", k) * read_input(cx, "n", k))
    let d0 = new_database() |> set_input("n", 1, 2) |> set_input("n", 2, 3)
    let (vs, d1) = get_query_values(d0, [(SQ, 1), (SQ, 2)])
    assert_eq(vs, [4, 9])
    assert_eq(memo_size(d1), 2)
}

test "gc drops entries unread for a while, and keeps a budget" {
    let Q = define_query("q", (cx, k) => read_input(cx, "n", k))
    let mut d = new_database() |> set_input("n", 1, 1) |> set_input("n", 2, 2) |> set_input("n", 3, 3)
    let (a, d1) = get_query_value(d, Q, 1)
    let (b, d2) = get_query_value(set_input(d1, "n", 9, 0), Q, 2)
    let (c, d3) = get_query_value(set_input(d2, "n", 9, 1), Q, 3)
    assert_eq(memo_size(d3), 3)
    assert_eq(memo_size(drop_unread_entries(d3, 1)), 2)
    assert_eq(memo_size(drop_unread_entries(d3, 0)), 1)
    assert_eq(memo_size(drop_unread_entries(d3, 100, 1)), 1)
    let (c2, d4) = get_query_value(drop_unread_entries(d3, 0), Q, 1)
    assert_eq(c2, 1)
    assert_eq(map_len(reset_statistics(d4).stats), 0)
}

test "a verified entry takes its dependencies' durability as they stand" {
    // b reads a's answer; a comes to read a low input with the same answer
    let A = define_query("a", (cx, k) => if read_input(cx, "sw", 0) == 1 => read_input(cx, "buf", 0) * 0 else => 0)
    let B = define_query("b", (cx, k) => ask_query(cx, A, k) + 1)
    let d0 = new_database() |> set_input("sw", 0, 0, DURABILITY_HIGH) |> set_input("buf", 0, 5, DURABILITY_LOW)
    let (v, d1) = get_query_value(d0, B, ())
    let (v2, d2) = get_query_value(set_input(d1, "sw", 0, 1, DURABILITY_HIGH), B, ())
    assert_eq(v2, 1)
    assert_eq(explain_query(d2, B, ()).dur, DURABILITY_LOW)
}

test "set_all is one revision, and equal values are no change" {
    let d0 = new_database() |> set_input("f", 1, "a")
    let d1 = set_inputs(d0, [("f", 1, "a"), ("f", 2, "b", DURABILITY_HIGH), ("g", 1, 3)])
    assert_eq(d1.revision, d0.revision + 1)
    assert_eq(d1.last_changed, [d1.revision, d1.revision, d1.revision])
    assert_eq(set_inputs(d1, [("f", 1, "a"), ("g", 1, 3)]).revision, d1.revision)
    let d2 = set_inputs(d1, [("g", 1, 4)])
    assert_eq(d2.last_changed, [d2.revision, d1.revision, d1.revision])
    assert_eq(peek_input(d2, "f", 2), "b")
}
