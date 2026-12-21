// OpenClaw tool failure payloads (#120 review). migrate-actions prints its JSON
// report and then exits nonzero when an apply fails or does not verify; the
// tool must still hand that report (rollback, added, removed) to the agent.
// set keeps the machine-readable write outcome on its nonzero exit.
// Every other tool keeps the original { success, error } shape.
//
// Imports the TypeScript source directly (Node strips erasable types).
// Usage: node --test scripts/check-openclaw-failure.test.mjs
import assert from 'node:assert/strict';
import test from 'node:test';

const { TOOLS, cliArguments, failurePayload } = await import('../openclaw/src/index.ts');

function cliError(stdout, stderr = 'Error: migrate-actions: 1 set(s) failed') {
	return Object.assign(new Error('Command failed: homeclaw-cli automations migrate-actions'), { stdout, stderr, code: 1 });
}

const report = {
	mode: 'apply',
	automations: [{ action_sets: [{ rollback: { actions: [{ action_id: 'A' }] }, apply: { status: 'failed', added: ['N'] } }] }],
};

test('opt-in tools keep the JSON report from stdout', () => {
	const payload = failurePayload(cliError(JSON.stringify(report)), true);
	assert.equal(payload.success, false);
	assert.match(payload.error, /stderr: Error: migrate-actions/);
	assert.deepEqual(payload.report, report);
});

test('non-JSON stdout is kept as output', () => {
	const payload = failurePayload(cliError('plain text'), true);
	assert.equal(payload.output, 'plain text');
	assert.equal(payload.report, undefined);
});

test('other tools keep the original shape', () => {
	const payload = failurePayload(cliError(JSON.stringify(report)), false);
	assert.deepEqual(Object.keys(payload).sort(), ['error', 'success']);
});

test('errors without stdout or stderr', () => {
	assert.deepEqual(failurePayload(new Error('boom'), true), { success: false, error: 'boom' });
});

test('only set and migrate_actions opt in', () => {
	const optedIn = TOOLS.filter((tool) => tool.reportOnFailure).map((tool) => tool.name);
	assert.deepEqual(optedIn, ['homekit_set', 'homekit_automations_migrate_actions']);
});

test('migrate_actions builds a single --replace-accessory and rejects separators in names', () => {
	const tool = TOOLS.find((t) => t.name === 'homekit_automations_migrate_actions');
	assert.deepEqual(
		tool.buildArgs({ old_accessory: 'OLD', new_accessories: ['A', 'B'], apply: true }),
		['automations', 'migrate-actions', '--replace-accessory', 'OLD=A,B', '--apply', '--json'],
	);
	assert.throws(() => tool.buildArgs({ old_accessory: 'a=b', new_accessories: ['C'] }), /UUID/);
});

test('set keeps the unconfirmed result distinct from success', () => {
	const report = { success: false, error: 'Write unconfirmed', error_code: 'write_unconfirmed' };
	const payload = failurePayload(cliError(JSON.stringify(report), 'Error: Write unconfirmed'), true);
	assert.equal(payload.success, false);
	assert.equal(payload.report.error_code, 'write_unconfirmed');
});

test('write tools reject dry runs they cannot forward to the CLI', () => {
	const trigger = TOOLS.find((tool) => tool.name === 'homekit_trigger');
	const migrate = TOOLS.find((tool) => tool.name === 'homekit_automations_migrate_actions');
	assert.throws(() => cliArguments(trigger, { scene: 'Fixture', dry_run: true }), /does not support dry_run/);
	assert.throws(() => cliArguments(migrate, { apply: true, dry_run: true }), /does not support dry_run/);
	assert.deepEqual(cliArguments(trigger, { scene: 'Fixture', dry_run: false }), ['trigger', 'Fixture', '--json']);
	for (const tool of TOOLS.filter((tool) => tool.optional)) {
		assert.throws(() => cliArguments(tool, { dry_run: null }), /dry_run must be a boolean/, tool.name);
	}
	const removeScene = TOOLS.find((tool) => tool.name === 'homekit_delete_scene');
	assert.ok(cliArguments(removeScene, { scene: 'Fixture', dry_run: true }).includes('--dry-run'));
});
