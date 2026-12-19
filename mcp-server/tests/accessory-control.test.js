import assert from 'node:assert/strict';
import test from 'node:test';
import { handleAccessories } from '../../lib/handlers/homekit.js';
import { tools } from '../../lib/schemas.js';

test('accessory control advertises and forwards a boolean preview flag', async () => {
  const descriptor = tools.find(tool => tool.name === 'homekit_accessories');
  assert.equal(descriptor.inputSchema.properties.dry_run.type, 'boolean');

  const proposal = { action: 'control', accessory_id: 'Fixture lamp', characteristic: 'power', value: 'true' };
  const calls = [];
  const send = async (command, args) => { calls.push([command, args]); };
  for (const dry_run of ['true', 'false', 1, null]) {
    await assert.rejects(handleAccessories({ ...proposal, dry_run }, send), /must be a boolean/);
  }
  assert.equal(calls.length, 0);

  await handleAccessories({ ...proposal, dry_run: true }, send);
  await handleAccessories({ ...proposal, dry_run: false }, send);
  await handleAccessories(proposal, send);
  const target = { id: 'Fixture lamp', characteristic: 'power', value: 'true' };
  assert.deepEqual(calls, [
    ['preview_control', { ...target, dry_run: true }],
    ['control', { ...target, dry_run: false }],
    ['control', target],
  ]);
});

test('accessory preview never falls back to the legacy write command', async () => {
  const calls = [];
  const legacySend = async (command) => {
    calls.push(command);
    if (command !== 'control') throw new Error('Unknown command');
  };
  await assert.rejects(handleAccessories({
    action: 'control', accessory_id: 'Fixture lamp', characteristic: 'power', value: 'true', dry_run: true,
  }, legacySend), /Unknown command/);
  assert.deepEqual(calls, ['preview_control']);
});
