import test from 'node:test';
import assert from 'node:assert/strict';
import { handleAccessories } from '../../lib/handlers/homekit.js';

test('targeted lock action requires all selectors and issues one read-only command', async () => {
  const calls = [];
  const failed = { refreshed: false, read_attempted: 1, read_succeeded: 0 };
  const send = async (...args) => { calls.push(args); return failed; };
  for (const missing of ['accessory_id', 'home_id', 'service_id']) {
    const args = { action: 'get_lock_state', accessory_id: 'a', home_id: 'h', service_id: 's' };
    delete args[missing];
    await assert.rejects(handleAccessories(args, send), new RegExp(missing));
  }
  assert.equal(calls.length, 0);
  assert.equal(await handleAccessories({ action: 'get_lock_state', accessory_id: 'a', home_id: 'h', service_id: 's' }, send), failed);
  assert.deepEqual(calls, [['get_lock_state', { id: 'a', home_id: 'h', service_id: 's' }]]);
});
