// trace — BUILD/CI tool (heap is fine here). Reads requirements/*.toml plus the
// verification links — inline `@verifies REQ-...` tags in tests, and
// requirements/verifications.toml for analysis (a command to run) and review
// (a sign-off) — and writes docs/traceability.md: per-requirement coverage and a
// per-context matrix. Requirements carry NO pointer to code or tests; the
// verification declares what it covers.
//
//   make tool-trace   # built once by tools/tools.mk, rebuilt when its sources change
//   bin/.tool-trace           # write docs/traceability.md
//   bin/.tool-trace --check   # also exit nonzero on a FAILED requirement, an agreed one not
//                             # verified, or a gap requirements/gaps.toml does not record
//   ... --results <file>      # what `v test` printed for this tree: a test file that passed there
//                             # is not run again
module main

import os
import os.cmdline
import toml

struct Req {
	id      string
	title   string
	status  string // authoring lifecycle: draft | agreed
	method  string
	asil    string
	derives string
}

struct Verif {
	method  string
	source  string
	context string
	result  string // pass | fail | pending | approved
}

fn s(m map[string]toml.Any, k string) string {
	return (m[k] or { toml.Any('') }).string()
}

fn arr(a toml.Any) []toml.Any {
	return a.array()
}

// results_in reads the files' results out of what `v test` printed: a file's OK or SKIP line is a
// pass, its FAIL line a failure whatever another line says. A file with no line is not in the map.
fn results_in(out string, files []string) map[string]string {
	mut res := map[string]string{}
	// the runner names a file by its whole path or by the one it was given
	paths := files.map(os.real_path(it))
	for ln in out.split_into_lines() {
		t := ln.trim_space()
		word := t.all_before(' ')
		if word !in ['OK', 'SKIP', 'FAIL'] {
			continue
		}
		for i, f in files {
			if t.ends_with(' ${paths[i]}') || t.ends_with(' ${f}') {
				if word == 'FAIL' {
					res[f] = 'fail'
				} else if f !in res {
					res[f] = 'pass'
				}
			}
		}
	}
	return res
}

// v_test_results is each V test file's result. A file that passed in `log`, the saved output of
// earlier `v test` runs of this same tree, is not run again; the others are run here, in one
// `v test`, and one of them with no line is a failure. The SAME V that runs this generator (@VEXE),
// so `make V=/path/to/v trace` stays consistent; -enable-globals because some deterministic unit
// tests record call order in a test-only global.
fn v_test_results(files []string, log string) map[string]string {
	mut res := results_in(log, files)
	rest := files.filter(res[it] != 'pass')
	println('trace: ${files.len - rest.len} of ${files.len} V test files passed in the log, running ${rest.len}')
	if rest.len == 0 {
		return res
	}
	// the runner hides its OK lines under CI unless told not to, and a file with no line fails
	os.setenv('VTEST_HIDE_OK', '0', true)
	out := os.exec([@VEXE, '-cc', 'cc', '-nocache', '-enable-globals', 'test', ...rest]).output
	now := results_in(out, rest)
	for f in rest {
		res[f] = now[f] or { 'fail' }
	}
	return res
}

fn main() {
	check_mode := '--check' in os.args
	log_file := cmdline.option(os.args, '--results', '')
	log := if log_file == '' {
		''
	} else {
		os.read_file(log_file) or {
			eprintln('trace: cannot read the test results: ${err}')
			exit(1)
		}
	}

	// 1) requirements
	mut bad_method := false
	mut reqs := []Req{}
	mut rfiles := os.walk_ext('requirements', '.toml')
	rfiles.sort()
	for f in rfiles {
		if os.file_name(f) in ['verifications.toml', os.file_name(gaps_file)] {
			continue
		}
		doc := toml.parse_file(f) or { panic('parse ${f}: ${err}') }
		for e in arr(doc.value('req')) {
			m := e.as_map()
			if s(m, 'id') == '' {
				continue
			}
			// The METHOD VOCABULARY is closed: test | analysis | review
			// (requirements/README.md — "every requirement declares ONE method" and
			// fulfilment means THAT method's evidence is green). Nothing validated it, so
			// REQ-IO-025 sat on method = "bench", the only requirement in the tree with a value
			// outside the vocabulary — and a check linked
			// to it would have marked it verified on evidence of a method the taxonomy does
			// not have. A typo in this field is silent everywhere else, so refuse it here.
			meth := s(m, 'method')
			if meth !in ['test', 'analysis', 'review'] {
				eprintln('trace: requirement ${s(m, 'id')}: method "${meth}" is not one of test|analysis|review (requirements/README.md)')
				bad_method = true
			}
			reqs << Req{
				id:      s(m, 'id')
				title:   s(m, 'title')
				status:  s(m, 'status')
				method:  meth
				asil:    s(m, 'asil')
				derives: s(m, 'derives')
			}
		}
	}

	mut vmap := map[string][]Verif{}
	mut ctxset := map[string]bool{}

	// METHOD VALIDATION FIRST, side-effect free, BEFORE anything is executed. This gate used to sit
	// after the verifications were parsed — but parsing them RUNS every [[check]] command, so under
	// BLOB_HWTEST a metadata typo would build and flash every configured hardware target and only
	// then refuse to write the table. Read the methods, abort, then do the work (codex on #280).
	if os.exists('requirements/verifications.toml') {
		vdoc := toml.parse_file('requirements/verifications.toml') or { panic(err) }
		for c in arr(vdoc.value('check')) {
			m := c.as_map()
			mut meth := s(m, 'method')
			if meth == '' {
				meth = 'analysis'
			}
			// A [[check]] RUNS A COMMAND, so it is `test` or `analysis` evidence and never
			// `review`: review evidence is a logged human approval, and accepting it here let a
			// green exit status mark a review-method requirement verified with no approved_by.
			if meth !in ['test', 'analysis'] {
				eprintln('trace: check "${s(m, 'id')}": method "${meth}" — a [[check]] runs a command, so it is `test` or `analysis` evidence; a review is a signed-off [[review]] entry, not a command')
				bad_method = true
			}
		}
		for r in arr(vdoc.value('review')) {
			m := r.as_map()
			// A [[review]] produces method `review` by construction, so any other value is a lie
			// rather than merely an unknown one.
			if rm := m['method'] {
				if rm.string() != 'review' {
					eprintln('trace: review "${s(m, 'id')}": method "${rm.string()}" — a [[review]] entry is evidence of method `review` by construction; drop the key or make it a [[check]]')
					bad_method = true
				}
			}
		}
	}
	if bad_method {
		eprintln('trace: refusing to build traceability with an unknown verification method (nothing was run)')
		exit(1)
	}

	// 2a) inline @verifies tags in tests
	mut tfiles := os.walk_ext('examples', '.lua')
	tfiles << os.walk_ext('examples', '.py').filter(os.file_name(it).starts_with('test_'))
	// examples too: they carry V e2e tests (e.g. io) beside their lua and python ones
	for dir in ['comm', 'loom', 'osal', 'driver', 'ecu', 'wdg', 'boot', 'nvm', 'bcrypto', 'tools',
		'examples'] {
		for f in os.walk_ext(dir, '.v') {
			if f.ends_with('_test.v') {
				tfiles << f
			}
		}
	}
	// the ids each file verifies, then the V files' results, from the runs CI has already made of
	// them or ONE parallel run here (#409)
	mut file_ids := map[string][]string{}
	for f in tfiles {
		lines := os.read_lines(f) or { continue }
		mut ids := []string{}
		for ln in lines {
			if !ln.contains('@verifies') {
				continue
			}
			for raw in ln.replace(',', ' ').replace('\t', ' ').split(' ') {
				id := raw.trim('.;)(*/"\' \t') // the quotes: a python docstring's
				if id.starts_with('REQ-') || id.starts_with('SYS-REQ-') {
					ids << id
				}
			}
		}
		if ids.len > 0 {
			file_ids[f] = ids
		}
	}
	v_results := v_test_results(tfiles.filter(it in file_ids && it.ends_with('.v')), log)
	for f in tfiles {
		ids := file_ids[f] or { continue }
		is_v := f.ends_with('.v')
		// V unit tests run here for a live result; lua and python integration tests need the
		// vcan + blobly_net harness, so they stay linked (pending) until run.
		ctx := if is_v { 'host/unit' } else { 'host/SocketCAN' }
		result := if is_v { v_results[f] or { 'fail' } } else { 'pending' }
		ctxset[ctx] = true
		for id in ids {
			vmap[id] << Verif{
				method:  'test'
				source:  os.file_name(f)
				context: ctx
				result:  result
			}
		}
	}

	// 2b) analysis (run a command) + review (sign-off)
	if os.exists('requirements/verifications.toml') {
		doc := toml.parse_file('requirements/verifications.toml') or { panic(err) }
		for c in arr(doc.value('check')) {
			m := c.as_map()
			ctx := s(m, 'context')
			cmd := s(m, 'command')
			// method defaults to 'analysis'; an on-target check declares method='test'.
			mut meth := s(m, 'method')
			if meth == '' {
				meth = 'analysis'
			}
			// skip_exit (opt-in, per check): the exit code that means "not run" -> pending,
			// e.g. an on-target test with no board attached. NOT global: `make lint` exits 2
			// on a real invariant violation, which must stay 'fail' (GNU make: 2 = errors).
			skip_code := int((m['skip_exit'] or { toml.Any(-1) }).int())
			mut result := 'pending'
			if cmd != '' {
				// a check's `command` is a shell line (quoting, sh -c, env tests)
				ec := os.exec(['sh', '-c', cmd]).exit_code
				result = if ec == 0 { 'pass' } else if ec == skip_code { 'pending' } else { 'fail' }
			}
			ctxset[ctx] = true
			for v in arr(m['verifies'] or { toml.Any([]toml.Any{}) }) {
				vmap[v.string()] << Verif{
					method:  meth
					source:  s(m, 'id')
					context: ctx
					result:  result
				}
			}
		}
		for r in arr(doc.value('review')) {
			m := r.as_map()
			ctx := s(m, 'context')
			result := if s(m, 'approved_by') != '' { 'approved' } else { 'pending' }
			ctxset[ctx] = true
			for v in arr(m['verifies'] or { toml.Any([]toml.Any{}) }) {
				vmap[v.string()] << Verif{
					method:  'review'
					source:  s(m, 'id')
					context: ctx
					result:  result
				}
			}
		}
	}

	mut contexts := ctxset.keys()
	contexts.sort()

	// 3) direct coverage status per requirement
	// A requirement is verified only when EVERY linked verification has passed; a
	// single pending (unrun lua or python / unapproved review) one keeps it covered, and any
	// failure makes it failed. (Per-context coverage still shows in the matrix.)
	direct := fn (vs []Verif) string {
		if vs.len == 0 {
			return 'uncovered'
		}
		mut all_pass := true
		for v in vs {
			if v.result == 'fail' {
				return 'failed'
			}
			if v.result != 'pass' && v.result != 'approved' {
				all_pass = false
			}
		}
		return if all_pass { 'verified' } else { 'covered' }
	}
	mut st := map[string]string{}
	for r in reqs {
		st[r.id] = direct(vmap[r.id] or { []Verif{} })
	}

	// derivation rollup (the ISO 26262 chain): a requirement with no direct pass is
	// 'verified' once every requirement that derives from it is verified. Track those
	// as `derived` so the report shows how they were met.
	mut children := map[string][]string{}
	for r in reqs {
		if r.derives != '' {
			children[r.derives] << r.id
		}
	}
	mut derived := map[string]bool{}
	for {
		mut changed := false
		for r in reqs {
			if st[r.id] == 'verified' || st[r.id] == 'failed' {
				continue
			}
			ch := children[r.id] or { []string{} }
			if ch.len == 0 {
				continue
			}
			mut all := true
			for c in ch {
				if st[c] != 'verified' {
					all = false
					break
				}
			}
			if all {
				st[r.id] = 'verified'
				derived[r.id] = true
				changed = true
			}
		}
		if !changed {
			break
		}
	}

	mut n_verified := 0
	mut n_covered := 0
	mut n_uncovered := 0
	mut n_failed := 0
	for r in reqs {
		match st[r.id] {
			'verified' { n_verified++ }
			'covered' { n_covered++ }
			'failed' { n_failed++ }
			else { n_uncovered++ }
		}
	}

	// 4) emit docs/traceability.md
	mut b := []string{}
	b << '<!-- Generated by tools/trace from requirements/*.toml — DO NOT EDIT. -->'
	b << '# Requirement traceability'
	b << ''
	b << 'Generated from `requirements/*.toml` + verification links. See'
	b << '`requirements/README.md` for the method.'
	b << ''
	b << '| total | verified | covered (pending) | uncovered | failed |'
	b << '|---|---|---|---|---|'
	b << '| ${reqs.len} | ${n_verified} | ${n_covered} | ${n_uncovered} | ${n_failed} |'
	b << ''
	b << '- **verified** — a linked verification passed.  **covered** — linked but no pass recorded in this run.'
	b << '- **uncovered** — no verification linked (a gap).  **failed** — a linked verification ran and failed.'
	b << ''
	b << '## Requirements'
	b << ''
	b << '| req | asil | method | status | verifications |'
	b << '|---|---|---|---|---|'
	for r in reqs {
		vs := vmap[r.id] or { []Verif{} }
		mut srcs := []string{}
		for v in vs {
			srcs << '${v.source} (${v.result})'
		}
		// Sort: verifications are collected by walking the source tree (os.walk_ext), whose order
		// differs between machines, so the same repo rendered the same evidence in a different
		// ORDER here and this generated file churned in git for no semantic reason. It is checked
		// in, so its output has to be a function of the inputs only. (Caught by CI diffing the
		// regenerated file: identical counts, reordered rows.)
		srcs.sort()
		mut joined := if srcs.len > 0 { srcs.join(', ') } else { '—' }
		if derived[r.id] {
			joined = '↳ derived (all children verified)'
		}
		b << '| ${r.id} | ${r.asil} | ${r.method} | ${st[r.id]} | ${joined} |'
	}
	b << ''
	b << '## Matrix — requirement × execution context'
	b << ''
	mut hdr := '| req |'
	mut sep := '|---|'
	for c in contexts {
		hdr += ' ${c} |'
		sep += '---|'
	}
	b << hdr
	b << sep
	for r in reqs {
		mut row := '| ${r.id} |'
		vs := vmap[r.id] or { []Verif{} }
		for c in contexts {
			mut cell := ' |'
			mut pass := false
			mut fail := false
			mut pend := false
			for v in vs {
				if v.context != c {
					continue
				}
				if v.result == 'fail' {
					fail = true
				} else if v.result == 'pass' || v.result == 'approved' {
					pass = true
				} else {
					pend = true
				}
			}
			if fail {
				cell = ' ✗ |'
			} else if pass {
				cell = ' ✓ |'
			} else if pend {
				cell = ' · |'
			}
			row += cell
		}
		b << row
	}
	b << ''

	os.write_file('docs/traceability.md', b.join('\n')) or { panic(err) }
	println('trace: ${reqs.len} reqs — ${n_verified} verified, ${n_covered} covered, ${n_uncovered} uncovered, ${n_failed} failed -> docs/traceability.md')

	if check_mode {
		mut n_gap := 0
		for r in reqs {
			// Only `agreed` requirements are gated (draft = work in progress, exempt).
			// An agreed requirement must be `verified`; failed / covered (pending) /
			// uncovered all count as an unmet gate.
			if r.status == 'agreed' && st[r.id] != 'verified' {
				eprintln('trace-check: agreed but ${st[r.id]} — ${r.id}')
				n_gap++
			}
		}
		if n_gap > 0 {
			eprintln('trace-check: ${n_gap} agreed requirement(s) not verified')
		}
		ratchet := gap_ratchet(reqs, st)
		for l in ratchet {
			eprintln('trace-check: ${l}')
		}
		if n_gap > 0 || ratchet.len > 0 {
			exit(1)
		}
	}
}

const gaps_file = 'requirements/gaps.toml'

// gap_ratchet compares the requirements' gaps with the ones requirements/gaps.toml records —
// `uncovered` (no verification linked) and `asil_unverified` (above QM and not verified) — and
// names every difference: a new gap must be recorded there, so it is seen in review, and a
// closed one must be struck, so it cannot reopen unseen. Neither list is held to shrink; each
// change to it is an edit in the diff. A missing key is an empty list.
fn gap_ratchet(reqs []Req, st map[string]string) []string {
	doc := toml.parse_file(gaps_file) or { return ['cannot read ${gaps_file}: ${err}'] }
	mut out := []string{}
	mut uncovered := []string{}
	mut asil := []string{}
	for r in reqs {
		if st[r.id] == 'uncovered' {
			uncovered << r.id
		}
		if r.asil.trim_space().to_upper() in ['A', 'B', 'C', 'D'] && st[r.id] != 'verified' {
			asil << r.id
		}
	}
	for key, now in {
		'uncovered':       uncovered
		'asil_unverified': asil
	} {
		val := doc.value(key)
		listed := if val is toml.Null { []string{} } else { arr(val).map(it.string()) }
		for id in now {
			if id !in listed {
				out << '${id}: a new gap (${key}) — link a verification, or add it to ${key} in ${gaps_file}'
			}
		}
		for id in listed {
			if id !in now {
				out << '${id}: no longer a gap (${key}) — remove it from ${key} in ${gaps_file}'
			}
		}
	}
	return out
}
