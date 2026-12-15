#!/usr/bin/env bats
#
# Device tree helpers of utils/lib/of.sh, live device tree mode ($DTB unset).
#
# Most tests read properties from a fake node directory: __of_node_path is
# replaced so that every node maps to it (see use_fake_node). The tests at the
# end read the real /proc/device-tree and are skipped where there is none.

setup() {
    unset DEBUG JOURNALD_PREFIX DTB
    # shellcheck disable=SC2034  # read by of.sh
    declare -gA OF_GPIOCHIPS OF_GPIOCHIPS_NCELLS
    # shellcheck source=/dev/null
    source "$BATS_TEST_DIRNAME/../utils/lib/common.sh"
    # shellcheck source=/dev/null
    source "$BATS_TEST_DIRNAME/../utils/lib/of.sh"
    WORKDIR=$(mktemp -d)
}

teardown() {
    rm -rf "$WORKDIR"
}

# use_fake_node: every node is $NODE, a directory filled with prop
use_fake_node() {
    NODE="$WORKDIR/node"
    mkdir -p "$NODE"
    __of_node_path() { echo "$NODE"; }
}

# prop <name> <printf format>: create a property file of the fake node
prop() {
    # shellcheck disable=SC2059
    printf "$2" > "$NODE/$1"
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

# bytes <printf format>: binary data on stdin of the next command
bytes() {
    # shellcheck disable=SC2059
    printf "$1"
}

need_file() {
    command -v file >/dev/null || skip "the 'file' utility is not installed"
}

# --- bin2ulong --------------------------------------------------------------

@test "bin2ulong: one big-endian cell" {
    assert_out $'1\n' bin2ulong < <(bytes '\x00\x00\x00\x01')
    assert_out $'305419896\n' bin2ulong < <(bytes '\x12\x34\x56\x78')
}

@test "bin2ulong: cells are unsigned 32-bit" {
    assert_out $'2147483648\n' bin2ulong < <(bytes '\x80\x00\x00\x00')
    assert_out $'4294967295\n' bin2ulong < <(bytes '\xff\xff\xff\xff')
}

@test "bin2ulong: several cells on one line" {
    assert_out $'1 2 3\n' bin2ulong < <(bytes '\0\0\0\x01\0\0\0\x02\0\0\0\x03')
}

@test "bin2ulong: cells past the first 16 bytes stay on the same line" {
    # od prints 16 bytes per line; the result must still be a single line
    assert_out $'1 2 3 4 5 6\n' bin2ulong < <(bytes \
        '\0\0\0\x01\0\0\0\x02\0\0\0\x03\0\0\0\x04\0\0\0\x05\0\0\0\x06')
}

@test "bin2ulong: repeated 16-byte lines are all printed" {
    # od collapses repeated lines into '*' unless -v is given
    cd "$WORKDIR"
    touch some-file
    assert_out $'0 0 0 0 0 0 0 0\n' bin2ulong < <(head -c 32 /dev/zero)
    assert_out $'0 0 0 0 0 0 0 0 0 0 0 0\n' bin2ulong < <(head -c 48 /dev/zero)
    assert_out $'1 1 1 1 1 1 1 1\n' bin2ulong < <(bytes \
        '\0\0\0\x01\0\0\0\x01\0\0\0\x01\0\0\0\x01\0\0\0\x01\0\0\0\x01\0\0\0\x01\0\0\0\x01')
}

@test "bin2ulong: a trailing partial cell is padded with zero bytes" {
    assert_out $'16908288\n' bin2ulong < <(bytes '\x01\x02')
    assert_out $'16909056\n' bin2ulong < <(bytes '\x01\x02\x03')
    assert_out $'66051 67108864\n' bin2ulong < <(bytes '\x00\x01\x02\x03\x04')
}

@test "bin2ulong: empty input gives an empty line" {
    assert_out $'\n' bin2ulong < /dev/null
}

# --- of_get_prop_ulong ------------------------------------------------------

@test "of_get_prop_ulong: reads a single cell" {
    use_fake_node
    prop phandle '\0\0\0\x2a'
    assert_out $'42\n' of_get_prop_ulong /soc/gpio phandle
}

@test "of_get_prop_ulong: reads several cells" {
    use_fake_node
    prop reg '\x02\x02\x00\x00\x00\x00\x40\x00'
    assert_out $'33685504 16384\n' of_get_prop_ulong /soc/serial reg
}

@test "of_get_prop_ulong: an empty (boolean) property gives an empty line" {
    use_fake_node
    prop gpio-controller ''
    assert_out $'\n' of_get_prop_ulong /soc/gpio gpio-controller
}

# --- of_get_prop_str --------------------------------------------------------

@test "of_get_prop_str: the trailing NUL is dropped, no newline is added" {
    use_fake_node
    prop status 'okay\0'
    assert_out 'okay' of_get_prop_str /soc/serial status
}

@test "of_get_prop_str: a string list is joined with spaces" {
    use_fake_node
    prop compatible 'wirenboard,wirenboard-85x\0wirenboard,wirenboard-8xx\0allwinner,sun50i-h616\0'
    assert_out 'wirenboard,wirenboard-85x wirenboard,wirenboard-8xx allwinner,sun50i-h616' \
        of_get_prop_str / compatible
}

@test "of_get_prop_str: a value without the trailing NUL is read whole" {
    use_fake_node
    prop model 'Wiren Board 8'
    assert_out 'Wiren Board 8' of_get_prop_str / model
}

@test "of_get_prop_str: an empty (boolean) property gives nothing" {
    use_fake_node
    prop gpio-controller ''
    assert_out '' of_get_prop_str /soc/gpio gpio-controller
}

@test "of_get_prop_str: empty list items become extra spaces" {
    use_fake_node
    prop names 'a\0\0b\0'
    assert_out 'a  b' of_get_prop_str /node names
    prop names 'a\0\0'
    assert_out 'a ' of_get_prop_str /node names
}

@test "of_get_prop_str: a path from /aliases" {
    use_fake_node
    prop wbc_modem '/wirenboard/wbc-4g\0'
    assert_out '/wirenboard/wbc-4g' of_get_prop_str aliases wbc_modem
}

# --- guess_data_type and of_get_prop_auto ----------------------------------

@test "guess_data_type: ASCII with a trailing NUL is a string" {
    need_file
    assert_out $'string\n' guess_data_type < <(bytes 'okay\0')
}

@test "guess_data_type: a list of strings is taken for an int (known limitation)" {
    need_file
    # NULs between the items make 'file' report data, not ASCII text
    assert_out $'int\n' guess_data_type < <(bytes 'wb,a\0wb,b\0')
}

@test "guess_data_type: binary cells are an int" {
    need_file
    assert_out $'int\n' guess_data_type < <(bytes '\0\0\0\x01')
    assert_out $'int\n' guess_data_type < <(bytes '\xff\xff\xff\xfe')
}

@test "guess_data_type: empty input is an int" {
    need_file
    assert_out $'int\n' guess_data_type < /dev/null
}

@test "of_get_prop_auto: a string property is read as a string" {
    need_file
    use_fake_node
    prop status 'okay\0'
    assert_out 'okay' of_get_prop_auto /node status
    prop model 'abc'
    assert_out 'abc' of_get_prop_auto /node model
}

@test "of_get_prop_auto: an int property is read as cells" {
    need_file
    use_fake_node
    prop power-type '\0\0\0\x02'
    assert_out $'2\n' of_get_prop_auto /node power-type
    prop reg '\0\0\0\x01\0\0\0\x02\0\0\0\x03'
    assert_out $'1 2 3\n' of_get_prop_auto /node reg
}

@test "of_get_prop_auto: an empty property is read as an empty int" {
    need_file
    use_fake_node
    prop gpio-controller ''
    assert_out $'\n' of_get_prop_auto /node gpio-controller
}

# --- users of of_get_prop_ulong ---------------------------------------------

@test "of_get_prop_gpio: resolves the gpiochip phandle to its base" {
    use_fake_node
    # shellcheck disable=SC2034  # read by of_get_prop_gpio
    OF_GPIOCHIPS[16]=32
    prop gpios '\0\0\0\x10\0\0\0\x05\0\0\0\x01'
    assert_out $'32:5:1\n' of_get_prop_gpio /wirenboard/gsm gpios
    assert_out $'37\n' of_get_prop_gpionum /wirenboard/gsm gpios
}

@test "of_node_exists: a node with status disabled does not exist" {
    use_fake_node
    of_node_exists /soc/serial
    prop status 'okay\0'
    of_node_exists /soc/serial
    prop status 'disabled\0'
    run of_node_exists /soc/serial
    [ "$status" -ne 0 ]
}

# --- the live device tree of the host ---------------------------------------

need_live_dt() {
    [ -e /proc/device-tree/compatible ] || skip "no device tree on this host"
}

@test "live DT: root compatible, by DT path and by /sys/firmware path" {
    need_live_dt
    local expected
    expected=$(tr '\0' ' ' < /proc/device-tree/compatible)
    expected="${expected% }"
    assert_out "$expected" of_get_prop_str / compatible
    assert_out "$expected" of_get_prop_str "" compatible
    assert_out "$expected" of_get_prop_str /sys/firmware/devicetree/base compatible
    assert_out "$expected" of_node_compatible
}

@test "live DT: of_has_prop and of_node_exists on the root" {
    need_live_dt
    of_has_prop / compatible
    run of_has_prop / no-such-property
    [ "$status" -ne 0 ]
    of_node_exists /
}

@test "live DT: children and properties of the root" {
    need_live_dt
    local d expected
    expected=$(cd /proc/device-tree/ && for d in */; do echo "${d%/}"; done | sort)
    [ "$(of_node_children / | sort)" == "$expected" ]
    [ "$(of_node_children "" | sort)" == "$expected" ]

    of_node_props / | grep -qx compatible
    not_name=$(of_node_props / | grep -cx name || true)
    [ "$not_name" -eq 0 ]
}

@test "live DT: properties of a child node" {
    need_live_dt
    local child
    child=$(cd /proc/device-tree/ && for d in */; do
        [ -e "$d/compatible" ] && { echo "${d%/}"; break; }
    done)
    [ -n "$child" ] || skip "no child node with compatible"
    local expected
    expected=$(tr '\0' ' ' < "/proc/device-tree/$child/compatible")
    expected="${expected% }"
    assert_out "$expected" of_get_prop_str "$child" compatible
    assert_out "$expected" of_get_prop_str "/$child" compatible
    of_node_exists "/$child" || [ "$(of_get_prop_str "/$child" status)" == "disabled" ]
}
