import assert from 'node:assert/strict';
import { test } from 'node:test';
import { handleScenes } from '../../lib/handlers/homekit.js';
import { tools } from '../../lib/schemas.js';

test('scene update forwards string values and service selectors unchanged', async () => {
  const actions = [{
    accessory_id: 'light',
    characteristic: 'A18E6902-CFA1-4D37-A10F-0071CEEEEEBD',
    service_index: 2,
    value: '  ON  ',
  }];
  const schema = tools.find(tool => tool.name === 'homekit_scenes').inputSchema.properties;
  assert.ok(schema.action.enum.includes('update'));
  assert.match(schema.actions.description, /merges.*empty array leaves the scene unchanged/i);
  await handleScenes({ action: 'update', scene_id: 'scene', home_id: 'home', actions, dry_run: true },
    async (command, args) => {
      assert.equal(command, 'patch_scene');
      assert.deepEqual(args, { id: 'scene', home: 'home', actions, dry_run: true });
    });
});

test('scene update propagates a partial-match rejection without retrying', async () => {
  const actions = [
    { accessory: 'Light', property: 'power', value: 'ON' },
    { accessory: 'Light', property: 'nonexistent', value: '1' },
  ];
  let calls = 0;
  await assert.rejects(handleScenes({ action: 'update', scene_id: 'scene', actions }, async () => {
    calls++;
    throw new Error("Action 2: characteristic 'nonexistent' not found on Light");
  }), /Action 2: characteristic 'nonexistent' not found/);
  assert.equal(calls, 1);
});

test('scene update rejects invalid scope and preview arguments before sending', async () => {
  const update = { action: 'update', scene_id: 'scene', actions: [] };
  const send = () => assert.fail('Invalid arguments must never reach the socket');
  await assert.rejects(handleScenes({ ...update, dry_run: 'true' }, send), /dry_run must be a boolean/);
  await assert.rejects(handleScenes({ ...update, home_id: '' }, send), /home_id must be a non-empty string/);
});
