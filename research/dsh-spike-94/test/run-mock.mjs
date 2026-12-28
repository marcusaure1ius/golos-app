// Isolate the launcher, its environment and the archive in a fresh directory.
// No copy of the user's archive, no external host or personal credentials.
import { execFile } from 'node:child_process'
import { promisify } from 'node:util'
import { mkdtempSync, readFileSync, writeFileSync, mkdirSync, rmSync } from 'node:fs'
import { join } from 'node:path'
import { tmpdir } from 'node:os'
import { createArchive, ids } from './fixture.mjs'
import { observe } from './mock-llm.mjs'

const base = import.meta.dirname
const bin = join(base, '../node_modules/@deepseek-ai/dsh/lib/bin.js')
const plugin = join(base, '../plugins/golos-qa/index.js')
const profile = readFileSync(join(base, 'dsh-patch.mock.yml'), 'utf8')
const root = mkdtempSync(join(tmpdir(), 'golos-dsh-'))
const archive = join(root, 'archive')
try {
  createArchive(archive)
  for (const test of ['search', ...Object.keys(ids)]) {
    const home = join(root, test)
    mkdirSync(home)
    const model = await observe(test)
    try {
      const patch = join(home, 'patch.yml')
      const overlay = profile.replace('http://127.0.0.1:8301/v1', model.baseURL)
        .replace('../plugins/golos-qa/index.js', JSON.stringify(plugin))
      if (!overlay.includes(model.baseURL) || !overlay.includes(plugin)) throw new Error('Неверный тестовый профиль')
      writeFileSync(patch, overlay)
      const env = { PATH: process.env.PATH, LANG: 'en_US.UTF-8', HOME: home, TMPDIR: home, NO_COLOR: '1',
        DSH_HOME: join(home, 'dsh'), GOLOS_QA_ARCHIVE: archive, GOLOS_OPENROUTER_BASE_URL: model.baseURL,
        OPENROUTER_API_KEY: 'mock-key' }
      const output = await promisify(execFile)(process.execPath, [bin, 'headless', '--patch', patch,
        'О чём договорились по прайсингу за ноябрь?'], { cwd: home, env, timeout: 30000 })
      if (!output.stdout.includes('MOCK-E2E-DONE')) throw new Error('Нет финального ответа')
      const stats = model.verify()
      console.log('PASS', test, 'конспектов:', stats.summary, 'вспомогательных запросов:', stats.aux)
    } catch (error) {
      process.exitCode = 1
      console.error('FAIL', test, error.stderr ? error.stderr.slice(-350) : error.message)
    } finally {
      model.close()
    }
  }
} finally {
  rmSync(root, { recursive: true, force: true })
}
