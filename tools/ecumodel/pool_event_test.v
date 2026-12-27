module ecumodel

import toml

// Events that carry the blocks of a pool: what a configuration may say.
// @verifies REQ-NET-024

const pe_head = '
[[partition]]
name = "app"
core = 0
  [[partition.thread]]
  name     = "app_main"
  priority = 10
  [[partition.thread]]
  name     = "relay"
  priority = 20

[bus.eth0]
kind      = "eth"
interface = "192.168.0.50"
core      = 0

[someip]
bus     = "eth0"
service = 0x0100
version = 1
port    = 30490
peer    = "192.168.0.10:30490"

[[service]]
name    = "Relay"
thread  = "relay"
wait_ms = 100
deadline_ms = 1000
'

const pe_out = '
[[bulk]]
name     = "blocks_out"
producer = "relay"
consumer = "eth0"
bufsz    = 1408
nbuf     = 4

[[frame]]
name = "BlockOut"
bus  = "eth0"
id   = 0x8006
pool = "blocks_out"
'

const pe_in = '
[[bulk]]
name     = "blocks_in"
producer = "eth0"
consumer = "relay"
bufsz    = 256
nbuf     = 4

[[frame]]
name  = "BlockIn"
bus   = "eth0"
id    = 0x8013
group = "239.77.0.1:30490"
peer  = "192.168.0.11:30491"
pool  = "blocks_in"
'

fn errs_of(text string) []string {
	doc := toml.parse_text(text) or { panic('bad test toml: ${err}') }
	return validate(doc)
}

fn test_pool_events_both_ways() {
	assert errs_of(pe_head + pe_out) == []
	assert errs_of(pe_head + pe_in) == []
	assert errs_of(pe_head + pe_out + pe_in) == []
}

fn test_pool_event_refusals() {
	for what, cfg in {
		'but no [[bulk]] of that name has bus "eth0" at': pe_out.replace('pool = "blocks_out"', 'pool = "ghost"')
		'takes no `signals`':                             pe_out + 'signals = ["X"]\n'
		'takes no `tx`':                                  pe_out + 'tx = { mode = "event" }\n'
		'takes no `rx`':                                  pe_in + 'rx = { timeout_ms = 100 }\n'
		'takes no `e2e`':                                 pe_out + 'e2e = { data_id = 1 }\n'
		'takes no `secoc`':                               pe_out + 'secoc = { data_id = 1 }\n'
		'sent to its `group`, so it has no `peer`':       pe_out + 'group = "239.77.0.1:30490"\npeer = "192.168.0.11:30491"\n'
		'"app_main" is not one':                          pe_out.replace('producer = "relay"', 'producer = "app_main"')
		'at both ends':                                   pe_out.replace('producer = "relay"', 'producer = "eth0"')
		'(found: BlockOut, Second)':                      pe_out + '[[frame]]\nname = "Second"\nbus = "eth0"\nid = 0x8007\npool = "blocks_out"\n'
		'(found: none)':                                  pe_out.all_before('[[frame]]')
		'bufsz 1440: its buffers travel':                 pe_out.replace('1408', '1440')
		'reuses event id 0x8006':                         pe_out + pe_in.replace('0x8013', '0x8006')
		'is not on an eth bus but declares eth-frame k':  pe_out + '[[frame]]\nname = "OnCan"\nbus = "can0"\npool = "blocks_out"\n'
	} {
		found := errs_of(pe_head + cfg)
		assert found.any(it.contains(what)), '${what}: ${found}'
	}
}
