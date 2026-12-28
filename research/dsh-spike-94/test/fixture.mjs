/**
 * Test-only meetings; every private row matches the very same search.
 * "missing owner" exercises an incomplete/migrating catalogue.
 */
import { createHash } from 'node:crypto'
import { DatabaseSync } from 'node:sqlite'
import { mkdirSync, writeFileSync } from 'node:fs'
import { join } from 'node:path'

export const quote = 'Прайсинг за ноябрь: для партии «Сапфир» согласовали 4700 рублей.'
export const deniedPrefix = 'PRIVATE_FIXTURE_'
export const ids = {
  allowed: '2026-11-13_15-04-05',
  unassigned: '2026-11-02_14-01-54',
  local: '2026-11-14_09-22-33',
  ask: '2026-11-15_09-22-33',
  shared: '2026-11-16_09-22-33',
  incomplete: '2026-11-17_09-22-33',
}

export function createArchive(root) {
  mkdirSync(root)
  const db = new DatabaseSync(join(root, 'knowledge.sqlite'))
  try {
    db.exec('CREATE TABLE projects(id INTEGER PRIMARY KEY, name TEXT, cloud_policy TEXT); ' +
      'CREATE TABLE meeting_projects(meeting_id TEXT, project_id INTEGER); ' +
      'CREATE TABLE embedding_chunks(source_key TEXT, location TEXT, text TEXT, revision TEXT); ' +
      'CREATE VIRTUAL TABLE knowledge_fts USING fts5(text);')
    const addOwner = db.prepare('INSERT INTO projects VALUES (?,?,?)')
    addOwner.run(1, 'Север', 'allowSelectedContext')
    addOwner.run(2, deniedPrefix + 'LOCAL_OWNER', 'localOnly')
    addOwner.run(3, deniedPrefix + 'ASK_OWNER', 'askEveryTime')
    const owners = { allowed: [1], unassigned: [], local: [2], ask: [3], shared: [1, 2], incomplete: [1, 99] }
    for (const [name, id] of Object.entries(ids)) {
      const folder = join(root, 'meetings', id)
      mkdirSync(folder, { recursive: true })
      const text = id === ids.allowed ? quote : 'Прайсинг за ноябрь ' + deniedPrefix + name
      const title = id === ids.allowed ? 'Итоги пилота' : deniedPrefix + 'title'
      writeFileSync(join(folder, 'meta.json'), JSON.stringify({ id, title }))
      const transcript = JSON.stringify({
        meetingId: id,
        segments: [{ start: 68, end: 73, speaker: 'me', text }],
      })
      writeFileSync(join(folder, 'transcript.json'), transcript)
      const revision = createHash('sha256').update(transcript).digest('hex')
      for (const value of owners[name]) db.prepare('INSERT INTO meeting_projects VALUES (?,?)').run(id, value)
      db.prepare('INSERT INTO embedding_chunks VALUES (?,?,?,?)').run('meeting:' + id, JSON.stringify({ startSeconds: 68, endSeconds: 73 }), text, revision)
      db.prepare('INSERT INTO knowledge_fts(text) VALUES (?)').run(text)
    }
  } finally {
    db.close()
  }
}
