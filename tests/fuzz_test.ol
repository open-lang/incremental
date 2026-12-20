//! Fuzz cases: damaged files, cancellation at any read, tasks against the
//! oracle, and `explain_query`'s chains, over random programs.
use index { new_database, define_query, set_input, set_inputs, read_input, ask_query, get_query_value, try_get_query_value, get_query_values_in_parallel, explain_query, database_to_text, database_from_text, new_cancel_token, cancel_computation, is_cancellation_error, DURABILITY_HIGH }
use tests.program { random_program, oracle, node_query, node_value }

// A program's inputs, set at random values and durabilities: `(d, ins)`.
fn fz_world(n_in) = {
    let items = map(range(0, n_in), (i) => ("in", i, random.randint(0, 4), random.randint(0, 2)))
    (set_inputs(new_database(), items), fold(items, #{}, (acc, it) => map_set(acc, show(it[1]), it[2])))
}

// Every node answered, checked against the oracle: the database after.
fn fz_check_all(d0, node, prog, ins, what) = {
    let want = oracle(prog, ins)
    fold(range(0, len(prog)), d0, (d, k) => {
        let (v, d2) = get_query_value(d, node, k)
        assert_eq(v, want[k], what + ": node " + show(k))
        d2
    })
}

// `text` damaged one way, chosen by `r`.
fn fz_damage(text, r) = {
    let n = str.length(text)
    let at = random.randint(0, n - 1)
    let alphabet = ["0", "9", "\"", ",", "[", "]", "{", "}", "x", " ", "\n", "-", "1"]
    if r == 0 => str.substring(text, 0, at)
    else if r == 1 => str.substring(text, 0, at) + random.choice(alphabet) + str.substring(text, at + 1, n)
    else if r == 2 => str.substring(text, 0, at) + random.choice(alphabet) + str.substring(text, at, n)
    else if r == 3 => str.substring(text, 0, at) + str.substring(text, min(n, at + random.randint(1, 40)), n)
    else => {
        let b = random.randint(0, n - 1)
        str.substring(text, 0, min(at, b)) + str.substring(text, max(at, b), n) + str.substring(text, min(at, b), max(at, b))
    }
}

test "a damaged file is refused or loads whole: never a crash, never a wrong answer" {
    for seed in range(1, 6) {
        random.seed(seed)
        let prog = random_program(6, 14)
        let node = node_query(prog)
        let (d0, ins) = fz_world(6)
        let d1 = fz_check_all(d0, node, prog, ins, "before")
        let text = database_to_text(d1, "f")
        for t in range(0, 60) {
            let bad = fz_damage(text, t % 5)
            let r = database_from_text(bad, [node], "f")
            match r {
                Err(e) => (),
                Ok(d2) => {
                    // it loaded: it must answer as the oracle does
                    let _d = fz_check_all(d2, node, prog, ins, `seed ${seed} damage ${t}`)
                }
            }
        }
    }
}

test "a computation cancelled at any read leaves the database as it was, and the next answer is right" {
    for seed in range(1, 9) {
        random.seed(seed)
        let prog = random_program(5, 12)
        let node = node_query(prog)
        let (d0, ins) = fz_world(5)
        // half the nodes warm, so cancellations land in verifications too
        let warm = fold(range(0, 6), d0, (d, k) => get_query_value(d, node, k)[1])
        let d = set_input(warm, "in", 0, 9, DURABILITY_HIGH)
        let ins2 = map_set(ins, "0", 9)
        for k in range(0, len(prog)) {
            let tok = new_cancel_token()
            let reads = cell(0)
            let stop_at = random.randint(1, 6)
            // the same program, cancelling at the `stop_at`th read
            let hooked = define_query("node", (cx, j) => node_value(prog[j], (i) => {
                cell.set(reads, cell.get(reads) + 1)
                if cell.get(reads) == stop_at => cancel_computation(tok)
                read_input(cx, "in", i)
            }, (kk) => ask_query(cx, "node", kk)))
            let r = try_get_query_value(d, hooked, k, tok)
            match r {
                Err(e) => assert_true(is_cancellation_error(e), show(e)),
                Ok(x) => ()
            }
            // `d` is a value: whatever happened, it answers as the oracle does
            let (v, _d2) = get_query_value(d, node, k)
            assert_eq(v, oracle(prog, ins2)[k], `seed ${seed} node ${k} stop ${stop_at}`)
        }
    }
}

test "tasks agree with the oracle" {
    // seed 12 caught a merge that let a task's stale copy undo another's recompute
    for seed in [1, 2, 3, 4, 12] {
        random.seed(seed)
        let prog = random_program(6, 16)
        let node = node_query(prog)
        let (d0, ins) = fz_world(6)
        let mut d = d0
        let mut world = ins
        for step in range(0, 4) {
            let ks = random.sample(range(0, len(prog)), 5)
            let (vs, d2) = get_query_values_in_parallel(d, map(ks, (k) => (node, k)))
            let want = oracle(prog, world)
            assert_eq(vs, map(ks, (k) => want[k]), `seed ${seed} step ${step}`)
            let i = random.randint(0, 5)
            let v = random.randint(0, 4)
            d = set_input(d2, "in", i, v)
            world = map_set(world, show(i), v)
        }
        let _d = fz_check_all(d, node, prog, world, "after the tasks")
    }
}

test "a node computed again says why, down to the input that changed" {
    for seed in range(1, 9) {
        random.seed(seed)
        let prog = random_program(6, 14)
        let node = node_query(prog)
        let (d0, ins) = fz_world(6)
        let mut d = fz_check_all(d0, node, prog, ins, "first")
        let mut world = ins
        for step in range(0, 10) {
            let i = random.randint(0, 5)
            let v = random.randint(0, 9)
            let changed = map_get(world, show(i)) != v
            d = set_input(d, "in", i, v)
            world = map_set(world, show(i), v)
            d = fz_check_all(d, node, prog, world, `seed ${seed} step ${step}`)
            // an equal value is no new revision: each node's story stands
            // from the step before, so only a real change is examined
            for k in (if changed => range(0, len(prog)) else => []) {
                let ex = explain_query(d, node, k)
                assert_true(ex.known)
                if ex.how == "recomputed" => {
                    assert_true(len(ex.chain) > 0)
                    let tail = last(ex.chain)
                    assert_eq(tail.kind, "input")
                    assert_eq(tail.name, i)
                    assert_eq(tail.changed, d.revision)
                    // each step but the last is a query that was computed again
                    for s in take(ex.chain, len(ex.chain) - 1) { assert_eq(s.kind, "query") }
                }
            }
        }
    }
}
