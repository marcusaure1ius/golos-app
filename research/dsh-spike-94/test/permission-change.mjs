// Consent can change while a tool waits for a title, transcript or model.
// Exercise those exact suspension points without making a network request.
import assert from 'node:assert/strict'
import { mkdtempSync, readFileSync, renameSync, rmSync, symlinkSync, unlinkSync, writeFileSync } from 'node:fs'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import { DatabaseSync } from 'node:sqlite'
import { createArchive, ids } from './fixture.mjs'

const folder = mkdtempSync(join(tmpdir(), 'golos-policy-'))
const archive = join(folder, 'archive')
try {
  createArchive(archive)
  process.env.GOLOS_QA_ARCHIVE = archive
  process.env.OPENROUTER_API_KEY = 'mock-key'
  process.env.GOLOS_OPENROUTER_BASE_URL = 'http://127.0.0.1:1/v1'
  const db = new DatabaseSync(join(archive, 'knowledge.sqlite'))
  const change = db.prepare('UPDATE projects SET cloud_policy = ? WHERE id = 1')
  let sent = 0
  globalThis.fetch = async () => {
    sent++
    change.run('askEveryTime')
    return Response.json({ choices: [{ message: { content: 'DO_NOT_RETURN' } }] })
  }
  try {
    const { search_meetings: search, summarize_meeting: summarize } = await import('../plugins/golos-qa/index.js')
    const exec = { signal: new AbortController().signal }
    const target = { meetingId: ids.allowed }
    const query = { query: 'прайсинг', limit: 1 }
    const meeting = join(archive, 'meetings', ids.allowed)
    const file = join(meeting, 'transcript.json')
    const original = readFileSync(file)
    const originalSearch = await search.execute({ query: 'согласовал' }, exec)
    assert.equal(originalSearch.matches.length, 1, 'слово «согласовали» по префиксу')
    const reset = () => { change.run('allowSelectedContext'); sent = 0 }
    const refuse = async () => {
      reset()
      assert.equal((await summarize.execute(target, exec)).denied, true)
      assert.equal(sent, 0)
      assert.equal((await search.execute(query, exec)).matches.length, 0)
    }
    for (const meetingId of [undefined, ids.local]) {
      writeFileSync(file, JSON.stringify({ ...JSON.parse(original), meetingId }))
      await refuse()
    }
    writeFileSync(file, JSON.stringify({ ...JSON.parse(original), segments: [] }))
    assert.equal((await search.execute(query, exec)).matches.length, 0, 'устаревшая цитата')
    writeFileSync(file, original)
    renameSync(file, file + '.backup')
    symlinkSync(file + '.backup', file)
    await refuse()
    unlinkSync(file)
    renameSync(file + '.backup', file)
    renameSync(meeting, meeting + '.backup')
    symlinkSync(meeting + '.backup', meeting, 'dir')
    await refuse()
    unlinkSync(meeting)
    renameSync(meeting + '.backup', meeting)
    reset()
    console.log('PASS префиксы, проверка ID, ревизий, ссылок на папку и файл')
    const result = search.execute(query, exec)
    change.run('localOnly')
    assert.deepEqual(await result, { query: query.query, totalFound: 0, matches: [] })
    change.run('allowSelectedContext')
    const pending = summarize.execute(target, exec)
    change.run('localOnly')
    assert.equal((await pending).denied, true)
    assert.equal(sent, 0)
    change.run('allowSelectedContext')
    const returned = await summarize.execute(target, exec)
    assert.equal(sent, 1)
    assert.equal(returned.denied, true)
    assert.equal(returned.summary, '')
    // A server response may arrive after a transcript was corrected, or a
    // backup restored while the SQLite connection was open. Both invalidate
    // permission to return the earlier answer, even with an identical ID.
    reset()
    const revised = JSON.parse(original)
    revised.segments[0].text = 'Обновлённая версия'
    globalThis.fetch = async () => {
      sent++
      writeFileSync(file, JSON.stringify(revised))
      return Response.json({ choices: [{ message: { content: 'OLD_RESPONSE' } }] })
    }
    const outdated = await summarize.execute(target, exec)
    const afterEdit = { sent, summary: outdated.summary, denied: outdated.denied }
    writeFileSync(file, original)
    const dbFile = join(archive, 'knowledge.sqlite')
    const swapped = join(folder, 'other')
    createArchive(swapped)
    const secondFile = join(swapped, 'knowledge.sqlite')
    const newDb = new DatabaseSync(secondFile)
    newDb.exec("UPDATE projects SET cloud_policy = 'localOnly'")
    newDb.close()
    const oldDbFile = join(folder, 'old.sqlite')
    reset()
    renameSync(dbFile, oldDbFile)
    renameSync(secondFile, dbFile)
    try {
      const replaced = await summarize.execute(target, exec)
      const afterSwap = { sent, summary: replaced.summary, denied: replaced.denied }
      assert.deepEqual({ afterEdit, afterSwap }, {
        afterEdit: { sent: 1, summary: '', denied: true },
        afterSwap: { sent: 0, summary: '', denied: true },
      })
      await assert.rejects(search.execute(query, exec), { message: 'Не удалось проверить доступ к материалам встречи.' })
    } finally {
      renameSync(dbFile, secondFile)
      renameSync(oldDbFile, dbFile)
    }
    assert.equal((await search.execute(query, exec)).matches.length, 1)
    console.log('PASS отказ при смене БД и расшифровки в активном сеансе')
    db.exec('DROP TABLE projects')
    assert.equal((await summarize.execute(target, exec)).denied, true)
    await assert.rejects(search.execute(query, exec), { message: 'Не удалось проверить доступ к материалам встречи.' })
    assert.equal(sent, 0)
    console.log('PASS смена разрешений во время поиска, чтения и ответа, недоступность таблицы проектов')
  } finally {
    db.close()
  }
} finally {
  rmSync(folder, { recursive: true, force: true })
}
