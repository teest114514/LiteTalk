import assert from 'node:assert/strict';
import test from 'node:test';
import { ChatlogExtensionsClient } from '../src/chatlog-extensions.ts';

test('WCDB key readiness uses an account-scoped read with an encoded optional path', async () => {
  const result = {
    platform: 'macos',
    dataDir: '/local/example & space',
    databaseKey: { present: true, verifiedDatabases: 1, totalDatabases: 1, keysFile: '/local/keys.json' },
    imageKey: { present: false, verified: false, method: null, templateAvailable: true, updatedAt: null },
    guidance: [],
  };
  const signal = new AbortController().signal;
  const seen = [];
  const client = new ChatlogExtensionsClient('http://127.0.0.1:6174/', 'test-token', async (url, init) => {
    assert.equal(init.method, 'GET');
    assert.equal(init.headers.authorization, 'Bearer test-token');
    assert.equal(init.body, undefined);
    seen.push([new URL(url), init.signal]);
    return Response.json(result);
  });
  assert.deepEqual(await client.getWcdbKeyReadiness('profile/a', { nativeDataDir: result.dataDir }, signal), result);
  assert.equal(seen[0][0].pathname, '/v1/accounts/profile%2Fa/wcdb-sync/keys/status');
  assert.equal(seen[0][0].searchParams.get('nativeDataDir'), result.dataDir);
  assert.equal(seen[0][1], signal);
  await client.getWcdbKeyReadiness('profile/a');
  assert.equal(seen[1][0].search, '');
});
