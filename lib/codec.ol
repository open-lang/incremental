//! Values as JSON and back, their kinds kept: a Float, a Tuple, a Map,
//! `Ok` and `Err` tagged so a value loaded is `==` to the one saved. A
//! value that has no form here (a function, a task, a cell, a Series)
//! raises: what holds it is not saved.

// The key that tags each kind JSON has no form of its own for.
let FLOAT_TAG = "$f"
let TUPLE_TAG = "$t"
let MAP_TAG = "$m"
let OK_TAG = "$ok"
let ERR_TAG = "$err"

// What `typeof` answers for the values kept as they are, and for a map.
let TYPES_KEPT_AS_THEY_ARE = ["Int", "String", "Bool"]
let MAP_TYPES = ["Map", "Object", "JsonObject"]

// A tuple is rebuilt field by field, so only these lengths load.
let LONGEST_TUPLE_LOADED = 6

/// `value` as a JSON-able value (raises when a part has no form).
share fn encode_value(value) = {
    let type_name = typeof(value)
    if contains(TYPES_KEPT_AS_THEY_ARE, type_name) => value
    else if type_name == "Unit" => ()
    else if type_name == "Float" => #{ FLOAT_TAG: show(value) }
    else if type_name == "List" => map(value, encode_value)
    else if type_name == "Tuple" => #{ TUPLE_TAG: map(range(0, len(value)), (index) => encode_value(value[index])) }
    else if contains(MAP_TYPES, type_name) => #{ MAP_TAG: map(entries(value), (key_and_value) => [key_and_value[0], encode_value(key_and_value[1])]) }
    else if type_name == "Result" => match value { Ok(inner) => #{ OK_TAG: encode_value(inner) }, Err(inner) => #{ ERR_TAG: encode_value(inner) } }
    else => raise("incremental: a " + type_name + " is not saved")
}

fn tuple_from_list(fields) = {
    let count = len(fields)
    if count < 2 || count > LONGEST_TUPLE_LOADED => raise("incremental: a tuple of " + show(count) + " is not loaded")
    if count == 2 => (fields[0], fields[1])
    else if count == 3 => (fields[0], fields[1], fields[2])
    else if count == 4 => (fields[0], fields[1], fields[2], fields[3])
    else if count == 5 => (fields[0], fields[1], fields[2], fields[3], fields[4])
    else => (fields[0], fields[1], fields[2], fields[3], fields[4], fields[5])
}

/// A value `encode_value` made, back as it was.
share fn decode_value(encoded) = {
    let type_name = typeof(encoded)
    if type_name == "List" => map(encoded, decode_value)
    else if contains(MAP_TYPES, type_name) => decode_tagged(encoded)
    else => encoded
}

fn decode_tagged(tagged) = {
    if map_has_key(tagged, FLOAT_TAG) => to_float(tagged[FLOAT_TAG])
    else if map_has_key(tagged, TUPLE_TAG) => tuple_from_list(map(tagged[TUPLE_TAG], decode_value))
    else if map_has_key(tagged, MAP_TAG) => fold(tagged[MAP_TAG], #{}, (decoded, key_and_value) => map_set(decoded, key_and_value[0], decode_value(key_and_value[1])))
    else if map_has_key(tagged, OK_TAG) => Ok(decode_value(tagged[OK_TAG]))
    else if map_has_key(tagged, ERR_TAG) => Err(decode_value(tagged[ERR_TAG]))
    else => raise("incremental: an unknown form")
}
