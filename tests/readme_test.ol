//! The README's examples, run as they are written.
use index { new_database, set_input, get_query_value, define_query, read_input, ask_query, explain_query, new_handle, handle_set_input, handle_get_query_value, save_database, load_database, query_statistics }

let LINES = define_query("lines", (context, path) => map(str.split(read_input(context, "file", path) ?? "", "\n"), str.trim))
let COUNT = define_query("count", (context, path) => len(ask_query(context, LINES, path)))

test "a first program" {
    let d0 = set_input(new_database(), "file", "a.ol", "one\ntwo")
    let (n, d1) = get_query_value(d0, COUNT, "a.ol")
    let (n2, d2) = get_query_value(d1, COUNT, "a.ol")
    let d3 = set_input(d2, "file", "a.ol", "one\ntwo")
    let d4 = set_input(d3, "file", "a.ol", "one\ntwo  ")
    let (n3, d5) = get_query_value(d4, COUNT, "a.ol")
    assert_eq([n, n2, n3], [2, 2, 2])
    assert_eq(d3.revision, d2.revision)
    assert_eq(explain_query(d5, LINES, "a.ol").how, "recomputed")
    assert_eq(explain_query(d5, COUNT, "a.ol").how, "verified")
    assert_eq(query_statistics(d5).count.runs, 1)
    assert_eq(query_statistics(d5).lines.runs, 2)
}

test "a handle" {
    let h = new_handle()
    handle_set_input(h, "file", "a.ol", "x\ny\nz")
    assert_eq(handle_get_query_value(h, COUNT, "a.ol"), 3)
}

test "saving and loading" {
    let dir = fs.join(unwrap_or(os.get_env("TMPDIR"), "/tmp"), "incremental-readme-" + random.randstr(8))
    let _m = fs.create_dir_all(dir)
    let path = fs.join(dir, "db.json")
    let (n, d) = get_query_value(set_input(new_database(), "file", "a.ol", "one"), COUNT, "a.ol")
    let _ok = save_database(d, path, "v3")
    let back = load_database(path, [LINES, COUNT], "v3")
    assert_true(back.origin.warm)
    assert_false(load_database(path, [LINES, COUNT], "v4").origin.warm)
    let _r = fs.remove_dir_all(dir)
}
