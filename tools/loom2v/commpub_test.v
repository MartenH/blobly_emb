module main

import toml

// [uds] engaged: the comm thread publishes the passes the diagnostic server is engaged, counted,
// beside NM's tick; an FB reads its one field; refused without a diagnostic server
fn test_engaged_is_published_and_read() {
	mut m := Model{}
	m.uds.engaged = 'DiagEngaged'
	si := SigInfo{
		name:   'DiagEngaged'
		local:  true
		fields: [SigField{'passes', 'u32'}]
	}
	m.sig_of['DiagEngaged'] = si
	reader := FbRW{
		name:  'Master'
		part:  'app'
		reads: ['DiagEngaged']
	}
	pb := comm_pubs(m)[0]
	assert pb.section == 'uds' && pb.key == 'engaged'
	assert comm_pub_refusal(m, pb, [reader], PartMap{}) or { '' }.contains('needs the diagnostic server')
	assert diag_engaged_pub(m, 4) == []string{}
	m.isotp_conns = [IsotpConn{}]
	assert comm_pub_refusal(m, pb, [reader], PartMap{}) == none
	assert diag_engaged_pub(m, 4) == ['\t\tC.ioc_pub(4, g_diag.count_engaged(), 0) // [uds] engaged: DiagEngaged']
	assert diag_engaged_pub(m, -1) == []string{}
	rd := comm_pub_read(si, pb, 4).join('\n')
	assert rd.contains('C.ioc_get(4, &diag_engaged_a, &diag_engaged_b) // [uds] engaged')
	assert rd.contains('inp.diag_engaged.passes = diag_engaged_a')
	m.sig_of['DiagEngaged'] = SigInfo{
		...si
		fields: [SigField{'a', 'u32'}, SigField{'b', 'u32'}]
	}
	assert comm_pub_refusal(m, pb, [reader], PartMap{}) or { '' }.contains('one u32 field')
	doc := toml.parse_text('[uds]\nengaged = "DiagEngaged"\n') or { panic(err) }
	assert parse_uds(doc).engaged == 'DiagEngaged'
}
