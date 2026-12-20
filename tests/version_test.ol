//! The scaffold: the package loads and says its version.
use lib.version { VERSION }

test "the package says its version" {
    assert_eq(VERSION, "0.2.0")
}
