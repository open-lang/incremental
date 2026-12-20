//! The engine: the database as a value, inputs, queries, dependency
//! recording, red-green verification, early cutoff, durability, stats,
//! `explain_query`, dropping unread entries and cancellation.
//!
//! A database is a record:
//!
//! - `revision`: the current revision (each change to an input moves it);
//! - `last_changed`: for each durability, the last revision an input of
//!   that durability or higher changed (`last_changed[durability]`);
//! - `inputs`: stored key → an input row, a tuple whose fields are the
//!   `INPUT_…` indexes below (the row keeps its own key so every
//!   dependency on it shares the one string);
//! - `memo`: stored key → an entry, a tuple whose fields are the
//!   `ENTRY_…` indexes below. Its `ENTRY_REVISIONS` packs the revision
//!   its value changed and the one it was verified at; its `ENTRY_META`
//!   packs its durability, how it was last made, its cutoff and the index
//!   of the dependency that caused it (`pack_meta`); its dependencies are
//!   one key, or a list of them, in the order read;
//! - `marks`: stored key → verifications since the entry was written
//!   (`pack_mark`), so a reuse costs a write to a small table and no copy
//!   of the memo table (a nested map is copied on write); folded
//!   into `memo` when a computation writes it anyway, or when it grows;
//! - `queries`: name → query (the functions, for verifying a dependency
//!   by its name);
//! - `stats`: name → `#{ runs, hits, verifies, cutoffs, ms, verify_ms }`
//!   (a map, as 0.1 kept it: code reads it; the quick path's counters
//!   wait beside the marks until they are folded in, so read it through
//!   `query_statistics`).
//!
//! `get_query_value` first tries to answer without setting anything up
//! (the entry current, durable, or its dependencies plainly unchanged);
//! otherwise the tables it writes live in cells (thread-confined, updated
//! in place), and the new database is put together when it ends: a
//! computation that raises or is cancelled leaves nothing behind.

/// Durability: an input that changes all the time (an open buffer).
share let DURABILITY_LOW = 0
/// Durability: an input that changes now and then (a project's files).
share let DURABILITY_MEDIUM = 1
/// Durability: an input that almost never changes (the standard library, a lock).
share let DURABILITY_HIGH = 2

// What the engine raises.
let CANCELLED_MESSAGE = "incremental: cancelled"
let UNKNOWN_QUERY_MESSAGE = "incremental: no query named "
let CYCLE_MESSAGE = "incremental: a cycle through "

// An input row's fields: `(value, changed, durability, kind, name, key)`.
let INPUT_VALUE = 0
let INPUT_CHANGED = 1
let INPUT_DURABILITY = 2
let INPUT_KIND = 3
let INPUT_NAME = 4
let INPUT_KEY = 5

// A memo entry's fields:
// `(value, revisions, meta, dependencies, query name, arguments, key)`.
share let ENTRY_VALUE = 0
share let ENTRY_REVISIONS = 1
let ENTRY_META = 2
share let ENTRY_DEPENDENCIES = 3
share let ENTRY_QUERY_NAME = 4
share let ENTRY_ARGUMENTS = 5
let ENTRY_KEY = 6

/// An entry's revisions are `changed × REVISION_SPAN + verified`
/// (revisions stay below 2³¹).
share let REVISION_SPAN = 2147483648

// An entry's meta is
// `durability + how × HOW_UNIT + cutoff × CUTOFF_UNIT + cause × CAUSE_UNIT`.
// A mark is `revision × MARK_REVISION_UNIT + how × HOW_UNIT + durability`.
let DURABILITY_SPAN = 4
let HOW_UNIT = 4
let HOW_SPAN_IN_META = 8
let HOW_SPAN_IN_MARK = 16
let CUTOFF_UNIT = 32
let CAUSE_UNIT = 64
let MARK_REVISION_UNIT = 64

// How an entry was last made or reused, as its meta keeps it, and the
// words `explain_query` answers for each.
let MADE_NEW = 0
let MADE_RECOMPUTED = 1
let MADE_VERIFIED = 2
let MADE_DURABLE = 3
let HOW_NAMES = ["new", "recomputed", "verified", "durable", "loaded"]
let HOW_LOADED = "loaded"
let HOWS_THAT_RAN = ["new", "recomputed"]

// The stats' fields, and a query's row before anything is counted.
let RUNS = "runs"
let HITS = "hits"
let VERIFIES = "verifies"
let CUTOFFS = "cutoffs"
let MS = "ms"
let VERIFY_MS = "verify_ms"
share let EMPTY_STATISTICS_ROW = { runs: 0, hits: 0, verifies: 0, cutoffs: 0, ms: 0.0, verify_ms: 0.0 }

// A stored key starts with what it is a key of; a String name or argument
// is kept as it is after `STRING_KEY_MARK`, any other value shown after
// `SHOWN_KEY_MARK`. The quick path's hit counters sit among the marks
// under `COUNTER_PREFIX` + the query's name.
let INPUT_PREFIX = "i"
let QUERY_PREFIX = "q"
let COUNTER_PREFIX = "#"
let STRING_KEY_MARK = "\ts"
let SHOWN_KEY_MARK = "\t"

// Marks are folded into the memo table once there are more than
// MARKS_ALLOWED of them plus one for every MEMO_ENTRIES_PER_MARK entries.
let MARKS_ALLOWED = 32
let MEMO_ENTRIES_PER_MARK = 8

// `explain_query` follows a cause no further than this many steps.
let LONGEST_CAUSE_CHAIN = 256

// A fetch answers `(value, changed, durability, key)`: `key` is the
// entry's own key string, for the dependency recorded.
let ANSWER_VALUE = 0
let ANSWER_CHANGED = 1
let ANSWER_DURABILITY = 2
let ANSWER_KEY = 3

/// An empty database at revision 1. Built on each call, never kept as a
/// top-level value: databases made from one shared record would share
/// its tables, and a table that is shared is copied on its first write
/// (measured: a verified hit a third slower, a memo entry 200 bytes more).
share fn new_database() = { revision: 1, last_changed: [1, 1, 1], inputs: #{}, memo: #{}, marks: #{}, queries: #{}, stats: #{} }

/// A query: a name and a pure function `(context, arguments) → value`
/// that reads only through `context` (`read_input`, `ask_query`).
/// `is_same(old, new)`, when given, says whether a recomputed value counts
/// as unchanged (`==` otherwise). A query is keyed by its name and its
/// arguments, so a name is one function.
share fn define_query(name, compute, is_same = ()) = { name: name, "fn": compute, eq: is_same }

/// An input's key, as the database keeps it.
share fn input_key(kind, name) = if typeof(name) == "String" => INPUT_PREFIX + kind + STRING_KEY_MARK + name
                                 else => INPUT_PREFIX + kind + SHOWN_KEY_MARK + show(name)

/// A query's key for `arguments`, as the database keeps it.
share fn query_key(query, arguments) = query_key_for_name(query.name, arguments)

/// The key of the query named `name` for `arguments`.
share fn query_key_for_name(name, arguments) = if typeof(arguments) == "String" => QUERY_PREFIX + name + STRING_KEY_MARK + arguments
                                               else => QUERY_PREFIX + name + SHOWN_KEY_MARK + show(arguments)

fn is_input_key(stored_key) = str.starts_with(stored_key, INPUT_PREFIX)

fn is_counter_key(stored_key) = str.starts_with(stored_key, COUNTER_PREFIX)

// ── an entry's fields ────────────────────────────────────────────────

fn pack_meta(durability, how, cutoff, cause_index) = durability + how * HOW_UNIT + (if cutoff => CUTOFF_UNIT else => 0) + cause_index * CAUSE_UNIT

fn pack_mark(revision, durability, how) = revision * MARK_REVISION_UNIT + how * HOW_UNIT + durability

fn changed_revision(entry) = entry[ENTRY_REVISIONS] / REVISION_SPAN

fn was_cut_off(entry) = (entry[ENTRY_META] / CUTOFF_UNIT) % 2 == 1

// An entry's dependencies as a list (one alone is kept as its key).
fn dependency_list(dependencies) = if typeof(dependencies) == "String" => [dependencies] else => dependencies

/// Whether `dependencies` (one key, or a list of them) names `stored_key`.
share fn has_dependency(dependencies, stored_key) = if typeof(dependencies) == "String" => dependencies == stored_key
                                                    else => contains(dependencies, stored_key)

// The revision `entry` was verified at, its mark (or `()`) counted.
fn verified_revision(entry, mark) = {
    let verified = entry[ENTRY_REVISIONS] % REVISION_SPAN
    if mark == () => verified else => max(verified, mark / MARK_REVISION_UNIT)
}

// Whether the mark is newer than what the entry says.
fn mark_is_newer(entry, mark) = mark != () && mark / MARK_REVISION_UNIT > entry[ENTRY_REVISIONS] % REVISION_SPAN

// The entry's durability, its mark counted.
fn entry_durability(entry, mark) = if mark_is_newer(entry, mark) => mark % DURABILITY_SPAN else => entry[ENTRY_META] % DURABILITY_SPAN

// `entry` with its mark folded in (verified, durability, how; no cause).
fn entry_with_mark(entry, mark) = {
    if !mark_is_newer(entry, mark) => return entry
    let revisions = changed_revision(entry) * REVISION_SPAN + mark / MARK_REVISION_UNIT
    let meta = pack_meta(mark % DURABILITY_SPAN, (mark / HOW_UNIT) % HOW_SPAN_IN_MARK, false, 0)
    (entry[ENTRY_VALUE], revisions, meta, entry[ENTRY_DEPENDENCIES], entry[ENTRY_QUERY_NAME], entry[ENTRY_ARGUMENTS], entry[ENTRY_KEY])
}

// The memo table with every mark folded in.
fn memo_with_marks(memo, marks) = fold(entries(marks), memo, (table, key_and_mark) => {
    let (stored_key, mark) = key_and_mark
    let entry = map_get(table, stored_key)
    if entry == () => table else => map_set(table, stored_key, entry_with_mark(entry, mark))
})

fn marks_need_folding(marks, memo) = map_len(marks) > MARKS_ALLOWED + map_len(memo) / MEMO_ENTRIES_PER_MARK

// ── stats ────────────────────────────────────────────────────────────

// `stats` with `amount` added to `field` of the query named `name`.
fn add_to_statistic(stats, name, field, amount) = {
    let row = map_get(stats, name) ?? EMPTY_STATISTICS_ROW
    map_set(stats, name, map_set(row, field, map_get(row, field) + amount))
}

// ── inputs ───────────────────────────────────────────────────────────

// `last_changed` after an input of `durability` changed at `revision`:
// that durability's slot and every lower one move.
fn last_changed_after(last_changed, durability, revision) = [
    if DURABILITY_LOW <= durability => revision else => last_changed[DURABILITY_LOW],
    if DURABILITY_MEDIUM <= durability => revision else => last_changed[DURABILITY_MEDIUM],
    if DURABILITY_HIGH <= durability => revision else => last_changed[DURABILITY_HIGH]
]

/// `database` with input `kind`/`name` set to `value` at `durability`
/// (`DURABILITY_LOW` by default, written as 0: the constant as a default
/// measured about 5% slower on this path, which sits at its budget).
/// Setting a value equal to the current one, at the same durability, is
/// no change: the same database comes back.
share fn set_input(database, kind, name, value, durability = 0) = {
    let stored_key = input_key(kind, name)
    let old = map_get(database.inputs, stored_key)
    let same_value = old != () && old[INPUT_VALUE] == value
    if same_value && old[INPUT_DURABILITY] == durability => return database
    let revision = database.revision + 1
    let highest = if old == () => durability else => max(durability, old[INPUT_DURABILITY])
    let row = if old == () => (value, revision, durability, kind, name, stored_key)
              else => (value, if same_value => old[INPUT_CHANGED] else => revision, durability, kind, name, old[INPUT_KEY])
    database
        |> map_set("revision", revision)
        |> map_set("last_changed", last_changed_after(database.last_changed, highest, revision))
        |> map_set("inputs", map_set(database.inputs, stored_key, row))
}

/// `database` with several inputs set: `items` a list of
/// `(kind, name, value)` or `(kind, name, value, durability)`. One
/// revision for them all, and the inputs table copied once (a
/// nested map is copied on each write), so a batch is the way to set many.
share fn set_inputs(database, items) = {
    let revision = database.revision + 1
    let mut inputs = database.inputs
    let mut highest = -1
    for item in items {
        let kind = item[0]
        let name = item[1]
        let value = item[2]
        let durability = if len(item) > 3 => item[3] else => DURABILITY_LOW
        let stored_key = input_key(kind, name)
        let old = map_get(inputs, stored_key)
        if old == () => {
            highest = max(highest, durability)
            inputs = map_set(inputs, stored_key, (value, revision, durability, kind, name, stored_key))
        } else => {
            let same_value = old[INPUT_VALUE] == value
            if !(same_value && old[INPUT_DURABILITY] == durability) => {
                highest = max(highest, max(durability, old[INPUT_DURABILITY]))
                inputs = map_set(inputs, stored_key, (value, if same_value => old[INPUT_CHANGED] else => revision, durability, kind, name, old[INPUT_KEY]))
            }
        }
    }
    if highest < 0 => return database
    database
        |> map_set("revision", revision)
        |> map_set("last_changed", last_changed_after(database.last_changed, highest, revision))
        |> map_set("inputs", inputs)
}

/// `database` without input `kind`/`name`: the input is gone, and every
/// memo entry that read it is dropped at once (those above them
/// recompute).
share fn remove_input(database, kind, name) = {
    let stored_key = input_key(kind, name)
    let old = map_get(database.inputs, stored_key)
    if old == () => return database
    let revision = database.revision + 1
    let memo = fold(entries(database.memo), #{}, (kept, key_and_entry) =>
        if has_dependency(key_and_entry[1][ENTRY_DEPENDENCIES], stored_key) => kept
        else => map_set(kept, key_and_entry[0], key_and_entry[1]))
    database
        |> map_set("revision", revision)
        |> map_set("last_changed", last_changed_after(database.last_changed, old[INPUT_DURABILITY], revision))
        |> map_set("inputs", map_remove(database.inputs, stored_key))
        |> map_set("memo", memo)
}

/// An input's value as it stands, outside any query (`()` when not set).
/// Nothing is recorded.
share fn peek_input(database, kind, name) = {
    let row = map_get(database.inputs, input_key(kind, name))
    if row == () => () else => row[INPUT_VALUE]
}

// ── cancellation ─────────────────────────────────────────────────────

/// A cancellation token: hand it to `get_query_value`, and
/// `cancel_computation` it from any thread to stop that computation at
/// its next read.
share fn new_cancel_token() = chan.new()

/// The token cancelled (idempotent).
share fn cancel_computation(cancel_token) = { let _closed = chan.close(cancel_token); () }

/// Whether the token was cancelled.
share fn is_cancelled(cancel_token) = cancel_token != () && chan.stat(cancel_token).closed

/// Whether an error message is a cancellation's.
share fn is_cancellation_error(message) = show(message) == CANCELLED_MESSAGE || str.ends_with(show(message), CANCELLED_MESSAGE)

fn raise_if_cancelled(computation) = {
    let cancel_token = computation.cancel_token
    if cancel_token != () => { if chan.stat(cancel_token).closed => raise(CANCELLED_MESSAGE) }
}

// ── the quick path ───────────────────────────────────────────────────
//
// A query asked outside any computation is often answered without one:
// its entry current, skipped by durability, or every dependency an input
// (or an entry already current) that did not change. Anything else (a
// dependency to verify in depth, a body to run) takes the full path.

// The least durability of `dependencies` if none changed after `after`
// and each is plainly settled, else -1.
fn least_durability_if_unchanged(database, dependencies, after) = {
    if typeof(dependencies) == "String" => return durability_if_unchanged(database, dependencies, after, DURABILITY_HIGH)
    let mut least = DURABILITY_HIGH
    for dependency_key in dependencies {
        least = durability_if_unchanged(database, dependency_key, after, least)
        if least < 0 => return -1
    }
    least
}

// The lesser of `least` and one dependency's durability, or -1 when the
// dependency changed after `after` or is not plainly settled.
fn durability_if_unchanged(database, dependency_key, after, least) = {
    if is_input_key(dependency_key) => {
        let row = map_get(database.inputs, dependency_key)
        if row == () => return min(least, DURABILITY_LOW)
        if row[INPUT_CHANGED] > after => -1 else => min(least, row[INPUT_DURABILITY])
    } else => {
        let entry = map_get(database.memo, dependency_key)
        if entry == () => return -1
        let mark = map_get(database.marks, dependency_key)
        let verified = verified_revision(entry, mark)
        let durability = entry_durability(entry, mark)
        let settled = verified == database.revision || database.last_changed[durability] <= verified
        if !settled || changed_revision(entry) > after => -1 else => min(least, durability)
    }
}

/// `(value, database')` without a computation, or `()` when one is
/// needed. Its counters go beside the marks (under `COUNTER_PREFIX`), so
/// an answer writes one small table and the database once.
share fn answer_without_computing(database, query, stored_key) = {
    let entry = map_get(database.memo, stored_key)
    if entry == () => return ()
    let marks = database.marks
    let mark = map_get(marks, stored_key)
    let entry_verified = entry[ENTRY_REVISIONS] % REVISION_SPAN
    let marked = mark != () && mark / MARK_REVISION_UNIT > entry_verified
    let verified = if marked => mark / MARK_REVISION_UNIT else => entry_verified
    let revision = database.revision
    let counter_key = COUNTER_PREFIX + entry[ENTRY_QUERY_NAME]
    let hits = map_get(marks, counter_key) ?? 0
    if verified == revision => return (entry[ENTRY_VALUE], map_set(database, "marks", map_set(marks, counter_key, hits + 1)))
    let durability = if marked => mark % DURABILITY_SPAN else => entry[ENTRY_META] % DURABILITY_SPAN
    if database.last_changed[durability] <= verified => {
        let durable_mark = revision * MARK_REVISION_UNIT + MADE_DURABLE * HOW_UNIT + durability
        return (entry[ENTRY_VALUE], database_with_quick_mark(database, marks, stored_key, durable_mark, counter_key, hits, false))
    }
    let dependencies = entry[ENTRY_DEPENDENCIES]
    // one input read (the commonest shape) checked in place
    let only_input = if typeof(dependencies) == "String" => map_get(database.inputs, dependencies) else => ()
    let least = if only_input != () => (if only_input[INPUT_CHANGED] > verified => -1 else => only_input[INPUT_DURABILITY])
                else if typeof(dependencies) == "String" => durability_if_unchanged(database, dependencies, verified, DURABILITY_HIGH)
                else => least_durability_if_unchanged(database, dependencies, verified)
    if least < 0 => return ()
    let verified_mark = revision * MARK_REVISION_UNIT + MADE_VERIFIED * HOW_UNIT + least
    (entry[ENTRY_VALUE], database_with_quick_mark(database, marks, stored_key, verified_mark, counter_key, hits, true))
}

// The database with the quick path's mark and its counter written: a
// hit counts 1, a verification REVISION_SPAN more.
fn database_with_quick_mark(database, marks_before, stored_key, mark, counter_key, hits, verified) = {
    let counted = hits + (if verified => REVISION_SPAN + 1 else => 1)
    let marks = map_set(map_set(marks_before, stored_key, mark), counter_key, counted)
    if marks_need_folding(marks, database.memo) => database_with_marks_folded(database, marks) else => map_set(database, "marks", marks)
}

// The database with `marks` folded in: verifications into the memo
// table, the quick path's counters into the stats.
fn database_with_marks_folded(database, marks) = {
    let memo = memo_with_marks(database.memo, marks)
    let stats = statistics_with_counters(database.stats, marks)
    database |> map_set("memo", memo) |> map_set("marks", #{}) |> map_set("stats", stats)
}

// The stats with the counters kept beside the marks added (a counter is
// hits + verifies × REVISION_SPAN; a memo key starts with QUERY_PREFIX,
// so never with COUNTER_PREFIX).
fn statistics_with_counters(stats, marks) = fold(entries(marks), stats, (counted, key_and_count) => {
    let (stored_key, count) = key_and_count
    if is_counter_key(stored_key) => {
        let name = str.substring(stored_key, 1, str.length(stored_key))
        add_to_statistic(add_to_statistic(counted, name, HITS, count % REVISION_SPAN), name, VERIFIES, count / REVISION_SPAN)
    } else => counted
})

// ── a computation's state ────────────────────────────────────────────
//
// A computation (the `context` a query is given) holds the database's
// read-only parts and cells for what it writes: the memo table, the
// marks, the stats, the registry, the frames of the queries running and
// the keys active.

fn begin_computation(database, cancel_token) = {
    revision: database.revision, last_changed: database.last_changed, inputs: database.inputs, cancel_token: cancel_token,
    memo: cell.new(database.memo), marks: cell.new(database.marks), stats: cell.new(database.stats), queries: cell.new(database.queries),
    // the running query's frame (`in_query` false at the top level): its
    // dependencies, those seen, its durability, each a cell of its own so
    // a read extends it in place; the frames it suspended
    in_query: cell.new(false), dependencies: cell.new([]), seen: cell.new(#{}), durability: cell.new(DURABILITY_HIGH),
    suspended: cell.new([]), active: cell.new(#{}), wrote_memo: cell.new(false)
}

fn finish_computation(database, computation) = {
    let memo = cell.take(computation.memo)
    let marks = cell.take(computation.marks)
    let stats = cell.take(computation.stats)
    // the memo table was copied for this computation's writes: the marks
    // fold in at no extra copy
    let fold_now = cell.get(computation.wrote_memo) || marks_need_folding(marks, memo)
    database
        |> map_set("memo", if fold_now => memo_with_marks(memo, marks) else => memo)
        |> map_set("marks", if fold_now => #{} else => marks)
        |> map_set("stats", if fold_now => statistics_with_counters(stats, marks) else => stats)
        |> map_set("queries", cell.take(computation.queries))
}

// A dependency recorded in the running frame (none at the top level).
fn record_dependency(computation, stored_key, durability) = {
    if !cell.get(computation.in_query) => return ()
    let seen = cell.take(computation.seen)
    if map_get(seen, stored_key) == () => {
        cell.set(computation.seen, map_set(seen, stored_key, true))
        cell.set(computation.dependencies, cell.take(computation.dependencies) + [stored_key])
        if durability < cell.get(computation.durability) => cell.set(computation.durability, durability)
    } else => { cell.set(computation.seen, seen) }
}

fn count_statistic(computation, name, field, amount) = cell.set(computation.stats, add_to_statistic(cell.take(computation.stats), name, field, amount))

fn store_entry(computation, stored_key, entry) = {
    cell.set(computation.memo, map_set(cell.take(computation.memo), stored_key, entry))
    cell.set(computation.wrote_memo, true)
}

fn store_mark(computation, stored_key, mark) = cell.set(computation.marks, map_set(cell.take(computation.marks), stored_key, mark))

/// Inside a query: input `kind`/`name`'s value (`()` when not set), its
/// read recorded. A missing input counts as low durability (it may be set
/// at any time).
share fn read_input(context, kind, name) = {
    let cancel_token = context.cancel_token
    if cancel_token != () => { if chan.stat(cancel_token).closed => raise(CANCELLED_MESSAGE) }
    // `input_key`, written out: this is the engine's commonest call
    let stored_key = if typeof(name) == "String" => INPUT_PREFIX + kind + STRING_KEY_MARK + name else => INPUT_PREFIX + kind + SHOWN_KEY_MARK + show(name)
    let row = map_get(context.inputs, stored_key)
    if row == () => {
        record_dependency(context, stored_key, DURABILITY_LOW)
        ()
    } else => {
        record_dependency(context, row[INPUT_KEY], row[INPUT_DURABILITY])
        row[INPUT_VALUE]
    }
}

/// Inside a query: query `query_or_name`'s value for `arguments`, its
/// read recorded. A query's name (one the database knows) stands for it,
/// so a query can ask itself, or one defined after it.
share fn ask_query(context, query_or_name, arguments) = {
    raise_if_cancelled(context)
    let query = if typeof(query_or_name) == "String" => (map_get(cell.get(context.queries), query_or_name) ?? raise(UNKNOWN_QUERY_MESSAGE + query_or_name))
                else => query_or_name
    register_query(context, query)
    let answer = fetch_entry(context, query, arguments, query_key_for_name(query.name, arguments))
    record_dependency(context, answer[ANSWER_KEY], answer[ANSWER_DURABILITY])
    answer[ANSWER_VALUE]
}

fn register_query(computation, query) = {
    let queries = cell.take(computation.queries)
    if map_get(queries, query.name) == () => cell.set(computation.queries, map_set(queries, query.name, query))
    else => cell.set(computation.queries, queries)
}

fn answer_from(entry, durability) = (entry[ENTRY_VALUE], changed_revision(entry), durability, entry[ENTRY_KEY])

// The entry for `stored_key`, up to date: reused when nothing it read
// changed, computed again otherwise.
fn fetch_entry(computation, query, arguments, stored_key) = {
    if map_get(cell.get(computation.active), stored_key) != () => raise(CYCLE_MESSAGE + stored_key)
    let entry = map_get(cell.get(computation.memo), stored_key)
    if entry == () => return run_query(computation, query, arguments, stored_key, (), -1)
    let mark = map_get(cell.get(computation.marks), stored_key)
    let verified = verified_revision(entry, mark)
    let durability = entry_durability(entry, mark)
    let name = entry[ENTRY_QUERY_NAME]
    if verified == computation.revision => {
        count_statistic(computation, name, HITS, 1)
        return answer_from(entry, durability)
    }
    if computation.last_changed[durability] <= verified => {
        count_statistic(computation, name, HITS, 1)
        store_mark(computation, stored_key, pack_mark(computation.revision, durability, MADE_DURABLE))
        return answer_from(entry, durability)
    }
    let started = time.monotonic()
    let dependencies = dependency_list(entry[ENTRY_DEPENDENCIES])
    let cause_index = first_changed_dependency(computation, dependencies, verified)
    count_statistic(computation, name, VERIFY_MS, time.monotonic() - started)
    if cause_index >= 0 => return run_query(computation, query, arguments, stored_key, entry, cause_index)
    count_statistic(computation, name, HITS, 1)
    count_statistic(computation, name, VERIFIES, 1)
    // its durability as its dependencies' stand now (one of them may have
    // come to read a less durable input, its answer the same)
    let durability_now = least_durability_now(computation, dependencies)
    store_mark(computation, stored_key, pack_mark(computation.revision, durability_now, MADE_VERIFIED))
    answer_from(entry, durability_now)
}

// The least durability among `dependencies` as the database has them now.
fn least_durability_now(computation, dependencies) = {
    let memo = cell.get(computation.memo)
    let marks = cell.get(computation.marks)
    fold(dependencies, DURABILITY_HIGH, (least, dependency_key) => {
        if is_input_key(dependency_key) => {
            let row = map_get(computation.inputs, dependency_key)
            min(least, if row == () => DURABILITY_LOW else => row[INPUT_DURABILITY])
        } else => {
            let entry = map_get(memo, dependency_key)
            min(least, if entry == () => DURABILITY_LOW else => entry_durability(entry, map_get(marks, dependency_key)))
        }
    })
}

// The index of the first dependency that changed after `after` (each
// query among them brought up to date first), or -1. A dependency the
// database no longer knows counts as changed.
fn first_changed_dependency(computation, dependencies, after) = {
    let mut index = 0
    for dependency_key in dependencies {
        raise_if_cancelled(computation)
        if is_input_key(dependency_key) => {
            let row = map_get(computation.inputs, dependency_key)
            let changed = if row == () => 0 else => row[INPUT_CHANGED]
            if changed > after => return index
        } else => {
            let entry = map_get(cell.get(computation.memo), dependency_key)
            let query = if entry == () => () else => map_get(cell.get(computation.queries), entry[ENTRY_QUERY_NAME])
            if query == () => return index
            let answer = fetch_entry(computation, query, entry[ENTRY_ARGUMENTS], dependency_key)
            if answer[ANSWER_CHANGED] > after => return index
        }
        index = index + 1
    }
    -1
}

// `query` run for `arguments`: a frame of its own records what it reads,
// and an equal answer keeps the old one (early cutoff). `cause_index`:
// the index of the dependency that changed (-1: none, a first run).
fn run_query(computation, query, arguments, stored_key, old, cause_index) = {
    raise_if_cancelled(computation)
    let parent_frame = (cell.get(computation.in_query), cell.take(computation.dependencies), cell.take(computation.seen), cell.get(computation.durability))
    cell.set(computation.suspended, cell.take(computation.suspended) + [parent_frame])
    cell.set(computation.in_query, true)
    cell.set(computation.dependencies, [])
    cell.set(computation.seen, #{})
    cell.set(computation.durability, DURABILITY_HIGH)
    cell.set(computation.active, map_set(cell.take(computation.active), stored_key, true))
    let compute = query.fn
    let started = time.monotonic()
    let outcome = attempt(() => compute(computation, arguments))
    let ms = time.monotonic() - started
    let dependencies = cell.take(computation.dependencies)
    let durability = cell.get(computation.durability)
    let suspended = cell.take(computation.suspended)
    let (parent_in_query, parent_dependencies, parent_seen, parent_durability) = last(suspended)
    cell.set(computation.in_query, parent_in_query)
    cell.set(computation.dependencies, parent_dependencies)
    cell.set(computation.seen, parent_seen)
    cell.set(computation.durability, parent_durability)
    cell.set(computation.suspended, take(suspended, len(suspended) - 1))
    cell.set(computation.active, map_remove(cell.take(computation.active), stored_key))
    let value = match outcome { Ok(computed) => computed, Err(error) => raise(error) }
    let is_same = query.eq
    let same = old != () && (if is_same == () => old[ENTRY_VALUE] == value else => is_same(old[ENTRY_VALUE], value) == true)
    // the cause as the old entry read it, its index in the old dependencies
    let cause_key = if cause_index < 0 || old == () => () else => dependency_list(old[ENTRY_DEPENDENCIES])[cause_index]
    let cause_position = if cause_key == () => 0 else => {
        let found = col.index_of(dependencies, cause_key)
        if found == () => 0 else => found + 1
    }
    let changed = if same => changed_revision(old) else => computation.revision
    let how = if old == () => MADE_NEW else => MADE_RECOMPUTED
    let entry = (
        if same => old[ENTRY_VALUE] else => value,
        changed * REVISION_SPAN + computation.revision,
        pack_meta(durability, how, same, cause_position),
        if len(dependencies) == 1 => dependencies[0] else => dependencies,
        query.name,
        arguments,
        if old == () => stored_key else => old[ENTRY_KEY]
    )
    store_entry(computation, stored_key, entry)
    let marks = cell.take(computation.marks)
    cell.set(computation.marks, if map_get(marks, stored_key) == () => marks else => map_remove(marks, stored_key))
    count_statistic(computation, query.name, RUNS, 1)
    count_statistic(computation, query.name, MS, ms)
    if same => count_statistic(computation, query.name, CUTOFFS, 1)
    answer_from(entry, durability)
}

/// Query `query`'s value for `arguments` and the database after:
/// `(value, database')`. Reused when nothing it read changed (no code
/// runs), computed again otherwise. `cancel_token` (from
/// `new_cancel_token`) cancels it from another thread: a cancelled
/// `get_query_value` raises `incremental: cancelled` and leaves
/// `database` as it was.
share fn get_query_value(database, query, arguments, cancel_token = ()) = {
    if cancel_token != () => { if chan.stat(cancel_token).closed => raise(CANCELLED_MESSAGE) }
    let stored_key = query_key_for_name(query.name, arguments)
    let quick = answer_without_computing(database, query, stored_key)
    if quick != () => return quick
    let computation = begin_computation(database, cancel_token)
    register_query(computation, query)
    let answer = fetch_entry(computation, query, arguments, stored_key)
    (answer[ANSWER_VALUE], finish_computation(database, computation))
}

/// `get_query_value` as a Result: `Ok((value, database'))`, or
/// `Err(message)` when the query raised or was cancelled
/// (`is_cancellation_error` tells which).
share fn try_get_query_value(database, query, arguments, cancel_token = ()) = attempt(() => get_query_value(database, query, arguments, cancel_token))

/// Several queries in one computation: `requests` a list of
/// `(query, arguments)`, answered `(values, database')`.
share fn get_query_values(database, requests, cancel_token = ()) = {
    let computation = begin_computation(database, cancel_token)
    let values = map(requests, (request) => {
        let (query, arguments) = request
        register_query(computation, query)
        fetch_entry(computation, query, arguments, query_key_for_name(query.name, arguments))[ANSWER_VALUE]
    })
    (values, finish_computation(database, computation))
}

/// `database` knowing `queries` by name, with those `get_query_value`,
/// `ask_query` or `load_database` saw. Register a query before entries
/// loaded from a file that name it are verified.
share fn register_queries(database, queries) = map_set(database, "queries", fold(queries, database.queries, (known, query) => map_set(known, query.name, query)))

// ── introspection ────────────────────────────────────────────────────

// `stored_key`'s entry as it reads now: its mark folded in.
fn current_entry(database, stored_key) = {
    let entry = map_get(database.memo, stored_key)
    if entry == () => () else => entry_with_mark(entry, map_get(database.marks, stored_key))
}

// What `explain_query` and `query_dependencies` say of one key.
fn describe_key(database, stored_key) = {
    if is_input_key(stored_key) => {
        let row = map_get(database.inputs, stored_key)
        if row == () => { key: stored_key, kind: "input", gone: true }
        else => { key: stored_key, kind: "input", input: row[INPUT_KIND], name: row[INPUT_NAME], changed: row[INPUT_CHANGED], dur: row[INPUT_DURABILITY] }
    } else => {
        let entry = current_entry(database, stored_key)
        if entry == () => { key: stored_key, kind: "query", gone: true }
        else => { key: stored_key, kind: "query", query: entry[ENTRY_QUERY_NAME], args: entry[ENTRY_ARGUMENTS], how: how_made(entry), cutoff: was_cut_off(entry), changed: changed_revision(entry) }
    }
}

// How `entry` was last made or reused: a row loaded from a file and not
// asked since is a list (lib/persist.ol), the engine's own a tuple.
fn how_made(entry) = if typeof(entry) == "List" => HOW_LOADED else => HOW_NAMES[(entry[ENTRY_META] / HOW_UNIT) % HOW_SPAN_IN_META]

// The key of the dependency that caused `entry` to be computed again, or `()`.
fn cause_of(entry) = {
    let cause_position = entry[ENTRY_META] / CAUSE_UNIT
    if cause_position == 0 => return ()
    let dependencies = dependency_list(entry[ENTRY_DEPENDENCIES])
    if cause_position - 1 < len(dependencies) => dependencies[cause_position - 1] else => ()
}

// The causes from `cause_key` down, a step each, to the input that changed.
fn cause_chain(database, cause_key) = {
    let mut chain = []
    let mut current = cause_key
    let mut steps = 0
    while current != () && steps < LONGEST_CAUSE_CHAIN {
        chain = chain + [describe_key(database, current)]
        current = if is_input_key(current) => () else => {
            let entry = current_entry(database, current)
            if entry == () => () else => cause_of(entry)
        }
        steps = steps + 1
    }
    chain
}

/// Why query `query` for `arguments` last ran or was reused, as a value:
/// `#{ key, query, args, known, ran, how, cutoff, cause, chain, at,
/// changed, verified, dur }`. `how` is `new` (first computed), `recomputed`
/// (a dependency changed: `cause`), `verified` (its dependencies were
/// checked, none changed), `durable` (skipped: no input of its
/// durability changed) or `loaded` (from a file, not asked since).
/// `chain` follows the cause down, a step each, to the input that
/// changed.
share fn explain_query(database, query, arguments) = {
    let stored_key = query_key(query, arguments)
    let entry = current_entry(database, stored_key)
    if entry == () => return { key: stored_key, query: query.name, args: arguments, known: false, ran: false, how: (), cutoff: false, cause: (), chain: [] }
    let how = how_made(entry)
    let cause_key = cause_of(entry)
    let verified = entry[ENTRY_REVISIONS] % REVISION_SPAN
    {
        key: stored_key, query: entry[ENTRY_QUERY_NAME], args: entry[ENTRY_ARGUMENTS], known: true,
        ran: contains(HOWS_THAT_RAN, how), how: how, cutoff: was_cut_off(entry),
        cause: cause_key, chain: cause_chain(database, cause_key),
        at: verified, changed: changed_revision(entry), verified: verified, dur: entry[ENTRY_META] % DURABILITY_SPAN
    }
}

/// What query `query` for `arguments` read when it last ran, in order:
/// each described (`kind` input or query).
share fn query_dependencies(database, query, arguments) = {
    let entry = map_get(database.memo, query_key(query, arguments))
    if entry == () => [] else => map(dependency_list(entry[ENTRY_DEPENDENCIES]), (stored_key) => describe_key(database, stored_key))
}

/// The memo entries that read input `kind`/`name` directly: `#{ query, args }` each.
share fn queries_reading_input(database, kind, name) = {
    let stored_key = input_key(kind, name)
    fold(map_values(database.memo), [], (readers, entry) =>
        if has_dependency(entry[ENTRY_DEPENDENCIES], stored_key) => readers + [{ query: entry[ENTRY_QUERY_NAME], args: entry[ENTRY_ARGUMENTS] }]
        else => readers)
}

/// Per query name: `#{ runs, hits, verifies, cutoffs, ms, verify_ms }`
/// (times in milliseconds, a run's including the queries it asked; a
/// verify's timed only when it took the full path).
share fn query_statistics(database) = statistics_with_counters(database.stats, database.marks)

/// The counters cleared (between measurements).
share fn reset_statistics(database) = database |> map_set("stats", #{}) |> map_set("marks", marks_without_counters(database.marks))

fn marks_without_counters(marks) = fold(entries(marks), #{}, (kept, key_and_mark) =>
    if is_counter_key(key_and_mark[0]) => kept else => map_set(kept, key_and_mark[0], key_and_mark[1]))

/// How many memo entries `database` holds.
share fn memo_size(database) = map_len(database.memo)

/// The memo table with every verification folded in (what
/// `save_database` writes; `database` answers the same either way).
share fn fold_in_marks(database) = if map_len(database.marks) == 0 => database else => database_with_marks_folded(database, database.marks)

// ── dropping unread entries ──────────────────────────────────────────

/// `database` with the memo entries unread for `keep_revisions` dropped,
/// and then, past `most_entries` entries, the least recently read (`()`:
/// no limit). What depended on a dropped entry recomputes when asked.
share fn drop_unread_entries(database, keep_revisions = 100, most_entries = ()) = {
    let settled = fold_in_marks(database)
    let oldest_kept = database.revision - keep_revisions
    let read_lately = filter(entries(settled.memo), (key_and_entry) => key_and_entry[1][ENTRY_REVISIONS] % REVISION_SPAN >= oldest_kept)
    let kept = if most_entries == () || len(read_lately) <= most_entries => read_lately
               else => take(col.sort_by(read_lately, (key_and_entry) => 0 - key_and_entry[1][ENTRY_REVISIONS] % REVISION_SPAN), most_entries)
    settled |> map_set("memo", fold(kept, #{}, (memo, key_and_entry) => map_set(memo, key_and_entry[0], key_and_entry[1])))
}
