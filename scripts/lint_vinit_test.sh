#!/bin/bash
# lint_vinit_test.sh — pins the shapes scripts/lint_vinit.sh must refuse and must pass: on
# synthetic _vinit bodies in the form V3 writes, and on the C that the V at hand generates for a
# program with one default of each kind, so that a V which writes them another way fails here.
set -u
here=$(cd "$(dirname "$0")" && pwd)
repo=$(dirname "$here")
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fail=0
said() { echo "FAIL: $*"; fail=1; }
check() { # check <want: refuse|pass> <label> <a line of _vinit>
	printf '%s\n' 'typedef enum {' '	nm__State__sleep = 0,' '	nm__State__awake = 3' '} nm__State;' \
		'#define uds__Kind__none ((uds__Kind)(0))' '#define uds__Kind__some ((uds__Kind)(2))' \
		'void _vinit() {' '	builtin_init();' "$3" '}' 'int main() {' '	g_x.n = 4;' '}' >"$tmp/g.c"
	"$here/lint_vinit.sh" "$tmp/g.c" >/dev/null 2>&1
	rc=$?
	if { [ "$1" = refuse ] && [ $rc -ne 1 ]; } || { [ "$1" = pass ] && [ $rc -ne 0 ]; }; then
		said "$2 (want $1, exit $rc)"
	fi
}
check refuse 'a non-zero field default' '	g_x.n = 4;'
check refuse 'a hex field default' '	g_x.a.mask = 0x10;'
check refuse 'a negative default' '	g_x.n = -1;'
check refuse 'a fraction' '	g_x.r = (float)(0.5);'
check refuse 'a bool field defaulting to true' '	g_x.on = true;'
check refuse 'a string default' '	g_x.s = _str_1;'
check refuse 'an enum default that is not 0' '	g_x.state = nm__State__awake;'
check refuse 'an enum with a type of its own' '	g_x.kind = uds__Kind__some;'
check refuse 'an array default' '	memmove(g_x.t, (u8[3]){(u8)(0), 2, 0}, sizeof(g_x.t));'
check refuse 'a field of a global given whole' '	g_x = ({main__T _t1 = (main__T){.z = 0, .n = 4}; _t1;});'
check refuse 'a value worked out at the start' '	g_x.n = main__lim(0);'
check pass 'zero and false defaults' '	g_x.n = 0;'
check pass 'false' '	g_x.on = false;'
check pass 'no function' '	g_x.cb = V_NULL;'
check pass 'an enum default that is 0' '	g_x.state = nm__State__sleep;'
check pass 'an enum with a type of its own that is 0' '	g_x.kind = uds__Kind__none;'
check pass 'a struct of zeros' '	g_x.b = (sig__Button){.pressed = false, .count10 = (u32)(0), .r = 0.0};'
check pass 'an array of zeros' '	memmove(g_x.t, (i32[64]){0}, sizeof(g_x.t));'
check pass "an FB's default, which its thread sets" '	gen__g_appmem_front.governor.iters = 48000;'
check pass "a module's table" '	nm__endpoints = new_array_from_c_array(2, 2, sizeof(E), (E[2]){(E){.dlc = 8}, (E){.dlc = 8}});'

# what holds no _vinit, or one of another form, was never looked at
for body in 'int main(void) { return 0; }' 'void _vinit(int argc, voidptr argv) {
	g_x.n = 4;
}'; do
	printf '%s\n' "$body" >"$tmp/g.c"
	"$here/lint_vinit.sh" "$tmp/g.c" >/dev/null 2>&1
	[ $? = 2 ] || said "a file with no _vinit it can read (want exit 2): ${body%%$'\n'*}"
done

# the V at hand, run as an image is
cat >"$tmp/main.v" <<'V'
module main

enum Mode {
	off
	on = 3
}

struct Part {
mut:
	n    int = 4
	mask u32 = 0x10
	neg  i16 = -1
	r    f32 = 0.5
	t    [3]u8 = [u8(1), 2, 3]!
}

struct Whole {
mut:
	part Part
	on   bool   = true
	s    string = 'x'
	mode Mode   = .on
	z    int
	off  Mode
}

__global (
	g_x    Whole
	g_y    = Whole{ z: 9 }
	g_mode = Mode.on
	g_n    = 42
	g_zero Zero
)

struct Zero {
mut:
	n    int
	mode Mode
	r    f32
	t    [3]u8
}

@[export: 'blob_entry']
fn entry() int {
	return g_x.part.n + g_y.z + g_n + int(g_mode) + g_zero.n
}

fn main() {
	entry()
}
V
if (cd "$repo" && "${V:-v}" -freestanding -bare-builtin-dir osal/vrt/bare -arch arm32 -target-libc-headers \
	-gc none -no-bounds-checking -enable-globals -o "$tmp/out.c" "$tmp/main.v") >"$tmp/log" 2>&1; then
	"$here/lint_vinit.sh" "$tmp/out.c" >"$tmp/log" 2>&1
	for want in 'g_x.part.n ' 'g_x.part.mask ' 'g_x.part.neg ' 'g_x.part.r ' 'g_x.part.t ' 'g_x.on ' \
		'g_x.s ' 'g_x.mode ' 'g_y ' 'g_mode '; do
		grep -qF "  $want" "$tmp/log" || said "of what V wrote, ${want}is not refused"
	done
	# g_n is in the object, g_zero nothing but zero
	extra=$(grep -E '^  g_(n|zero|x\.z|x\.off)' "$tmp/log") && said "of what V wrote, refused for nothing: $extra"
else
	said "V does not build the sample: $(head -3 "$tmp/log")"
fi
[ $fail = 0 ] && echo "lint_vinit_test: ok"
exit $fail
