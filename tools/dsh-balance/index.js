import { randomUUID } from 'node:crypto'
import { closeSync, mkdirSync, openSync, renameSync, rmSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { dirname, join } from 'node:path'
import manifest from './package.json' with { type: 'json' }

export const name = 'litestats-balance'
export const inject = ['deepseekAccount']

const decimal = /^-?(?:\d+(?:\.\d*)?|\.\d+)(?:e[+-]?\d+)?$/i

function publish(file, { balance, currency }) {
  const data = { amount: balance, currency, timestamp: Math.floor(Date.now() / 1000) }
  mkdirSync(dirname(file), { recursive: true, mode: 0o700 })
  const temp = `${file}.${randomUUID()}.tmp`
  const fd = openSync(temp, 'wx', 0o600)
  try {
    try {
      writeFileSync(fd, JSON.stringify(data))
    } finally {
      closeSync(fd)
    }
    renameSync(temp, file)
  } catch (error) {
    rmSync(temp, { force: true })
    throw error
  }
}

export function apply(ctx) {
  const file = join(homedir(), 'Library', 'Application Support', 'LiteStats', 'dsh-balance.json')
  let generation = 0
  let pending = false

  function clear() {
    generation++
    try {
      rmSync(file, { force: true })
    } catch {
      console.warn('[litestats-balance] 无法删除余额缓存，请检查目录权限。')
    }
  }

  async function refresh() {
    if (pending) return
    pending = true
    const started = generation
    try {
      const result = await ctx.deepseekAccount.getBalance({
        version: manifest.engines.dsh, // Exact DSH build only, not a semver range.
        locale: Intl.DateTimeFormat().resolvedOptions().locale,
        timezoneOffsetSeconds: -new Date().getTimezoneOffset() * 60,
      })
      // Keep the generation check and the small local commit in one event-loop turn.
      if (started !== generation) return
      if (result === null) return clear()
      if (result.status !== 'ready') return
      const wallet = result.value.find(w => w.currency === 'CNY')
        ?? result.value.find(w => w.currency === 'USD')
      if (typeof wallet?.balance !== 'string' || !decimal.test(wallet.balance)) return clear()
      publish(file, wallet)
    } catch {
      // Never log an account error or a response. Retry on the next tick.
      if (started === generation) console.warn('[litestats-balance] 余额缓存更新失败。')
    } finally {
      pending = false
    }
  }

  ctx.on('deepseek-account/signed-out', clear)
  ctx.effect(() => {
    clear() // A previous Host may have stopped without running its disposer.
    void refresh()
    const timer = setInterval(refresh, 60 * 1000)
    timer.unref()
    return () => {
      clearInterval(timer)
      clear()
    }
  })
}
