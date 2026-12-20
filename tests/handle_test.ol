//! The handle: a cell keeping one database current.
use index { define_query, read_input, ask_query, new_handle, handle_get_query_value, handle_set_input, handle_remove_input, handle_database, handle_replace_database, explain_query, query_statistics, new_database }

test "a handle keeps the database across calls" {
    let LEN = define_query("len", (cx, p) => str.length(read_input(cx, "file", p) ?? ""))
    let h = new_handle()
    handle_set_input(h, "file", "a", "hello")
    assert_eq(handle_get_query_value(h, LEN, "a"), 5)
    assert_eq(handle_get_query_value(h, LEN, "a"), 5)
    assert_eq(query_statistics(handle_database(h)).len.runs, 1)
    handle_set_input(h, "file", "a", "hi")
    assert_eq(handle_get_query_value(h, LEN, "a"), 2)
    assert_eq(explain_query(handle_database(h), LEN, "a").how, "recomputed")
    handle_remove_input(h, "file", "a")
    assert_eq(handle_get_query_value(h, LEN, "a"), 0)
    handle_replace_database(h, new_database())
    assert_eq(map_len(handle_database(h).memo), 0)
}

test "a query that raises leaves the handle as it was" {
    let BAD = define_query("bad", (cx, p) => raise("nope"))
    let OK = define_query("ok", (cx, p) => 1)
    let h = new_handle()
    assert_eq(handle_get_query_value(h, OK, ()), 1)
    let r = attempt(() => handle_get_query_value(h, BAD, ()))
    assert_true(is_err(r))
    assert_eq(map_len(handle_database(h).memo), 1)
}
