let passed = 0;
let failed = 0;

export function eq(actual, expected, msg) {
	let a = sprintf('%J', actual);
	let e = sprintf('%J', expected);
	if (a === e) {
		passed++;
		return true;
	}
	failed++;
	warn(sprintf('FAIL: %s\n  actual:   %s\n  expected: %s\n', msg ?? '(eq)', a, e));
	return false;
};

export function ok(cond, msg) {
	if (cond) {
		passed++;
		return true;
	}
	failed++;
	warn(sprintf('FAIL: %s\n  actual:   %J\n', msg ?? '(ok)', cond));
	return false;
};

export function done() {
	print(sprintf('%d passed, %d failed\n', passed, failed));
	if (failed > 0)
		exit(1);
};

export default { eq, ok, done };
