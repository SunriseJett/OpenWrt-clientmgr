'use strict';

import { eq, ok, done } from 't';
import { ruleset, teardown } from 'clientmgr.firewall';

// Exact empty ruleset match from plan
eq(
	ruleset([]),
	"table inet clientmgr {}\ndelete table inet clientmgr\ntable inet clientmgr {\n\tset blocked {\n\t\ttype ether_addr\n\t}\n\tchain pre {\n\t\ttype filter hook prerouting priority -300; policy accept;\n\t\tether saddr @blocked drop\n\t}\n}\n",
	'empty blocked list omits elements'
);

// Single blocked MAC
let rs1 = ruleset(['02:00:00:00:00:02']);
ok(index(rs1, 'elements = { 02:00:00:00:00:02 }') >= 0, 'single blocked MAC included in elements');
ok(index(rs1, 'table inet clientmgr {}\ndelete table inet clientmgr\n') == 0, 'idempotent table recreate header');

// Multiple MACs: normalization, deduplication, and invalid/unsafe string rejection
let rs2 = ruleset([
	'AA-BB-CC-DD-EE-01',
	'aa:bb:cc:dd:ee:01',
	'0200.0000.0003',
	'00:00:00:00:00:00',
	'01:00:5e:00:00:01',
	"'; drop table inet fw4; #"
]);
ok(index(rs2, 'elements = { aa:bb:cc:dd:ee:01, 02:00:00:00:00:03 }') >= 0, 'normalizes, deduplicates, and filters invalid MACs');
eq(index(rs2, 'fw4'), -1, 'never interpolates unsafe strings');

// Teardown
eq(
	teardown(),
	"table inet clientmgr {}\ndelete table inet clientmgr\n",
	'teardown emits idempotent delete'
);

done();
