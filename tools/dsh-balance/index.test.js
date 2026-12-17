import assert from 'node:assert/strict'
import { existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'
import { test } from 'node:test'
import { setImmediate } from 'node:timers/promises'
import { apply, inject, name } from './index.js'
import manifest from './package.json' with { type: 'json' }

const now = 1_800_000_000_789
const interval = 60_000
const ready = (...value) => ({ status: 'ready', value, bonusWallets: [{ currency: 'CNY', balance: '999' }] })
const cny = { currency: 'CNY', balance: '12.34', ignored: 'never copy' }
const usd = { currency: 'USD', balance: '5.0000000000000000' }

function fixture(t, getBalance) {
  const previous = process.env.HOME
  const home = mkdtempSync(join(import.meta.dirname, '.test-home-'))
  let dispose, signOut
  t.after(() => {
    try {
      dispose?.()
    } finally {
      if (previous === undefined) delete process.env.HOME
      else process.env.HOME = previous
      rmSync(home, { recursive: true, force: true })
    }
  })
  process.env.HOME = home
  assert.equal(homedir(), home, 'Refuse to run outside the isolated test home')
  t.mock.timers.enable({ apis: ['setInterval', 'Date'], now })
  const file = join(home, 'Library/Application Support/LiteStats/dsh-balance.json')
  const ctx = {
    deepseekAccount: { getBalance: t.mock.fn(getBalance) },
    on(event, listener) {
      assert.equal(event, 'deepseek-account/signed-out')
      signOut = listener
    },
    effect(start) { dispose = start() },
  }
  return {
    file, get calls() { return ctx.deepseekAccount.getBalance.mock.calls },
    start: async () => { apply(ctx); await setImmediate() },
    tick: async (ms = interval) => { t.mock.timers.tick(ms); await setImmediate() },
    read: () => JSON.parse(readFileSync(file, 'utf8')),
    signOut: () => signOut(),
    stop: () => { dispose(); dispose = undefined },
  }
}

test('installable bundle points at the Host entry and requires only the account service', () => {
  assert.deepEqual(inject, ['deepseekAccount'])
  assert.equal(manifest.engines.dsh, '0.3.0-rc.3')
  assert.equal(manifest.main, 'index.js')
  const patch = readFileSync(join(import.meta.dirname, manifest.dsh.bundle.patch), 'utf8')
  assert.equal(patch.trim(), `- insert:\n    - id: ${name}\n      name: ${manifest.name}`)
})

test('writes only three fields, prioritizes CNY, atomically replaces after one minute', async t => {
  let result = ready(usd, cny)
  const f = fixture(t, async () => result)
  await f.start()
  assert.deepEqual(f.calls[0].arguments, [{
    version: '0.3.0-rc.3', locale: Intl.DateTimeFormat().resolvedOptions().locale,
    timezoneOffsetSeconds: -new Date().getTimezoneOffset() * 60,
  }])
  assert.deepEqual(f.read(), { amount: '12.34', currency: 'CNY', timestamp: 1800000000 })
  const original = statSync(f.file)
  assert.equal(original.mode & 0o777, 0o600)
  result = ready(usd)
  await f.tick(interval - 1)
  assert.equal(f.calls.length, 1)
  await f.tick(1)
  assert.equal(f.calls.length, 2)
  assert.notEqual(statSync(f.file).ino, original.ino)
  assert.deepEqual(f.read(), { amount: usd.balance, currency: 'USD', timestamp: 1800000060 })
  assert.deepEqual(readdirSync(dirname(f.file)), ['dsh-balance.json'])
})

test('signed out at startup clears stale data; null, empty and invalid wallets never become zero', async t => {
  let result = null
  const f = fixture(t, async () => result)
  mkdirSync(dirname(f.file), { recursive: true })
  writeFileSync(f.file, 'stale')
  await f.start()
  assert.equal(existsSync(f.file), false)
  for (const invalid of [null, ready(), ready({ ...cny, balance: 'NaN' }), ready({ ...cny, balance: 2 }), ready({ ...cny, currency: 'other' })]) {
    result = ready({ ...cny, balance: '0E-16' })
    await f.tick()
    assert.equal(f.read().amount, '0E-16')
    result = invalid
    await f.tick()
    assert.equal(existsSync(f.file), false)
  }
})

test('transient failures preserve the timestamp, redact errors and retry', async t => {
  const warn = t.mock.method(console, 'warn', () => {})
  const results = [ready(cny), { status: 'failed' }, new Error('sensitive'), ready(usd)]
  const f = fixture(t, async () => {
    const result = results.shift()
    if (result instanceof Error) throw result
    return result
  })
  await f.start()
  const original = f.read()
  await f.tick()
  assert.deepEqual(f.read(), original)
  await f.tick()
  assert.deepEqual(f.read(), original)
  assert.deepEqual(warn.mock.calls.map(call => call.arguments), [['[litestats-balance] 余额缓存更新失败。']])
  await f.tick()
  assert.equal(f.read().currency, 'USD')
})

for (const action of ['signOut', 'stop']) {
  test(`${action} clears immediately and a delayed response cannot restore the cache`, async t => {
    let resolve
    const slow = new Promise(done => { resolve = done })
    const results = [ready(cny), slow, ready(usd)]
    const f = fixture(t, async () => results.shift())
    await f.start()
    await f.tick()
    await f.tick()
    assert.equal(f.calls.length, 2, 'requests must not overlap')
    assert.equal(f.read().currency, 'CNY')
    f[action]()
    assert.equal(existsSync(f.file), false)
    resolve(ready(cny))
    await setImmediate()
    assert.equal(existsSync(f.file), false)
    await f.tick()
    if (action === 'stop') assert.equal(f.calls.length, 2)
    else assert.equal(f.read().currency, 'USD')
  })
}

test('failed rename leaves no temporary file and does not delete a directory', async t => {
  t.mock.method(console, 'warn', () => {})
  const f = fixture(t, async () => ready(cny))
  await f.start()
  f.signOut()
  mkdirSync(f.file)
  await f.tick()
  assert.ok(statSync(f.file).isDirectory())
  assert.deepEqual(readdirSync(dirname(f.file)), ['dsh-balance.json'])
  rmSync(f.file, { recursive: true })
  await f.tick()
  assert.equal(f.read().amount, '12.34')
})
