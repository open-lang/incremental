//! Persistence: round trips, a version mismatch, a corrupt file.
use index { new_database, define_query, set_input, read_input, ask_query, get_query_value, save_database, load_database, database_to_text, database_from_text, query_statistics, explain_query, DURABILITY_HIGH }
use lib.codec { encode_value, decode_value }

fn tmp(name) = {
    let dir = fs.join(unwrap_or(os.get_env("TMPDIR"), "/tmp"), "incremental-tests-" + show(time.now_ms()) + "-" + random.randstr(6))
    let _m = fs.create_dir_all(dir)
    fs.join(dir, name)
}

test "values keep their kinds through the codec" {
    let vs = [1, -3, 2.5, 1.0, "s", true, (), [1, [2]], (1, "a"), (1, 2.0, [3]), { a: 1, b: { c: (1, 2) } }, Ok(3), Err("x"), { x: 1 }]
    for v in vs {
        let back = decode_value(unwrap(json.parse(unwrap(json.stringify(encode_value(v))))))
        assert_eq(back, v)
        assert_eq(typeof(back) == "Float", typeof(v) == "Float")
    }
    assert_true(is_err(attempt(() => encode_value((x) => x))))
}

let LEN = define_query("len", (cx, p) => str.length(read_input(cx, "file", p) ?? ""))
let TOTAL = define_query("total", (cx, ps) => fold(ps, 0, (acc, p) => acc + ask_query(cx, LEN, p)))

test "a database saved and loaded reuses its entries" {
    let path = tmp("db.json")
    let d0 = new_database() |> set_input("file", "a", "hello") |> set_input("file", "b", "yo", DURABILITY_HIGH)
    let (t, d1) = get_query_value(d0, TOTAL, ["a", "b"])
    assert_eq(t, 7)
    assert_eq(save_database(d1, path, "v1"), Ok(()))
    let d2 = load_database(path, [LEN, TOTAL], "v1")
    assert_eq(d2.origin.warm, true)
    assert_eq(d2.origin.entries, 3)
    // the world set again: equal, so nothing runs
    let d3 = d2 |> set_input("file", "a", "hello") |> set_input("file", "b", "yo", DURABILITY_HIGH)
    let (t2, d4) = get_query_value(d3, TOTAL, ["a", "b"])
    assert_eq(t2, 7)
    assert_eq(map_get(query_statistics(d4), "len"), ())
    // a change after the load: only what it reaches
    let (t3, d5) = get_query_value(set_input(d4, "file", "a", "hey"), TOTAL, ["a", "b"])
    assert_eq(t3, 5)
    assert_eq(query_statistics(d5).len.runs, 1)
    assert_eq(explain_query(d5, TOTAL, ["a", "b"]).chain[0].query, "len")
}

test "a version mismatch, a corrupt file, a missing one: a cold start" {
    let path = tmp("db.json")
    let (t, d1) = get_query_value(set_input(new_database(), "file", "a", "x"), LEN, "a")
    let _s = save_database(d1, path, "v1")
    let old = load_database(path, [LEN], "v2")
    assert_eq(old.origin.warm, false)
    assert_true(str.contains(old.origin.why, "version"))
    assert_eq(map_len(old.memo), 0)
    let _w = fs.write_file(path, "{\"format\": \"olang-incremental\", \"codec\": 1, \"memo\": [")
    assert_eq(load_database(path, [LEN], "v1").origin.warm, false)
    let _w2 = fs.write_file(path, "{\"format\": \"olang-incremental\", \"codec\": 99}")
    assert_eq(load_database(path, [LEN], "v1").origin.warm, false)
    let _w3 = fs.write_file(path, "{\"format\": \"olang-incremental\", \"codec\": 1, \"version\": \"v1\", \"rev\": 3, \"last\": [1], \"inputs\": [], \"memo\": []}")
    assert_eq(load_database(path, [LEN], "v1").origin.warm, false)
    assert_eq(load_database(path + ".nope", [LEN], "v1").origin.warm, false)
    // a cold start still works
    let (v, d2) = get_query_value(load_database(path, [LEN], "v1"), LEN, "a")
    assert_eq(v, 0)
}

test "entries of unknown queries, or of values that can't be saved, are left out safely" {
    let FN = define_query("fn", (cx, p) => (x) => x + str.length(read_input(cx, "file", p)))
    let USE = define_query("use", (cx, p) => ask_query(cx, FN, p)(1))
    let (v, d1) = get_query_value(set_input(new_database(), "file", "a", "abc"), USE, "a")
    assert_eq(v, 4)
    let d2 = unwrap(database_from_text(database_to_text(d1), [FN, USE]))
    assert_eq(map_len(d2.memo), 1)
    let (v2, d3) = get_query_value(set_input(d2, "file", "a", "abcd"), USE, "a")
    assert_eq(v2, 5)
    // an input that can't be saved: what read it is left out too
    let ONE = define_query("one", (cx, p) => if read_input(cx, "fns", p) == () => 0 else => 1)
    let (w, e1) = get_query_value(set_input(new_database(), "fns", "f", (x) => x), ONE, "f")
    assert_eq(w, 1)
    let e2 = unwrap(database_from_text(database_to_text(e1), [ONE]))
    assert_eq(map_len(e2.memo), 0)
    assert_eq(map_len(e2.inputs), 0)
}

test "a payload changed after it was written is refused: a cold start" {
    let (t, d1) = get_query_value(set_input(new_database(), "file", "a", "hello"), LEN, "a")
    let text = database_to_text(d1, "v1")
    assert_true(is_ok(database_from_text(text, [LEN], "v1")))
    // one digit changed in the payload, the header as it was
    let tampered = str.replace(text, "\"hello\"", "\"hellp\"")
    assert_ne(tampered, text)
    let r = database_from_text(tampered, [LEN], "v1")
    assert_true(is_err(r))
    assert_true(str.contains(show(r), "not the one written"))
    // the revision moved back in the header, the payload as it was
    let back = str.replace(text, "\"rev\":2", "\"rev\":1")
    assert_ne(back, text)
    assert_true(is_err(database_from_text(back, [LEN], "v1")))
    // a truncated file
    assert_true(is_err(database_from_text(str.substring(text, 0, str.length(text) - 3), [LEN], "v1")))
    assert_true(is_err(database_from_text("", [LEN], "v1")))
}

test "a loaded entry says so until it is asked, and keeps its kinds" {
    let PAIR = define_query("pair", (cx, p) => (str.length(read_input(cx, "file", p) ?? ""), [p, 1.5]))
    let (v, d1) = get_query_value(set_input(new_database(), "file", (1, "a"), "hey"), PAIR, (1, "a"))
    let d2 = unwrap(database_from_text(database_to_text(d1), [PAIR]))
    assert_eq(explain_query(d2, PAIR, (1, "a")).how, "loaded")
    let d3 = set_input(d2, "file", (1, "a"), "hey")
    let (v2, d4) = get_query_value(d3, PAIR, (1, "a"))
    assert_eq(v2, v)
    assert_eq(map_get(query_statistics(d4), "pair") ?? { runs: 0 }, { runs: 0, hits: 1, verifies: 0, cutoffs: 0, ms: 0.0, verify_ms: 0.0 })
    let (v3, d5) = get_query_value(set_input(d4, "file", (1, "a"), "hello"), PAIR, (1, "a"))
    assert_eq(v3, (5, [(1, "a"), 1.5]))
}
