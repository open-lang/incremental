# incremental

Incremental computation for [olang](https://github.com/open-lang/olang). You
write computations as plain functions of inputs. The library records what
each one read, and after an input changes it runs again only what that
change reaches.

```olang
use incremental { new_database, set_input, define_query, read_input, ask_query, get_query_value, explain_query }

let LINES = define_query("lines", (context, path) => map(str.split(read_input(context, "file", path) ?? "", "\n"), str.trim))
let COUNT = define_query("count", (context, path) => len(ask_query(context, LINES, path)))

let first_database = set_input(new_database(), "file", "a.txt", "one\ntwo")
let (count, counted) = get_query_value(first_database, COUNT, "a.txt")       // 2: both queries run

let edited = set_input(counted, "file", "a.txt", "one\ntwo  ")
let (same_count, recounted) = get_query_value(edited, COUNT, "a.txt")        // 2: only LINES runs

println(explain_query(recounted, LINES, "a.txt").how)    // recomputed
println(explain_query(recounted, COUNT, "a.txt").how)    // verified
```

## Install

```bash
otc add open-lang/incremental
```

It needs olang 1.2.2 or newer.

## How it works

- **The database is a value.** Every call that changes it answers a new
  one, so you can compare snapshots or hand one to another task.
- **Inputs** come from outside. Setting an input to an equal value is no
  change. Use `set_inputs` for more than a few: `set_input` copies the
  inputs table each time.
- **Queries** read inputs with `read_input` and other queries with
  `ask_query`. They must be pure: the library can't see a file or a clock
  that a query reads directly.
- **Early cutoff.** A query that runs again and gives an equal answer
  counts as unchanged, so what read it does not run.
- **Durability.** Marking inputs that rarely change as
  `DURABILITY_HIGH` lets a change to the others skip checking them.

It can also cancel a computation, run queries in parallel tasks, save the
answers to a file and load them, and say why a query ran. A handle
(`new_handle`) holds the database for code that can't pass it along.

[API.md](API.md) lists every function.

## Status

Version 0.2. The API can change before 1.0.

## Development

```bash
olang check .
olang test tests/*_test.ol
olang tools/bench.ol
```

## License

MIT. See [LICENSE](LICENSE).
