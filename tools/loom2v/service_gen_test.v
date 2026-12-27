module main

// @verifies REQ-SVC-001 REQ-SVC-002 REQ-SVC-004 REQ-SVC-007
import os
import tools.ecumodel
import tools.sysmodel

// Services on the ThreadX target (docs/service-threads.md): the queue that wakes one, the thread it
// waits on, and the signals it passes to FBs on other threads. Runs the real generator on
// testdata/threadx_node; the host shape runs end to end in examples/service, and a target image is
// linked by scripts/glue_link_check.sh.
const sg_fixture = os.join_path(@DIR, 'testdata', 'threadx_node')

const sg_root = os.dir(os.dir(@DIR))

const sg_bin = sysmodel.tool_binary('loom2v') or { panic(err) }

const sg_tables = '
[[signal]]
name   = "Command"
fields = { code = "u32" }
from   = "can0"
to     = "app"
queue  = 8

[[signal]]
name   = "PackState"
fields = { done = "u32" }
from   = "app"
to     = "app"

[[service]]
name    = "Packer"
thread  = "pack"
wait_ms = 50
deadline_ms = 1000
stack   = 4096
reads   = ["Command"]
writes  = ["PackState"]
'

fn sg_generate(name string) (int, string, string, string) {
	return sg_generate_with(name, map[string]string{}, '')
}

// sg_generate_with: the same with `edits` made to the whole config and `extra` appended
fn sg_generate_with(name string, edits map[string]string, extra string) (int, string, string, string) {
	tmp := os.join_path(os.temp_dir(), 'service_gen_${name}_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	mut src := os.read_file(os.join_path(sg_fixture, 'ecu.toml')) or { panic(err) }
	for from, to in {
		'  name     = "ctrl_slow"\n  priority = 13\n':                                            '  name     = "ctrl_slow"\n  priority = 13\n\n  [[partition.thread]]\n  name     = "pack"\n  priority = 20\n'
		'[[signal]]\nname = "Command"\nfields = { code = "u32" }\nfrom = "can0"\nto   = "app"\n': ''
		'["Command", "LoadCmd"]':                                                                 '["PackState", "LoadCmd"]'
	} {
		assert src.contains(from), from
		src = src.replace_once(from, to)
	}
	src += sg_tables + extra
	for from, to in edits {
		assert src.contains(from), from
		src = src.replace_once(from, to)
	}
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, src) or { panic(err) }
	out := ['sig.v', 'ports.v', 'gen.v', 'manifest.csv'].map(os.join_path(tmp, it))
	r := os.exec([sg_bin, ecu, os.join_path(sg_fixture, 'bus.dbc'), out[0], out[1], out[2], out[3]])
	return r.exit_code, r.output, os.read_file(out[2]) or { '' }, os.read_file(out[1]) or { '' }
}

// sg_body: the text of one generated function
fn sg_body(glue string, name string) string {
	return glue.all_after('fn ${name}()').all_before('\n}\n')
}

fn test_a_threadx_node_runs_a_service() {
	code, output, glue, ports := sg_generate('ok')
	assert code == 0, output
	assert ports.contains('\tcommand_new bool'), ports
	// the received event wakes it, and it takes one per run
	assert glue.contains('evq.push(evq_off_command, 8, u32(sizeof(sig.Command)), &v_command)\n\t\t\t\tC.service_wake(0)')
	assert glue.contains('inp.command_new = evq.pop(evq_off_command')
	// its signal reaches an FB on another thread through a cell with one writer and one reader
	assert glue.contains('C.iocb_pub(0, &outp.pack_state)')
	assert glue.contains('C.iocb_get(0, &inp.pack_state)')
	assert glue.contains('C.iocb_cfg(0, u16(sizeof(sig.PackState)))')
	// the thread: woken or timed out, its declared stack, below the FBs
	run := sg_body(glue, 'run_pack')
	assert run.contains('sched.every(0, handler_app_packer_on_wake, st)')
	// the queue decides, not the wake: one left over from an event already taken runs nothing
	assert run.contains('for !evq.pending(evq_off_command, 8) {\n\t\t\twaited := C.board_now_us() - wait0\n\t\t\tif waited >= 50000 {')
	// asleep, it still publishes its load, so that falls
	idle := run.all_after('C.service_wait(0, if left > 100000 { u32(100) }')
	assert idle.contains('sched.account(0, C.board_now_us())') && idle.contains('C.load_pub_slot(3, ')
	assert !run.contains('_tx_thread_sleep')
	assert glue.contains(stack_global('pack', 4096))
	// its semaphore exists before any thread that could wake it
	assert (glue.index('C.service_init(1)') or { panic(glue) }) < (glue.index('= C._tx_thread_create(') or { glue.index('\tC._tx_thread_create(') or { panic(glue) } })
	// a service may take longer than a tick: that is no overrun, on its thread alone
	assert !run.contains('mark_overrun')
	assert sg_body(glue, 'run_ctrl_slow').contains('mark_overrun')
}

// The load of a service leaves out every thread that preempted it, each counted once
fn test_a_services_load_is_its_own() {
	code, output, glue, _ := sg_generate('load')
	assert code == 0, output
	assert glue.contains('fn preempt_clock_pack() u32 {\n\treturn C.thread_exec_us(0x7)\n}')
	assert sg_body(glue, 'run_pack').contains('sched.run_profiled_excl(trace_clock, preempt_clock_pack)')
	// load_fast (11) is preempted by none, load_mid (12) by it, ctrl_slow (13) by both
	assert !sg_body(glue, 'run_load_fast').contains('above0')
	assert sg_body(glue, 'run_load_mid').contains('above0 := C.thread_exec_us(0x1)')
	assert sg_body(glue, 'run_ctrl_slow').contains('above0 := C.thread_exec_us(0x3)')
}

const sg_doip = '
[nvm]
min_write_ms   = 1000
sector_records = 4096

[uds.services]
"0x10" = {}
"0x11" = { sessions = ["extended"], security = 1 }
"0x22" = {}
"0x27" = {}
"0x2E" = {}
"0x3E" = {}

[isotp]
bus   = "can0"
rx_id = 0x7B0
tx_id = 0x7B8

[[did]]
id    = 0xF190
ascii = "BLOBLYH735THREADX"

[doip]
address         = "192.168.0.50"
logical_address = 0x07B0
'

// The network's threads sit under the FBs (at 13 here) and above a service, which computes as long as
// it likes: a tester's connection does not wait for it
fn test_the_network_preempts_a_service() {
	// the fixture's [trace] has no thread id left for the network's three
	off := 'enabled        = true'
	code, output, glue, _ := sg_generate_with('doip', {
		off: 'enabled        = false'
	}, sg_doip)
	assert code == 0, output
	assert glue.contains('u32(14)') && !glue.contains('u32(21)'), 'the network is placed under the service'
	bad, why, _, _ := sg_generate_with('doip_low', {
		off:             'enabled        = false'
		'priority = 20': 'priority = 15'
	}, sg_doip)
	assert bad != 0 && why.contains('the [doip] threads (15) must preempt it'), why
}

// a received signal of one word is a plain load, which an fb and a service may both read
fn test_a_received_word_is_read_by_an_fb_and_a_service() {
	code, why, glue, _ := sg_generate_with('two_readers', {
		'to     = "app"\nqueue  = 8': 'to     = "app"'
		'["PackState", "LoadCmd"]':   '["PackState", "LoadCmd", "Command"]'
	}, '')
	assert code == 0, why
	assert glue.count(', &command_a, &command_b)') == 2, glue
}

// a node with no comm thread declares what its threads publish their load by
fn test_a_node_without_a_comm_thread_runs_a_service() {
	mut src := os.read_file(os.join_path(@DIR, 'testdata', 'eth_node.toml')) or { panic(err) }
	main_thread := '  name     = "app_main"\n  priority = 10\n'
	assert src.contains(main_thread)
	src = src.replace_once(main_thread, main_thread + '\n  [[partition.thread]]\n  name     = "tidy"\n  priority = 20\n')
	src += '\n[[service]]\nname    = "Tidy"\nthread  = "tidy"\nwait_ms = 1000\ndeadline_ms = 1000\n'
	tmp := os.join_path(os.temp_dir(), 'service_gen_nocomm_${os.getpid()}')
	defer {
		os.rmdir_all(tmp) or {}
	}
	os.mkdir_all(tmp) or { panic(err) }
	ecu := os.join_path(tmp, 'ecu.toml')
	os.write_file(ecu, src) or { panic(err) }
	glue := os.join_path(tmp, 'gen.v')
	r := os.exec([sg_bin, ecu, os.join_path(sg_fixture, 'bus.dbc'), os.join_path(tmp, 'sig.v'),
		os.join_path(tmp, 'ports.v'), glue, os.join_path(tmp, 'manifest.csv')])
	assert r.exit_code == 0, r.output
	text := os.read_file(glue) or { panic(err) }
	assert !text.contains('comm_thread_entry')
	assert text.count('fn C.load_pub_slot(') == 1 && text.contains('\tC.load_pub_slot(1, ')
}

// a value kept across a reset is in a service's cell before any thread runs, whatever its priority
fn test_a_restored_signal_reaches_a_service_before_it_runs() {
	code, out, glue, _ := sg_generate_with('restored', {
		'name     = "load_mid"\n  priority = 12':          'name     = "load_mid"\n  priority = 19'
		'thread    = "load_mid"':                          'thread    = "load_fast"'
		'name   = "PackState"\nfields = { done = "u32" }': 'name   = "PackState"\nfields = { done = "u32" }\nretain = true'
		'["PackState", "LoadCmd"]':                        '["LoadCmd"]'
	}, '\n[[service]]\nname    = "Tally"\nthread  = "load_mid"\nwait_ms = 50\ndeadline_ms = 1000\nreads   = ["PackState"]\n')
	assert code == 0, out
	boot := sg_body(glue, 'boot')
	pubd := boot.index('C.iocb_pub(0, &st.cell_pack_state)') or { -1 }
	run := boot.index('C._tx_initialize_kernel_enter()') or { -1 }
	assert pubd >= 0 && pubd < run, boot
	tally := glue.all_after('fn handler_app_tally_on_wake(').all_before('\n}\n')
	assert tally.contains('C.iocb_get(0, &inp.pack_state)'), tally
}

// the wake cells and load slots are counted in three places: the check, ThreadX's and the host's
fn test_the_counts_agree() {
	read := fn (path string) string {
		return os.read_file(os.join_path(sg_root, path)) or { panic(err) }
	}
	assert read('boards/common/service.c').contains('#define SERVICE_N ${ecumodel.service_max}')
	assert read('osal/osal_native.h').contains('#define BLOB_SERVICE_N ${ecumodel.service_max}')
	slots := read('boards/common/comm_glue.c').all_after('#define LOAD_SLOTS ').all_before(' ')
	assert read('boards/common/service.c').contains('#define THREAD_SLOTS ${slots} ')
}

// two services with a pool between them, in the image's own memory
const sg_pool = '
[[service]]
name    = "Sender"
thread  = "load_mid"
wait_ms = 50
deadline_ms = 1000

[[bulk]]
name     = "log"
producer = "pack"
consumer = "load_mid"
bufsz    = 512
nbuf     = 2
'

// an image has four application threads: load_mid's FB moves to load_fast, and the service takes it
const sg_pool_edits = {
	'name     = "load_mid"\n  priority = 12': 'name     = "load_mid"\n  priority = 21'
	'thread    = "load_mid"':                 'thread    = "load_fast"'
}

fn test_two_services_pass_blocks() {
	code, output, glue, ports := sg_generate_with('pool', sg_pool_edits, sg_pool)
	assert code == 0, output
	// each end has the type of its side, and only a service gets one
	assert ports.contains('pub struct PackerPools {\npub mut:') && ports.contains('\tlog bulk.Tx')
	assert ports.contains('pub struct SenderPools {\npub mut:') && ports.contains('\tlog bulk.Rx')
	assert ports.count('Pools {') == 2
	assert glue.contains('g_appmem_pack.packer.on_wake(p.inp, mut p.outp, mut g_appmem_pack.pools_packer)'), glue
	// each thread takes its end at its entry; the producer's sets the pool up first
	tx, rx := sg_body(glue, 'run_pack'), sg_body(glue, 'run_load_mid')
	assert tx.contains('bulk.init(bulk_log_ptr(), u32(2), u32(512))\n\tst.end_log.attach(bulk_log_ptr(), u32(2), u32(512), bulk_wake, 1)')
	assert rx.contains('st.end_log.attach(bulk_log_ptr(), u32(2), u32(512), bulk_wake, 0)') && !rx.contains('bulk.init')
	// the end is the platform's: the service has its number, given once its memory is this thread's
	assert glue.all_after('struct Thread_pack_state {').all_before('\n}').contains('\tend_log bulk.TxEnd')
	assert glue.all_after('struct App_pack {').all_before('\n}').contains('\tpools_packer ports.PackerPools')
	assert tx.all_after('C.app_bind(').contains('\tg_appmem_pack.pools_packer.log = g_st_pack.end_log.open(0)'), tx
	assert rx.all_after('C.app_bind(').contains('\tg_appmem_load_mid.pools_sender.log = g_st_load_mid.end_log.open(1)'), rx
	// a buffer that moved is a reason to run, beside the queue, and wakes the other side
	assert tx.contains('for !evq.pending(evq_off_command, 8) && !st.end_log.pending() {'), tx
	assert rx.contains('for !st.end_log.pending() {'), rx
	assert glue.contains('fn bulk_wake(id int) {\n\tC.service_wake(id)\n}')
	// no function moves a buffer past the service that holds the end
	for f in ['init', 'loan', 'publish', 'take', 'release', 'buf'] {
		assert !glue.contains('fn bulk_log_${f}('), f
	}
}

// the partition at the other end is platform code: it keeps its functions, which wake the service
fn test_platform_code_passes_blocks_to_a_service() {
	mut edits := sg_pool_edits.clone()
	edits['producer = "pack"'] = 'producer = "app"'
	code, output, glue, ports := sg_generate_with('pool_platform', edits, sg_pool)
	assert code == 0, output
	assert !ports.contains('PackerPools') && ports.contains('SenderPools')
	publish := glue.all_after('pub fn bulk_log_publish(').all_before('\n}\n')
	assert publish.contains('C.service_wake(1)\n\treturn true')
	assert glue.contains('pub fn bulk_log_loan(') && !glue.contains('pub fn bulk_log_take(')
	assert sg_body(glue, 'run_load_mid').contains('st.end_log.attach(bulk_log_ptr(), u32(2), u32(512), unsafe { nil }, 0)')
	assert !glue.contains('fn bulk_wake(')
}

// the partition at the other end is another image: its core rings when it moved a buffer, and the
// ring wakes whatever holds an end here
fn test_the_other_cores_doorbell_wakes_the_service() {
	mut edits := sg_pool_edits.clone()
	edits['producer = "pack"'] = 'producer = "sat"'
	sat := '
[[partition]]
name  = "sat"
core  = 1
image = "../sat"

  [[partition.thread]]
  name     = "sat_main"
  priority = 11
'
	code, output, glue, _ := sg_generate_with('pool_doorbell', edits, sg_pool + sat)
	assert code == 0, output
	rung := glue.all_after('fn xcore_doorbell_rung() {').all_before('\n}\n')
	assert rung == '\n\tC.service_wake(1) // Sender', rung
	assert glue.contains("@[export: 'xcore_doorbell_rung']")
	// it can be rung before the satellite runs, and interrupts once the wake cells are there
	boot := sg_body(glue, 'boot')
	assert boot.index('C.xcore_doorbell_open()') or { 99999 } < boot.index('C.xcore_clocks_ready()') or { -1 }
	define := glue.all_after('fn tx_application_define(').all_before('\n}\n')
	assert define.index('C.service_init(') or { 99999 } < define.index('C.xcore_doorbell_arm()') or { -1 }, define
}

// a pool within one image needs none
fn test_a_pool_within_the_image_has_no_doorbell() {
	code, output, glue, _ := sg_generate_with('pool_no_doorbell', sg_pool_edits, sg_pool)
	assert code == 0, output
	assert !glue.contains('doorbell')
}

// platform code that takes: a release wakes the producing service, and so does a take that gave a
// buffer back itself because its length was wrong
fn test_a_service_passes_blocks_to_platform_code() {
	mut edits := sg_pool_edits.clone()
	edits['consumer = "load_mid"'] = 'consumer = "app"'
	code, output, glue, _ := sg_generate_with('pool_platform_rx', edits, sg_pool)
	assert code == 0, output
	take := glue.all_after('pub fn bulk_log_take(').all_before('\n}\n')
	assert take.contains('if bulk.released(bulk_log_ptr()) != was {\n\t\tC.service_wake(0)\n\t}\n\treturn idx'), take
	assert glue.all_after('pub fn bulk_log_release(').all_before('\n}\n').contains('C.service_wake(0)')
}
