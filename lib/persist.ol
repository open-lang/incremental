//! Persistence: a database saved as versioned JSON and loaded at start.
//! Loaded entries are verified lazily, as any other: the inputs set again
//! from the world decide what stands. A file that is missing, corrupt,
//! from another format or another `version` of the caller's is a cold
//! start (an empty database), never a crash.
//!
//! The file is two lines of JSON:
//!
//! - a header: `#{ format, codec, version, rev, last, sha }`, `sha` the
//!   SHA-256 of the header's other fields and the second line (`checksum`);
//! - the payload: `[plain inputs, coded inputs, [[query, plain entries,
//!   coded entries], …]]`, each row in the engine's own field order (an
//!   input `[value, changed, durability, kind, name, key]`, an entry
//!   `[value, revisions, meta, dependencies, query name, arguments, key]`). A plain row's values are Ints and Strings, kept as
//!   they are; a coded row's went through the codec.
//!
//! A plain row is the engine's entry as it stands (a list reads as a
//! tuple does), so loading it is one table write; the rows are sorted
//! when saved so the load does no test a row, and entries come grouped by
//! query so a name the caller no longer has is dropped once.
//! The checksum is what stands between a damaged file and those rows: a
//! payload that is not the one written is never read.

use lib.engine { new_database, register_queries, fold_in_marks, has_dependency, ENTRY_VALUE, ENTRY_DEPENDENCIES, ENTRY_QUERY_NAME, ENTRY_ARGUMENTS }
use lib.codec { encode_value, decode_value }

/// The file format's name and version.
share let FILE_FORMAT = "olang-incremental"
share let FILE_FORMAT_VERSION = 4

// Why a file is a cold start.
let NOT_A_FILE_MESSAGE = "not an incremental file"
let BAD_REVISIONS_MESSAGE = "a bad revision table"
let CHANGED_FILE_MESSAGE = "the file is not the one written"

// The payload's parts, and a memo group's.
let PLAIN_INPUTS = 0
let CODED_INPUTS = 1
let MEMO_GROUPS = 2
let GROUP_QUERY_NAME = 0
let GROUP_PLAIN_ENTRIES = 1
let GROUP_CODED_ENTRIES = 2

// A saved row's fields (the engine's own order, as a list).
let ROW_INPUT_VALUE = 0
let ROW_INPUT_NAME = 4
let ROW_INPUT_KEY = 5
let ROW_ENTRY_VALUE = 0
let ROW_ENTRY_ARGUMENTS = 5
let ROW_ENTRY_KEY = 6

let HEADER_TYPES = ["JsonObject", "Map", "Object"]
let DURABILITY_COUNT = 3

// What `make()` answers, or `()` when a part of the row is not saved.
fn encoded_or_nothing(make) = match attempt(make) { Ok(row) => row, Err(error) => () }

// A value kept as it is in the file: an Int or a String.
fn is_plain(value) = {
    let type_name = typeof(value)
    type_name == "Int" || type_name == "String"
}

fn is_int(value) = typeof(value) == "Int"

fn input_is_plain(row) = is_plain(row[ROW_INPUT_VALUE]) && is_plain(row[ROW_INPUT_NAME])

fn input_as_list(row) = [row[0], row[1], row[2], row[3], row[4], row[5]]

// An input row with its value and name through the codec.
fn input_encoded(row) = [encode_value(row[ROW_INPUT_VALUE]), row[1], row[2], row[3], encode_value(row[ROW_INPUT_NAME]), row[5]]

fn input_decoded(row) = [decode_value(row[ROW_INPUT_VALUE]), row[1], row[2], row[3], decode_value(row[ROW_INPUT_NAME]), row[5]]

fn entry_decoded(row) = [decode_value(row[ROW_ENTRY_VALUE]), row[1], row[2], row[3], row[4], decode_value(row[ROW_ENTRY_ARGUMENTS]), row[6]]

// A memo entry as the file keeps it: `(query name, is plain, row)`, or
// `()` when it is left out (a part can't be saved, or it read an input
// in `unsaved_inputs`).
fn entry_to_save(stored_key, entry, unsaved_inputs) = {
    let reads_unsaved = any(unsaved_inputs, (input) => has_dependency(entry[ENTRY_DEPENDENCIES], input))
    if reads_unsaved => return ()
    let name = entry[ENTRY_QUERY_NAME]
    if is_plain(entry[ENTRY_VALUE]) && is_plain(entry[ENTRY_ARGUMENTS]) => return (name, true, [entry[0], entry[1], entry[2], entry[3], entry[4], entry[5], stored_key])
    let row = encoded_or_nothing(() => [encode_value(entry[ENTRY_VALUE]), entry[1], entry[2], entry[3], entry[4], encode_value(entry[ENTRY_ARGUMENTS]), stored_key])
    if row == () => () else => (name, false, row)
}

/// The file's text for `database`: `version` is the caller's own (a
/// change to what its queries compute), checked by `load_database`.
/// Entries whose value or arguments can't be saved are left out, and so
/// are those that read an input left out (they would look unchanged).
share fn database_to_text(database, version = "") = {
    let settled = fold_in_marks(database)
    // (whole-list passes: an append to a list held in a map or a tuple
    // copies it)
    let inputs = map_values(settled.inputs)
    let plain_inputs = map(filter(inputs, input_is_plain), input_as_list)
    let coded = map(filter(inputs, (row) => !input_is_plain(row)), (row) => (row[ROW_INPUT_KEY], encoded_or_nothing(() => input_encoded(row))))
    let coded_inputs = map(filter(coded, (key_and_row) => key_and_row[1] != ()), (key_and_row) => key_and_row[1])
    let unsaved_inputs = map(filter(coded, (key_and_row) => key_and_row[1] == ()), (key_and_row) => key_and_row[0])
    let saved = filter(map(entries(settled.memo), (key_and_entry) => entry_to_save(key_and_entry[0], key_and_entry[1], unsaved_inputs)), (row) => row != ())
    let groups = map(group_by(saved, (row) => row[0]), (group) => {
        let (name, rows) = group
        [name, map(filter(rows, (row) => row[1]), (row) => row[2]), map(filter(rows, (row) => !row[1]), (row) => row[2])]
    })
    let payload = unwrap(json.stringify([plain_inputs, coded_inputs, groups]))
    let header = {
        format: FILE_FORMAT, codec: FILE_FORMAT_VERSION, version: version,
        rev: settled.revision, last: settled.last_changed,
        sha: checksum(version, settled.revision, settled.last_changed, payload)
    }
    unwrap(json.stringify(header)) + "\n" + payload
}

// The checksum: the revisions and the payload together, so neither can
// be changed alone (a revision moved back would make every entry look
// verified after changes it never saw).
fn checksum(version, revision, last_changed, payload) = crypto.sha256(show([FILE_FORMAT, FILE_FORMAT_VERSION, version, revision, last_changed]) + "\n" + payload)

/// `database` saved to `path` (written beside it, then moved into
/// place): `Ok(())` or `Err(why)`.
share fn save_database(database, path, version = "") = attempt(() => {
    let temporary_path = path + ".tmp"
    unwrap(fs.write_file(temporary_path, database_to_text(database, version)))
    unwrap(fs.move_file(temporary_path, path))
    ()
})

// The file's header checked against this format and `version`; raises
// when anything is off.
fn checked_header(header_text, version) = {
    let header = unwrap(json.parse(header_text))
    if !contains(HEADER_TYPES, typeof(header)) => raise(NOT_A_FILE_MESSAGE)
    if header.format != FILE_FORMAT => raise(NOT_A_FILE_MESSAGE)
    if header.codec != FILE_FORMAT_VERSION => raise("format " + show(header.codec) + ", not " + show(FILE_FORMAT_VERSION))
    if header.version != version => raise("version " + show(header.version) + ", not " + show(version))
    let last_changed = header.last
    let revisions_ok = is_int(header.rev) && typeof(last_changed) == "List" && len(last_changed) == DURABILITY_COUNT && all(last_changed, is_int)
    if !revisions_ok => raise(BAD_REVISIONS_MESSAGE)
    header
}

// The database a file's text holds, `queries` registered; raises when
// anything is off.
fn parse_database(text, queries, version) = {
    let line_end = str.index_of(text, "\n")
    if line_end == () => raise(NOT_A_FILE_MESSAGE)
    let header = checked_header(str.substring(text, 0, line_end), version)
    let payload = str.substring(text, line_end + 1, str.length(text))
    if checksum(version, header.rev, header.last, payload) != header.sha => raise(CHANGED_FILE_MESSAGE)
    let parts = unwrap(json.parse(payload))
    let empty = register_queries(new_database(), queries)
    let known_queries = empty.queries
    let plain_inputs = fold(parts[PLAIN_INPUTS], #{}, (inputs, row) => map_set(inputs, row[ROW_INPUT_KEY], row))
    let inputs = fold(parts[CODED_INPUTS], plain_inputs, (inputs, row) => map_set(inputs, row[ROW_INPUT_KEY], input_decoded(row)))
    let memo = fold(parts[MEMO_GROUPS], #{}, (memo, group) => {
        if map_get(known_queries, group[GROUP_QUERY_NAME]) == () => memo else => {
            let with_plain = fold(group[GROUP_PLAIN_ENTRIES], memo, (table, row) => map_set(table, row[ROW_ENTRY_KEY], row))
            fold(group[GROUP_CODED_ENTRIES], with_plain, (table, row) => map_set(table, row[ROW_ENTRY_KEY], entry_decoded(row)))
        }
    })
    empty |> map_set("revision", header.rev) |> map_set("last_changed", header.last) |> map_set("inputs", inputs) |> map_set("memo", memo)
}

/// The database a file's text holds, as `load_database` reads it:
/// `Ok(database)` or `Err(why)`.
share fn database_from_text(text, queries, version = "") = attempt(() => parse_database(text, queries, version))

/// The database saved at `path`, its queries' functions given by
/// `queries` (entries of other names are dropped; what read them
/// recomputes). `database.origin` says how it went:
/// `#{ warm, why, entries }`. Anything wrong is a cold start: an empty
/// database with `queries` registered and `warm` false.
share fn load_database(path, queries, version = "") = {
    let loaded = match fs.read_file(path) {
        Ok(text) => database_from_text(text, queries, version),
        Err(error) => Err("no file: " + show(error))
    }
    match loaded {
        Ok(database) => map_set(database, "origin", { warm: true, why: "loaded", entries: map_len(database.memo) }),
        Err(why) => map_set(register_queries(new_database(), queries), "origin", { warm: false, why: show(why), entries: 0 })
    }
}
