//! The speed budgets, measured (each a median of repeated runs, so a
//! busy machine moves them less): `olang tools/bench.ol` (BENCH_N scales
//! the large cases, 1 by default). Prints one line a budget, measured
//! against its limit, and the numbers as JSON last.

use index { DURABILITY_LOW, DURABILITY_HIGH, input_key, query_key, new_database, define_query, set_input, set_inputs, read_input, ask_query, get_query_value, get_query_values, new_handle, handle_get_query_value, handle_set_input, database_to_text, database_from_text, memo_size }

let SCALE = match os.get_env("BENCH_N") { Ok(v) => to_float(v), Err(e) => 1.0 }

fn now() = time.monotonic()

// The median of `reps` timings of `f()`, in milliseconds.
fn med(reps, f) = {
    let ts = sort(map(range(0, reps), (i) => { let t0 = now(); let _x = f(); now() - t0 }))
    ts[len(ts) / 2]
}

fn line(name, value, unit, limit) = {
    let ok = value <= limit
    println(`${if ok => "ok  " else => "over"}  ${name}: ${math.round(value * 1000.0) / 1000.0} ${unit} (budget ${limit} ${unit})`)
    { name: name, value: value, unit: unit, budget: limit, ok: ok }
}

let LEAF = define_query("leaf", (cx, i) => read_input(cx, "in", i) + 1)
let MID = define_query("mid", (cx, j) => fold(range(j * 100, j * 100 + 100), 0, (acc, i) => acc + ask_query(cx, LEAF, i)))
let TOP = define_query("top", (cx, n) => fold(range(0, n), 0, (acc, j) => acc + ask_query(cx, MID, j)))
let WIDE = define_query("wide", (cx, n) => fold(range(0, n), 0, (acc, i) => acc + read_input(cx, "in", i)))

// 1. a verified hit, nothing changed (the same revision), through a handle
fn hit_us() = {
    let h = new_handle(set_input(new_database(), "in", 0, 1))
    let _w = handle_get_query_value(h, LEAF, 0)
    let n = 20000
    let ms = med(5, () => { for i in range(0, n) { let _v = handle_get_query_value(h, LEAF, 0) } })
    ms * 1000.0 / to_float(n)
}

// 1b. a verified hit after an unrelated input changed (one dependency
// checked): the median of 7 trials, each less the cost of its sets alone
fn verify_us() = {
    let n = 5000
    let trials = map(range(0, 7), (t) => {
        let mut d = set_input(set_input(new_database(), "in", 0, 1), "other", 0, 0)
        let (v0, d0) = get_query_value(d, LEAF, 0)
        d = d0
        let t0 = now()
        for i in range(0, n) {
            d = set_input(d, "other", 0, i + 1)
            let (v, d2) = get_query_value(d, LEAF, 0)
            d = d2
        }
        let total = now() - t0
        let mut e = d
        let t1 = now()
        for i in range(0, n) { e = set_input(e, "other", 0, n + i + 1) }
        (total - (now() - t1)) * 1000.0 / to_float(n)
    })
    sort(trials)[3]
}

// 2. a dependency read: a query reading n inputs, against the same reads of a map
fn read_us() = {
    let n = 2000
    let d = set_inputs(new_database(), map(range(0, n), (i) => ("in", i, i)))
    let inc = med(5, () => get_query_value(d, WIDE, n))
    let plain = med(5, () => fold(range(0, n), 0, (acc, i) => acc + map_get(d.inputs, input_key("in", i))[0]))
    (inc - plain) * 1000.0 / to_float(n)
}

// 3. a 10,000-query graph (100 × 100 leaves over high inputs, one low), one low input changed
fn graph_ms() = {
    let mids = 100
    let n = mids * 100
    let d0 = set_inputs(new_database(), map(range(0, n), (i) => ("in", i, i, if i == 7 => DURABILITY_LOW else => DURABILITY_HIGH)))
    let (t, d1) = get_query_value(d0, TOP, mids)
    let first = med(1, () => get_query_value(d0, TOP, mids))
    let d2 = set_input(d1, "in", 7, 1000, DURABILITY_LOW)
    let changed = med(5, () => get_query_value(d2, TOP, mids))
    let d3 = set_input(d1, "in", 7, 7 + 0, DURABILITY_LOW)
    let none = med(5, () => get_query_value(d3, TOP, mids))
    { first: first, changed: changed, entries: memo_size(d1) }
}

// 4. memory: the heap's growth for 10,000 entries, a byte each
fn memory_bytes() = {
    let n = 10000
    let d0 = set_inputs(new_database(), map(range(0, n), (i) => ("in", i, i, DURABILITY_HIGH)))
    let reqs = map(range(0, n), (i) => (LEAF, i))
    let before = runtime.memory().heap
    let (vs, d1) = get_query_values(d0, reqs)
    let after = runtime.memory().heap
    // what the values and keys alone take: the same in a plain map
    let b2 = runtime.memory().heap
    let plain = fold(range(0, n), #{}, (acc, i) => map_set(acc, query_key(LEAF, i), i + 1))
    let a2 = runtime.memory().heap
    let _keep = (d1, plain)
    to_float((after - before) - (a2 - b2)) / to_float(n)
}

// 5. persistence: 50,000 entries saved and loaded
fn persist_ms() = {
    let n = to_int(50000.0 * SCALE)
    let d0 = set_inputs(new_database(), map(range(0, n), (i) => ("in", i, i, DURABILITY_HIGH)))
    let (vs, d1) = get_query_values(d0, map(range(0, n), (i) => (LEAF, i)))
    let t0 = now()
    let text = database_to_text(d1, "b")
    let save_ms = now() - t0
    // the median of 5 loads
    let load_ms = med(5, () => unwrap(database_from_text(text, [LEAF], "b")))
    let d2 = unwrap(database_from_text(text, [LEAF], "b"))
    { entries: memo_size(d2), save: save_ms, load: load_ms, bytes: str.length(text) }
}

let h = hit_us()
let v = verify_us()
let r = read_us()
let g = graph_ms()
let m = memory_bytes()
let p = persist_ms()
let rows = [
    line("a verified hit, nothing changed (handle)", h, "µs", 2.0),
    line("a verified hit after an unrelated change (one dependency checked)", v, "µs", 2.0),
    line("a dependency read, over the read itself", r, "µs", 1.0),
    line(`a ${g.entries}-entry graph, one low input changed, verified`, g.changed, "ms", 5.0),
    line("memory a memo entry, over its key and value", m, "bytes", 200.0),
    line(`persistence: ${p.entries} entries loaded`, p.load, "ms", 100.0)
]
println(`(the graph computed from nothing: ${math.round(g.first)} ms; ${p.entries} entries saved in ${math.round(p.save)} ms, ${p.bytes} bytes)`)
println(unwrap(json.stringify({ rows: rows, graph: g, persist: p })))
