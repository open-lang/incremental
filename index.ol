//! incremental — incremental computation for olang: computations written as plain functions, recomputed only where an input changed.
//!
//! The engine is `lib/engine.ol`, with
//! the handle, concurrency and persistence beside it.
//!
//! Every name says what it does and what it does it to (`set_input`,
//! `get_query_value`). A caller that wants the origin on the page writes
//! `use incremental {}` and `incremental.set_input(…)`.

share use lib.version { VERSION }
share use lib.engine { DURABILITY_LOW, DURABILITY_MEDIUM, DURABILITY_HIGH, new_database, define_query, input_key, query_key, set_input, set_inputs, remove_input, peek_input, new_cancel_token, cancel_computation, is_cancelled, is_cancellation_error, read_input, ask_query, get_query_value, try_get_query_value, get_query_values, register_queries, explain_query, query_dependencies, queries_reading_input, query_statistics, reset_statistics, memo_size, fold_in_marks, drop_unread_entries }
share use lib.handle { new_handle, handle_get_query_value, handle_set_input, handle_remove_input, handle_database, handle_replace_database }
share use lib.par { get_query_values_in_parallel }
share use lib.persist { FILE_FORMAT, FILE_FORMAT_VERSION, save_database, database_to_text, load_database, database_from_text }
