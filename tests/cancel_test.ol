//! Cancellation and concurrency: a cancelled computation leaves nothing
//! behind; tasks compute on snapshots and merge.
use index { new_database, define_query, set_input, read_input, ask_query, get_query_value, try_get_query_value, get_query_values_in_parallel, new_cancel_token, cancel_computation, is_cancelled, is_cancellation_error, memo_size, query_statistics, explain_query }

test "a cancelled get raises, leaves no partial entry, and the database stands" {
    let tok = new_cancel_token()
    let SLOW = define_query("slow", (cx, k) => {
        let mut acc = 0
        for i in range(0, 50) {
            if i == 10 => cancel_computation(tok)
            acc = acc + read_input(cx, "n", i % 3)
        }
        acc
    })
    let OUTER = define_query("outer", (cx, k) => ask_query(cx, SLOW, k) + 1)
    let d0 = new_database() |> set_input("n", 0, 1) |> set_input("n", 1, 2) |> set_input("n", 2, 3)
    let r = try_get_query_value(d0, OUTER, (), tok)
    assert_true(is_err(r))
    assert_true(is_cancellation_error(match r { Err(e) => e, Ok(x) => "" }))
    assert_true(is_cancelled(tok))
    assert_eq(memo_size(d0), 0)
    // the same query on a fresh token completes
    let (v, d1) = get_query_value(d0, OUTER, ())
    assert_eq(v, 1 + 17 * 1 + 17 * 2 + 16 * 3)
}

test "a token cancelled from another task stops a long query" {
    let tok = new_cancel_token()
    let SPIN = define_query("spin", (cx, k) => {
        let mut n = 0
        while n < 100000000 { n = n + read_input(cx, "one", 0) }
        n
    })
    let d0 = set_input(new_database(), "one", 0, 1)
    let t = spawn { time.sleep(30); cancel_computation(tok) }
    let r = try_get_query_value(d0, SPIN, (), tok)
    let _j = task.join(t)
    assert_true(is_err(r))
    assert_true(is_cancellation_error(match r { Err(e) => e, Ok(x) => "" }))
}

test "get_par computes in tasks and merges the entries" {
    let SQ = define_query("sq", (cx, k) => read_input(cx, "n", k) * read_input(cx, "n", k))
    let SUM = define_query("sum", (cx, ks) => fold(ks, 0, (acc, k) => acc + ask_query(cx, SQ, k)))
    let d0 = new_database() |> set_input("n", 1, 2) |> set_input("n", 2, 3) |> set_input("n", 3, 4)
    let (vs, d1) = get_query_values_in_parallel(d0, [(SQ, 1), (SQ, 2), (SQ, 3)])
    assert_eq(vs, [4, 9, 16])
    assert_eq(memo_size(d1), 3)
    assert_eq(query_statistics(d1).sq.runs, 3)
    // the merged entries are reused
    let (s, d2) = get_query_value(d1, SUM, [1, 2, 3])
    assert_eq(s, 29)
    assert_eq(query_statistics(d2).sq.runs, 3)
    assert_eq(query_statistics(d2).sq.hits, 3)
}

test "get_par counts each hit once, the base's quick hits included" {
    let SQ = define_query("sq", (cx, k) => read_input(cx, "n", k) * read_input(cx, "n", k))
    let d0 = new_database() |> set_input("n", 1, 2) |> set_input("n", 2, 3)
    let (a, d1) = get_query_value(d0, SQ, 1)
    let (b, d2) = get_query_value(d1, SQ, 1)
    assert_eq(query_statistics(d2).sq.hits, 1)
    let (vs, d3) = get_query_values_in_parallel(d2, [(SQ, 1), (SQ, 2)])
    assert_eq(vs, [4, 9])
    assert_eq(query_statistics(d3).sq.hits, 2)
    assert_eq(query_statistics(d3).sq.runs, 2)
}
