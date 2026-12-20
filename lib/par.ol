//! Concurrency: independent queries computed in olang tasks, each on a
//! snapshot of the database (a value), their entries merged back by key.

use lib.engine { get_query_value, fold_in_marks, EMPTY_STATISTICS_ROW, ENTRY_REVISIONS, REVISION_SPAN }

// Counters added: `total`'s rows plus what `task_stats` counted past
// `before` (the stats every task started from).
fn add_statistics_growth(total, task_stats, before) = fold(entries(task_stats), total, (summed, name_and_row) => {
    let (name, task_row) = name_and_row
    let row_before = map_get(before, name) ?? #{}
    let row_so_far = map_get(summed, name) ?? EMPTY_STATISTICS_ROW
    map_set(summed, name, fold(map_keys(task_row), row_so_far, (row, field) => {
        let counted_before = map_get(row_before, field) ?? 0
        map_set(row, field, (map_get(row, field) ?? 0) + map_get(task_row, field) - counted_before)
    }))
})

fn verified_revision(entry) = entry[ENTRY_REVISIONS] % REVISION_SPAN

// `task_memo`'s entries into `memo`, each key keeping the copy verified
// latest: a task that never touched an entry holds the base's (older)
// copy, and letting it win would undo another task's recompute (an entry
// back at its old value would then hide the change from what read the
// new one).
fn merge_newest_entries(memo, task_memo) = fold(entries(task_memo), memo, (merged, key_and_entry) => {
    let (stored_key, entry) = key_and_entry
    let current = map_get(merged, stored_key)
    if current == () || verified_revision(entry) > verified_revision(current) => map_set(merged, stored_key, entry) else => merged
})

/// `requests` (a list of `(query, arguments)`) computed at once, one
/// task each, on snapshots of `database`: `(values, database')`, the
/// values in `requests`' order. Queries they share may run in more than
/// one task (each answers the same); the entries are merged by key, the
/// newest of each kept, the stats summed. A task that raises makes this
/// raise, `database` unchanged. `cancel_token` cancels them all.
share fn get_query_values_in_parallel(database, requests, cancel_token = ()) = {
    let tasks = map(requests, (request) => {
        let (query, arguments) = request
        spawn get_query_value(database, query, arguments, cancel_token)
    })
    let answers = map(tasks, (running) => match task.join(running) { Ok(answer) => answer, Err(error) => raise(error) })
    // the base settled too, so its counters are not counted again
    let base = fold_in_marks(database)
    let merged = fold(answers, base, (total, answer) => {
        let task_database = fold_in_marks(answer[1])
        total |> map_set("memo", merge_newest_entries(total.memo, task_database.memo))
              |> map_set("queries", map_merge(total.queries, task_database.queries))
              |> map_set("stats", add_statistics_growth(total.stats, task_database.stats, base.stats))
    })
    (map(answers, (answer) => answer[0]), merged)
}
