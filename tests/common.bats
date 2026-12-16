#!/usr/bin/env bats
#
# Helpers of utils/lib/common.sh.

setup() {
    unset DEBUG JOURNALD_PREFIX
    # shellcheck source=/dev/null
    source "$BATS_TEST_DIRNAME/../utils/lib/common.sh"
}

# assert_out <expected> <command...>: the command succeeds and prints exactly
# <expected>, trailing newline included (a plain $(...) would strip it).
assert_out() {
    local expected="$1" out rc
    shift
    out=$("$@"; rc=$?; echo .; exit $rc) || { echo "'$*' failed" >&2; return 1; }
    out="${out%.}"
    [ "$out" == "$expected" ] || {
        printf 'command:  %s\nexpected: %q\ngot:      %q\n' "$*" "$expected" "$out" >&2
        return 1
    }
}

@test "to_upper_snake: upper-cases and turns dashes into underscores" {
    assert_out $'FOO\n' to_upper_snake foo
    assert_out $'FOO_BAR_BAZ\n' to_upper_snake foo-bar-baz
    assert_out $'WB_GSM_V2_9\n' to_upper_snake Wb-gsm_v2-9
    assert_out $'SPI_MAJOR_MINOR\n' to_upper_snake spi-major-minor
}

@test "to_upper_snake: an empty string gives an empty line" {
    assert_out $'\n' to_upper_snake ""
}

@test "to_upper_snake: a leading dash is not taken for an echo option" {
    assert_out $'_N\n' to_upper_snake -n
    assert_out $'_E\n' to_upper_snake -e
}

@test "to_upper_snake: backslashes are kept as is" {
    assert_out $'A\\NB\n' to_upper_snake 'a\nb'
}

@test "to_upper_snake: every line of a multi-line value is converted" {
    assert_out $'X_1\nY_2\n' to_upper_snake $'x-1\ny-2'
}
