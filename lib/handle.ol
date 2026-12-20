//! A handle: a cell that keeps one database current, for code that
//! can't thread it (an arm of a UI's update). A handle belongs to the
//! thread that made it, as every cell does.

use lib.engine { new_database, get_query_value, set_input, remove_input, answer_without_computing, query_key_for_name }

/// A handle holding `database` (an empty database by default).
share fn new_handle(database = ()) = cell.new(database ?? new_database())

/// Query `query`'s value for `arguments` through the handle, the
/// database kept. A query that raises (or is cancelled by `cancel_token`)
/// leaves it as it was.
share fn handle_get_query_value(handle, query, arguments, cancel_token = ()) = {
    let database = cell.take(handle)
    // answered without a computation: nothing can raise
    let quick = if cancel_token == () => answer_without_computing(database, query, query_key_for_name(query.name, arguments)) else => ()
    if quick != () => {
        let (value, database_after) = quick
        cell.set(handle, database_after)
        return value
    }
    match attempt(() => get_query_value(database, query, arguments, cancel_token)) {
        Ok(answer) => { let (value, database_after) = answer; cell.set(handle, database_after); value },
        Err(error) => { cell.set(handle, database); raise(error) }
    }
}

/// Input `kind`/`name` set through the handle.
share fn handle_set_input(handle, kind, name, value, durability = 0) = cell.set(handle, set_input(cell.take(handle), kind, name, value, durability))

/// Input `kind`/`name` gone through the handle.
share fn handle_remove_input(handle, kind, name) = cell.set(handle, remove_input(cell.take(handle), kind, name))

/// The database the handle holds now (a value: a snapshot).
share fn handle_database(handle) = cell.get(handle)

/// The handle's database replaced (after `drop_unread_entries`, or a `load_database`).
share fn handle_replace_database(handle, database) = cell.set(handle, database)
