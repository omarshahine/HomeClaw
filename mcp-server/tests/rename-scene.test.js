import assert from 'node:assert/strict';
import test from 'node:test';
import { handleManage } from '../../lib/handlers/homekit.js';
import { tools } from '../../lib/schemas.js';

function fakeSend() {
  const calls = [];
  const send = async (command, args) => { calls.push([command, args]); return { ok: true }; };
  return { calls, send };
}

test('homekit_manage lists rename_scene as an action', () => {
  const manage = tools.find((tool) => tool.name === 'homekit_manage');
  assert.ok(manage.inputSchema.properties.action.enum.includes('rename_scene'));
});

test('rename_scene requires id and new_name before sending', async () => {
  const { calls, send } = fakeSend();
  await assert.rejects(handleManage({ action: 'rename_scene', new_name: 'Movie Night' }, send), /id is required for rename_scene/);
  await assert.rejects(handleManage({ action: 'rename_scene', id: 'Movie Time' }, send), /new_name is required for rename_scene/);
  await assert.rejects(handleManage({ action: 'rename_scene', id: 'Movie Time', new_name: '' }, send), /new_name is required/);
  assert.deepEqual(calls, []);
});

test('rename_scene sends id, new_name, dry_run and home_id only', async () => {
  const { calls, send } = fakeSend();
  await handleManage({ action: 'rename_scene', id: 'Movie Time', new_name: 'Movie Night' }, send);
  await handleManage(
    { action: 'rename_scene', id: 'ABC-UUID', new_name: 'Movie Night', dry_run: true, home_id: 'Cabin', members: ['x'], service_name: 'y' },
    send,
  );
  assert.deepEqual(calls, [
    ['rename_scene', { id: 'Movie Time', new_name: 'Movie Night', dry_run: false }],
    ['rename_scene', { id: 'ABC-UUID', new_name: 'Movie Night', dry_run: true, home_id: 'Cabin' }],
  ]);
});

test('rename_scene rejects a non-boolean dry_run instead of renaming for real', async () => {
  const { calls, send } = fakeSend();
  await assert.rejects(
    handleManage({ action: 'rename_scene', id: 'Movie Time', new_name: 'Movie Night', dry_run: 'yes' }, send),
    /dry_run must be a boolean/,
  );
  assert.deepEqual(calls, []);
});
