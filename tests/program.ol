//! Random programs of queries for the property and fuzz tests: a node
//! reads inputs and asks earlier nodes; an input decides which, so a
//! node's dependencies change from one run to the next. The oracle
//! computes every node from scratch.
use index { define_query, read_input, ask_query }

// A node's value from its spec, reading through `rd(i)` and `sk(j)`:
// the branch input decides which reads and asks count (dependencies that
// change from one run to the next).
share fn node_value(spec, rd, sk) = {
    let b = rd(spec.branch) ?? 0
    let reads = if b % 2 == 0 => spec.reads else => spec.alt
    let a = fold(reads, 0, (acc, i) => acc + (rd(i) ?? 1))
    let c = fold(spec.asks, 0, (acc, j) => acc + sk(j))
    (a + c) % spec.mod
}

share fn random_program(n_in, n_nodes) = map(range(0, n_nodes), (j) => {
    branch: random.randint(0, n_in - 1),
    reads: random.sample(range(0, n_in), random.randint(0, min(3, n_in))),
    alt: random.sample(range(0, n_in), random.randint(0, min(3, n_in))),
    asks: if j == 0 => [] else => random.sample(range(0, j), random.randint(0, min(3, j))),
    mod: random.randint(2, 7)
})

// The oracle: every node computed from scratch over the inputs.
share fn oracle(prog, ins) = fold(range(0, len(prog)), [], (done, j) => done + [node_value(prog[j], (i) => map_get(ins, show(i)), (k) => done[k])])

// The program as one query, `node`, its asks by name.
share fn node_query(prog) = define_query("node", (cx, j) => node_value(prog[j], (i) => read_input(cx, "in", i), (k) => ask_query(cx, "node", k)))
