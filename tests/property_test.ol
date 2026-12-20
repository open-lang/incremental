//! Properties: for random programs of queries and random input edits,
//! the incremental answer equals a from-scratch recompute (the oracle),
//! in every revision.
use index { DURABILITY_LOW, DURABILITY_MEDIUM, DURABILITY_HIGH, new_database, define_query, set_input, remove_input, read_input, ask_query, get_query_value, get_query_values, drop_unread_entries, query_statistics, database_to_text, database_from_text }
use tests.program { random_program, oracle, node_query }

fn run_property(seed, n_in, n_nodes, steps) = {
    random.seed(seed)
    let prog = random_program(n_in, n_nodes)
    let NODE = node_query(prog)
    let mut d = new_database()
    let mut ins = #{}
    for i in range(0, n_in) {
        let v = random.randint(0, 4)
        d = set_input(d, "in", i, v, random.randint(0, 2))
        ins = map_set(ins, show(i), v)
    }
    for s in range(0, steps) {
        // an edit: a value (often the same), a durability, or a removal
        let i = random.randint(0, n_in - 1)
        let r = random.randint(0, 9)
        if r == 0 => { d = remove_input(d, "in", i); ins = map_remove(ins, show(i)) }
        else => {
            let v = random.randint(0, 4)
            d = set_input(d, "in", i, v, random.randint(0, 2))
            ins = map_set(ins, show(i), v)
        }
        if r == 1 => { d = drop_unread_entries(d, random.randint(0, 3), random.randint(1, n_nodes)) }
        // saved and loaded: verified lazily against the same inputs
        if r == 2 => { d = unwrap(database_from_text(database_to_text(d, "p"), [NODE], "p")) }
        let want = oracle(prog, ins)
        // ask a random handful, then all at once
        for k in random.sample(range(0, n_nodes), min(3, n_nodes)) {
            let (v, d2) = get_query_value(d, NODE, k)
            assert_eq(v, want[k], `seed ${seed} step ${s} node ${k}`)
            d = d2
        }
        if s % 5 == 0 => {
            let (vs, d3) = get_query_values(d, map(range(0, n_nodes), (k) => (NODE, k)))
            assert_eq(vs, want, `seed ${seed} step ${s} all`)
            d = d3
        }
    }
    d
}

fn property(seed, n_in, n_nodes, steps) = run_property(seed, n_in, n_nodes, steps)

test "the incremental answer equals the oracle under random edits" {
    for seed in range(1, 21) {
        let d = property(seed, 6, 12, 40)
        assert_true(map_len(query_statistics(d)) >= 1)
    }
}

test "larger programs too" {
    for seed in [101, 202, 303] {
        let _d = property(seed, 20, 60, 30)
    }
}
