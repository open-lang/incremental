# incremental: the API

Everything `index.ol` shares, by concern. `database` is a database, `query` a
query, `context` what a query is given to read through. Functions that change
a database answer a new one; none changes `database` in place.

## The database and inputs

| | |
|---|---|
| `new_database()` | An empty database at revision 1. |
| `set_input(database, kind, name, value, durability = 0)` | Input `kind`/`name` set to `value` at durability `durability`. An equal value at the same durability is no change: `database` itself comes back. Copies the inputs table; set many with `set_inputs`. |
| `set_inputs(database, items)` | Several inputs, one revision: `items` a list of `(kind, name, value)` or `(kind, name, value, durability)`. |
| `remove_input(database, kind, name)` | The input gone; the answers that read it are dropped at once. |
| `peek_input(database, kind, name)` | An input's value as it stands, outside any query; nothing recorded. |
| `DURABILITY_LOW`, `DURABILITY_MEDIUM`, `DURABILITY_HIGH` | Durabilities, 0 to 2. |
| `input_key(kind, name)`, `query_key(query, arguments)` | The keys the database files them under (what `explain_query` and `query_dependencies` name). |

## Queries

| | |
|---|---|
| `define_query(name, compute, is_same = ())` | A query: `compute(context, arguments) → value`, pure, reading only through `context`. `is_same(old, new)` decides early cutoff (`==` without it). |
| `read_input(context, kind, name)` | Inside a query: an input's value (`()` when not set), the read recorded. |
| `ask_query(context, query, arguments)` | Inside a query: another query's value, the read recorded. `query` may be a name the database knows. |
| `get_query_value(database, query, arguments, cancel_token = ())` | `(value, database')`: reused when nothing it read changed, computed otherwise. Raises what the query raises, or `incremental: cancelled`. |
| `try_get_query_value(database, query, arguments, cancel_token = ())` | `get_query_value` as a `Result`. |
| `get_query_values(database, requests, cancel_token = ())` | `(values, database')` for `requests`, a list of `(query, arguments)`, in one computation. |
| `register_queries(database, queries)` | `queries` registered by name (what verification uses for answers loaded from a file). |

## Cancellation and tasks

| | |
|---|---|
| `new_cancel_token()` | A cancellation token (a channel: it crosses threads). |
| `cancel_computation(cancel_token)` | Cancelled, from any thread; idempotent. |
| `is_cancelled(cancel_token)` | Whether it was. |
| `is_cancellation_error(message)` | Whether an error message is a cancellation's. |
| `get_query_values_in_parallel(database, requests, cancel_token = ())` | `(values, database')`, one olang task a request, on snapshots of `database`; the answers merged by key, the newest of each kept. |

## The handle

| | |
|---|---|
| `new_handle(database = ())` | A cell holding a database (an empty one by default). Thread-confined. |
| `handle_get_query_value(handle, query, arguments, cancel_token = ())` | `get_query_value` through the handle. A query that raises leaves it as it was. |
| `handle_set_input(handle, kind, name, value, durability = 0)`, `handle_remove_input(handle, kind, name)` | Inputs through the handle. |
| `handle_database(handle)`, `handle_replace_database(handle, database)` | The database in it, or a new one put in. |

## Introspection

| | |
|---|---|
| `explain_query(database, query, arguments)` | `#{ key, query, args, known, ran, how, cutoff, cause, chain, at, changed, verified, dur }`. `how`: `new`, `recomputed`, `verified`, `durable`, `loaded`. `chain`: from the cause down to the input that changed, each step `#{ key, kind, … }`. |
| `query_dependencies(database, query, arguments)` | What the answer read, in order, each described. |
| `queries_reading_input(database, kind, name)` | The answers that read an input directly: `#{ query, args }`. |
| `query_statistics(database)` | Per query name: `#{ runs, hits, verifies, cutoffs, ms, verify_ms }`. |
| `reset_statistics(database)` | The counters cleared. |
| `memo_size(database)` | How many answers it holds. |

## Housekeeping and persistence

| | |
|---|---|
| `drop_unread_entries(database, keep_revisions = 100, most_entries = ())` | Answers unread for `keep_revisions` revisions dropped, then the least recently read past `most_entries`. |
| `fold_in_marks(database)` | Reuses recorded since the last write folded into the answers' table (what saving does; answers the same either way). |
| `save_database(database, path, version = "")` | Written beside `path`, then moved into place: `Ok(())` or `Err`. |
| `database_to_text(database, version = "")` | The file's text. |
| `load_database(path, queries, version = "")` | The database a file holds, `database.origin` saying how (`#{ warm, why, entries }`); anything wrong is a cold start. |
| `database_from_text(text, queries, version = "")` | `Ok(database)` or `Err(why)`. |
| `FILE_FORMAT`, `FILE_FORMAT_VERSION` | The file's format and its version (4). |

## What is guaranteed

- **The answers.** For any program of pure queries and any sequence of
  edits, an answer equals a from-scratch computation (tests/property_test.ol,
  tests/fuzz_test.ol).
- **Failure leaves nothing behind.** A query that raises, a cancellation
  or a cycle leaves the database as it was.
- **Files.** A file damaged anywhere, in its header or its payload, is
  refused: a SHA-256 covers both.

## What is not settled

The API is at 0.x: names and shapes may change before 1.0.
The internal layouts (`database.memo`'s tuples, `database.marks`) are not part of it.
