module main

// boards/common/ioc.h on the host, through the two pools an image links (ioc_pool.c, iocb.c) and
// under a concurrent writer: the cell of one word, a plain aligned store and load, and the triple
// buffer every wider signal takes. The triple buffer's index exchange is ioc_swap: by the MCU's
// features on a Cortex-M (mcu_features.h), the compiler's atomic exchange here, and this is the test
// of the protocol around it: a reader running beside a writer only ever takes a complete value, only
// moves forward, and ends on the last one published.
//
// Every assertion is independent of how the two threads interleave: the writer publishes a fixed
// count, and the end state is asked after it has joined.

// the pools of a node of a thousand signals (testcells/ioc_cells.h)
#flag -I @VMODROOT/tools/xioc/testcells
#flag -I @VMODROOT/boards/common
#flag @VMODROOT/boards/common/ioc_pool.c
#flag @VMODROOT/boards/common/iocb.c

fn C.ioc_pool_init()
fn C.ioc_pub(i i32, a u32, b u32)
fn C.ioc_get(i i32, a &u32, b &u32)
fn C.ioc_get_ever(i i32, a &u32, b &u32) i32
fn C.iocb_cfg(i i32, size u16)
fn C.iocb_pub(i i32, src voidptr)
fn C.iocb_get(i i32, dst voidptr)
fn C.iocb_get_ever(i i32, dst voidptr) i32

const publishes = u32(200_000)
const one_n = 1000
const first_two = i32(one_n)

fn two_word_writer() {
	for n in u32(1) .. publishes + 1 {
		C.ioc_pub(first_two, n, ~n)
	}
}

fn test_the_triple_buffer_never_tears_under_a_concurrent_writer() {
	C.ioc_pool_init()
	mut a := u32(9)
	mut b := u32(9)
	assert C.ioc_get_ever(first_two, &a, &b) == 0 && a == 0 && b == 0, 'nothing published yet'

	t := spawn two_word_writer()
	mut last := u32(0)
	for _ in 0 .. 400_000 {
		if C.ioc_get_ever(first_two, &a, &b) == 0 {
			assert last == 0, 'published was unsaid'
			continue // the writer has not published yet
		}
		assert b == ~a, 'torn read: ${a:x} with ${b:x}'
		assert a >= last, 'the value went backwards: ${a} after ${last}'
		last = a
	}
	t.wait()
	// the last publish, and the same again: a read uses nothing up
	for _ in 0 .. 3 {
		assert C.ioc_get_ever(first_two, &a, &b) == 1
		assert a == publishes && b == ~publishes, 'the reader ends on the last publish (got ${a})'
	}
	assert C.ioc_get_ever(first_two + 1, &a, &b) == 0, 'the cell beside it'
}

fn word_writer() {
	for n in u32(1) .. publishes + 1 {
		C.ioc_pub(7, n << 16 | (~n & 0xffff), 7)
	}
}

// a cell of one word: every value whole, and the published flag, once read, is read every time
// after — no read uses it up
fn test_a_one_word_cell_is_whole_and_stays_published() {
	mut a := u32(9)
	mut b := u32(9)
	assert C.ioc_get_ever(7, &a, &b) == 0 && a == 0 && b == 0, 'nothing published yet'

	t := spawn word_writer()
	mut seen := false
	for _ in 0 .. 400_000 {
		if C.ioc_get_ever(7, &a, &b) == 0 {
			assert !seen, 'the published flag was cleared'
			assert a == 0, 'a value with no publish behind it: ${a:x}'
			continue
		}
		seen = true
		n := a >> 16
		assert a & 0xffff == ~n & 0xffff, 'torn read: ${a:x}'
		assert b == 0, 'a one-word cell carries one word'
	}
	t.wait()
	last_n := publishes & 0xffff
	for _ in 0 .. 3 {
		assert C.ioc_get_ever(7, &a, &b) == 1
		assert a == last_n << 16 | (~last_n & 0xffff), 'the reader ends on the last publish'
	}
}

// a thousand signals: each cell is its own, the ones beside it and the two-word ones after them
// included, and an index outside the pool reaches nothing
fn test_a_thousand_cells_are_apart() {
	C.ioc_pool_init()
	mut a := u32(0)
	mut b := u32(0)
	for i in 100 .. one_n {
		assert C.ioc_get_ever(i32(i), &a, &b) == 0 && a == 0, 'cell ${i} before its publish'
		C.ioc_pub(i32(i), u32(i) * 0x01010101, 0)
	}
	C.ioc_pub(first_two, 0x11111111, 0x22222222)
	C.ioc_pub(first_two + 1, 0x33333333, 0x44444444)
	C.ioc_pub(first_two + 2, 0x55555555, 0x55555555)
	C.ioc_pub(-1, 0x66666666, 0x66666666)
	for i in 100 .. one_n {
		assert C.ioc_get_ever(i32(i), &a, &b) == 1 && a == u32(i) * 0x01010101 && b == 0, 'cell ${i}'
	}
	C.ioc_get(first_two, &a, &b)
	assert a == 0x11111111 && b == 0x22222222
	C.ioc_get(first_two + 1, &a, &b)
	assert a == 0x33333333 && b == 0x44444444
	for i in [first_two + 2, i32(-1)] {
		assert C.ioc_get_ever(i, &a, &b) == 0 && a == 0 && b == 0
	}
}

struct OneByte {
mut:
	on bool
}

struct Pair {
mut:
	a u32
	b u32
}

struct Three {
mut:
	v [3]u16
}

struct Widest {
mut:
	b [64]u8
}

struct Large { // its size's low byte is 0
mut:
	b [256]u8
}

struct Packet { // the largest: a SOME/IP event of one Ethernet packet
mut:
	b [1400]u8
}

// the byte pool (iocb.c) picks the cell by the struct's size: small structs beside wide ones, each
// read back whole, a zero published still a publish, a size that is not whole words included
fn test_the_byte_pool_carries_structs_of_every_size() {
	C.iocb_cfg(0, u16(sizeof(OneByte)))
	C.iocb_cfg(1, u16(sizeof(Pair)))
	C.iocb_cfg(2, u16(sizeof(u32)))
	C.iocb_cfg(3, u16(sizeof(Three)))
	C.iocb_cfg(4, u16(sizeof(Widest)))
	C.iocb_cfg(5, u16(sizeof(Large)))
	C.iocb_cfg(6, u16(sizeof(Packet)))
	mut one := OneByte{}
	mut pair := Pair{}
	mut w := u32(9)
	mut three := Three{}
	mut widest := Widest{}
	mut large := Large{}
	mut packet := Packet{}
	assert C.iocb_get_ever(0, &one) == 0 && C.iocb_get_ever(1, &pair) == 0
	assert C.iocb_get_ever(2, &w) == 0 && C.iocb_get_ever(3, &three) == 0
	assert C.iocb_get_ever(4, &widest) == 0
	assert C.iocb_get_ever(5, &large) == 0 && C.iocb_get_ever(6, &packet) == 0
	assert w == 0
	zero := u32(0)
	C.iocb_pub(2, &zero)
	assert C.iocb_get_ever(2, &w) == 1 && w == 0
	assert C.iocb_get_ever(0, &one) == 0 && C.iocb_get_ever(1, &pair) == 0, 'cells are apart'
	on := OneByte{ on: true }
	wide := Pair{ a: 0x01020304, b: 0x05060708 }
	val := u32(0xa1b2c3d4)
	odd := Three{ v: [u16(0x1112), 0x2122, 0x3132]! }
	mut full := Widest{}
	for i in 0 .. 64 {
		full.b[i] = u8(i + 1)
	}
	mut quarter := Large{}
	for i in 0 .. 256 {
		quarter.b[i] = u8(255 - i)
	}
	mut whole := Packet{}
	for i in 0 .. 1400 {
		whole.b[i] = u8(i * 7 + i / 256 + 1)
	}
	// three publishes: every slot of a triple buffer has been written
	for _ in 0 .. 3 {
		C.iocb_pub(0, &on)
		C.iocb_pub(1, &wide)
		C.iocb_pub(2, &val)
		C.iocb_pub(3, &odd)
		C.iocb_pub(4, &full)
		C.iocb_pub(5, &quarter)
		C.iocb_pub(6, &whole)
	}
	C.iocb_get(0, &one)
	C.iocb_get(2, &w)
	C.iocb_get(3, &three)
	assert C.iocb_get_ever(1, &pair) == 1 && C.iocb_get_ever(4, &widest) == 1
	assert C.iocb_get_ever(5, &large) == 1 && C.iocb_get_ever(6, &packet) == 1
	assert large.b == quarter.b && packet.b == whole.b
	assert one.on && pair == wide && w == val && three.v == odd.v && widest.b == full.b
	assert C.iocb_get_ever(0, &one) == 1 && C.iocb_get_ever(1, &pair) == 1 && one.on && pair == wide
}
