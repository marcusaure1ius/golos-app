/**
 * golos-qa — dsh plugin over the Golos Meet QA archive (issue #94).
 *
 * Two model-facing tools:
 *  - search_meetings: FTS5 query over the QA knowledge.sqlite
 *    (table knowledge_fts), returns quotes + timecodes + source meeting ids.
 *    The search is local, but its result is included in the next model call.
 *  - summarize_meeting: reads meetings/<id>/transcript.json and returns a
 *    compressed summary via the OpenRouter chat API (DeepSeek V4.1 Flash).
 *
 * Egress gate (issue #94, PRODUCT_VISION §3.2 "согласие на облако —
 * per-project"): before releasing any content both tools read the cloud
 * policy of the meeting's projects from the QA knowledge.sqlite (READ-ONLY;
 * tables projects.cloud_policy + meeting_projects, values mirror the app's
 * ProjectCloudPolicy: localOnly | askEveryTime | allowSelectedContext).
 * Only allowSelectedContext for EVERY project of the meeting permits the
 * call; anything else (including missing mapping, missing tables or an
 * unreadable database) returns an honest tool result "sending denied by
 * project policy" and the model is never called — fail closed.
 *
 * The OpenRouter key arrives only through the process environment
 * (OPENROUTER_API_KEY); this file never reads, stores, or logs it.
 * The archive path can be overridden with GOLOS_QA_ARCHIVE.
 */

import { DatabaseSync } from 'node:sqlite'
import { createHash } from 'node:crypto'
import { constants, lstatSync } from 'node:fs'
import { open } from 'node:fs/promises'
import path from 'node:path'
import os from 'node:os'

export const name = 'golos-qa'
export const inject = ['tools']

const ARCHIVE = process.env.GOLOS_QA_ARCHIVE
  ?? path.join(os.homedir(), 'Library', 'Application Support',
    'golos-meet-qa-b2c0b2c1c6e2413cba82e061cdb9cd97')

// Test hook for the local mock; production default is OpenRouter.
const OPENROUTER_BASE_URL = process.env.GOLOS_OPENROUTER_BASE_URL ?? 'https://openrouter.ai/api/v1'
const OPENROUTER_MODEL = process.env.GOLOS_SPIKE_MODEL ?? 'deepseek/deepseek-v4.1-flash'

const MIN_QUOTE_CHARS = 5 // issue #93 P3: drop empty-segment noise
const DEFAULT_LIMIT = 8
const MAX_LIMIT = 25

// A restored archive may reuse every ID while changing all permissions.
// Keep the lifetime of a connection tied to its original directory and file.
const dbFile = path.join(ARCHIVE, 'knowledge.sqlite')
let cachedDb
function identity(file, directory = false) {
  const info = lstatSync(file, { bigint: true })
  if (!(directory ? info.isDirectory() : info.isFile())) throw new Error('Недоступен архив')
  return '' + info.dev + ':' + info.ino
}
function dbIdentity() {
  return identity(ARCHIVE, true) + '/' + identity(dbFile)
}
function openArchiveDb() {
  const before = dbIdentity()
  if (cachedDb === undefined) {
    const connection = new DatabaseSync(dbFile, { readOnly: true })
    try {
      if (before !== dbIdentity()) throw new Error('Архив изменился')
      cachedDb = { connection, identity: before }
    } catch (error) { connection.close(); throw error }
  }
  if (cachedDb.identity !== before) throw new Error('Архив изменился')
  return cachedDb.connection
}

function fileStamp(info) {
  if (!info.isFile()) throw new Error('Файл встречи недоступен')
  return [info.dev, info.ino, info.size, info.mtimeNs, info.ctimeNs].join(':')
}

/**
 * Split free text into quoted-prefix FTS5 tokens ("word"*). Long Russian words
 * lose trailing inflection endings (vowels and soft sign) so the prefix covers
 * the word family: «прайсингу» → «прайсинг» matches прайсинг/прайсинга;
 * «договорились» → «договорил» matches договорились/договорили.
 */
function queryWords(rawQuery) {
  return String(rawQuery)
    .toLowerCase()
    .split(/[^\p{L}\p{N}]+/u)
    .filter((word) => word.length >= 4)
    .map((word) => {
      let stem = word.replace(/"/g, '')
      if (stem.length >= 7) {
        while (stem.length >= 6 && /[аяоеиуьюы]$/.test(stem)) stem = stem.slice(0, -1)
      }
      return `"${stem}"*`
    })
}

function formatTimecode(seconds) {
  const total = Math.max(0, Math.floor(seconds))
  const minutes = Math.floor(total / 60)
  const rest = total % 60
  return `${String(minutes).padStart(2, '0')}:${String(rest).padStart(2, '0')}`
}

// Use the same identity and size checks as MeetingEmbeddingSnapshotReader.
// A restored folder can contain another meeting's transcript or old metadata.
async function readMeetingFile(meetingId, filename, limit) {
  if (!/^[\w-]+$/.test(meetingId)) throw new Error('Неверный идентификатор встречи')
  const meetings = path.join(ARCHIVE, 'meetings')
  const folder = path.join(meetings, meetingId)
  const file = path.join(folder, filename)
  // Revalidate synchronously at the last suspension boundary. Directory
  // identities reject replaced parents, file identity and timestamps also
  // reject atomic saves and in-place rewrites of the same meeting.
  function currentStamp() {
    return [identity(ARCHIVE, true), identity(meetings, true), identity(folder, true),
      fileStamp(lstatSync(file, { bigint: true }))].join('/')
  }
  const stamp = currentStamp()
  function isCurrent() {
    try { return stamp === currentStamp() } catch { return false }
  }
  const handle = await open(file, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK)
  try {
    const info = await handle.stat({ bigint: true })
    if (!info.size || info.size > limit || !stamp.endsWith('/' + fileStamp(info))) {
      throw new Error('Файл встречи недоступен')
    }
    const bytes = await handle.readFile()
    if (info.size !== BigInt(bytes.length) || !isCurrent()) throw new Error('Файл изменился')
    return { bytes, data: JSON.parse(bytes.toString('utf8')), isCurrent }
  } finally { await handle.close() }
}

async function readTranscript(meetingId) {
  const { bytes, data, isCurrent } = await readMeetingFile(meetingId, 'transcript.json', 50_000_000)
  if (data.meetingId !== meetingId || !Array.isArray(data.segments) ||
      !data.segments.every(row => typeof row.text === 'string' && Number.isFinite(row.start) &&
        Number.isFinite(row.end) && row.start >= 0 && row.start <= row.end)) {
    throw new Error('Нельзя подтвердить источник')
  }
  return { isCurrent, segments: data.segments, revision: createHash('sha256').update(bytes).digest('hex') }
}

async function meetingTitle(meetingId) {
  try {
    const { data, isCurrent } = await readMeetingFile(meetingId, 'meta.json', 1_000_000)
    return data.id === meetingId && typeof data.title === 'string' && data.title.trim() !== '' ? { value: data.title, isCurrent } : null
  } catch { return null }
}

// Both inputs below are static SQL expressions. Grouping makes an unmapped
// meeting fail, and LEFT JOIN keeps a dangling owner visible as a denial.
function permittedMeeting(idSQL) {
  return 'EXISTS (SELECT 1 FROM meeting_projects mp LEFT JOIN projects p ON p.id = mp.project_id ' +
    'WHERE mp.meeting_id = ' + idSQL + ' GROUP BY mp.meeting_id ' +
    "HAVING MIN(CASE WHEN p.cloud_policy = 'allowSelectedContext' THEN 1 ELSE 0 END) = 1)"
}

function mayShare(id) {
  try {
    return openArchiveDb().prepare('SELECT ' + permittedMeeting('?') + ' AS ok').get(id).ok === 1
  } catch {
    // No filenames, SQL errors, project names or policies in a tool return:
    // this text will also be sent to the model.
    return false
  }
}

function denied(meetingId) {
  return { meetingId, segments: 0, summary: '', denied: true,
    deniedReason: 'нет разрешения всех проектов встречи' }
}

export const search_meetings = {
  name: 'search_meetings',
  description:
    'Поиск по расшифровкам встреч с разрешением всех проектов на обработку в облаке. ' +
    'Возвращает цитаты с таймкодами (мм:сс от начала записи) и id встречи-источника. ' +
    'Используй для ответов «о чём договорились…», «что говорили про…». ' +
    'Параметры: query — текст запроса обычными словами; since/until — фильтр по дате встречи (YYYY-MM-DD); ' +
    'limit — сколько цитат вернуть (по умолчанию 8).',
  parameters: {
    type: 'object',
    properties: {
      query: { type: 'string', description: 'Поисковый запрос, обычными словами (русский/английский).' },
      since: { type: 'string', description: 'Включительно, дата встречи YYYY-MM-DD.' },
      until: { type: 'string', description: 'Включительно, дата встречи YYYY-MM-DD.' },
      limit: { type: 'number', description: 'Максимум цитат (8 по умолчанию, до 25).' },
    },
    required: ['query'],
    additionalProperties: false,
  },
  output: {
    schema: {
      type: 'object',
      properties: {
        query: { type: 'string' },
        totalFound: { type: 'number' },
        matches: {
          type: 'array',
          items: {
            type: 'object',
            properties: {
              meetingId: { type: 'string' },
              meetingTitle: { type: 'string' },
              timecode: { type: 'string' },
              startSeconds: { type: 'number' },
              endSeconds: { type: 'number' },
              quote: { type: 'string' },
            },
            required: ['meetingId', 'timecode', 'startSeconds', 'endSeconds', 'quote'],
          },
        },
      },
      required: ['query', 'totalFound', 'matches'],
    },
    render(_args, value) {
      if (!value.matches || value.matches.length === 0) {
        return [{ type: 'text', text: `По запросу «${value.query}» в разрешённых встречах совпадений не найдено.` }]
      }
      const lines = value.matches.map((match, index) => {
        const title = match.meetingTitle ? ` (${match.meetingTitle})` : ''
        return `${index + 1}. [${match.timecode}] ${match.meetingId}${title}: «${match.quote}»`
      })
      return [{
        type: 'text',
        text: `Показано совпадений: ${value.matches.length}:\n${lines.join('\n')}`,
      }]
    },
  },
  timeoutMs: 30000,
  async execute(args, exec) {
    if (typeof args.query !== 'string' || args.query.trim() === '') {
      throw new Error('search_meetings: query must be a non-empty string')
    }
    const words = queryWords(args.query)
    if (words.length === 0) {
      return { query: args.query, totalFound: 0, matches: [] }
    }
    const limit = Math.min(Math.max(Number.isFinite(args.limit) ? Math.trunc(args.limit) : DEFAULT_LIMIT, 1), MAX_LIMIT)

    const dateOr = (value, fallback) =>
      typeof value === 'string' && /^\d{4}-\d{2}-\d{2}$/.test(value) ? value : fallback
    const conditions = [
      permittedMeeting('substr(c.source_key, 9)'), // exclude restricted rows before bm25 LIMIT
      'source_key LIKE \'meeting:%\'',
      'length(trim(c.text)) >= ?',
      `source_key >= 'meeting:${dateOr(args.since, '0000-00-00')}'`,
      `source_key <= 'meeting:${dateOr(args.until, '9999-99-99')}~'`,
    ]
    const sql =
      'SELECT c.rowid, c.source_key, c.location, c.text, c.revision, bm25(knowledge_fts) AS rank ' +
      'FROM knowledge_fts f JOIN embedding_chunks c ON c.rowid = f.rowid ' +
      `WHERE knowledge_fts MATCH ? AND ${conditions.join(' AND ')} ` +
      'ORDER BY rank LIMIT ?'

    const surplus = limit + 40 // fetch a surplus, interleave meetings, then cut
    const runQuery = (ftsQuery) => {
      try { return openArchiveDb().prepare(sql).all(ftsQuery, MIN_QUOTE_CHARS, surplus) }
      catch { throw new Error('Не удалось проверить доступ к материалам встречи.') }
    }

    // Pass 1: all words together (precision). Pass 2: any word (recall), used
    // only when the precise pass is thin; common-word noise ("Договорились.")
    // then sinks below the AND hits.
    const stems = queryWords(args.query).map((word) => word.slice(1, -2)) // strip quotes and trailing *
    const matchedWords = (text) => {
      const lower = text.toLowerCase()
      return stems.reduce((count, stem) => count + (lower.includes(stem) ? 1 : 0), 0)
    }
    const andRows = runQuery(words.join(' AND '))
    exec.signal.throwIfAborted()
    const seen = new Set(andRows.map((row) => row.rowid))
    let orRows = []
    if (andRows.length < limit) {
      orRows = runQuery(words.join(' OR ')).filter((row) => !seen.has(row.rowid))
      exec.signal.throwIfAborted()
      // bm25 alone boosts short generic replies ("Договорились."); rows that
      // match more of the query words carry the actual topic, so they first.
      orRows.sort((a, b) => (matchedWords(b.text) - matchedWords(a.text)) || (a.rank - b.rank))
    }

    const byMeeting = new Map()
    for (const row of [...andRows, ...orRows]) {
      const meetingId = row.source_key.slice('meeting:'.length)
      if (!byMeeting.has(meetingId)) byMeeting.set(meetingId, [])
      if (byMeeting.get(meetingId).length >= 3) continue // cap quotes per meeting
      let startSeconds = 0
      let endSeconds = 0
      try {
        const location = JSON.parse(row.location)
        startSeconds = Number(location.startSeconds) || 0
        endSeconds = Number(location.endSeconds) || startSeconds
      } catch { /* keep zeros */ }
      byMeeting.get(meetingId).push({
        revision: row.revision,
        meetingId,
        timecode: formatTimecode(startSeconds),
        startSeconds,
        endSeconds,
        quote: row.text.trim(),
      })
    }

    const matches = []
    const recheck = new Map()
    for (const [meetingId, quotes] of byMeeting) {
      exec.signal.throwIfAborted()
      if (!mayShare(meetingId)) continue
      let transcript
      try { transcript = await readTranscript(meetingId) }
      catch { continue }
      const title = await meetingTitle(meetingId)
      const isCurrent = transcript.isCurrent
      recheck.set(meetingId, () => isCurrent() && (!title || title.isCurrent()) && mayShare(meetingId))
      for (const { revision, ...quote } of quotes) {
        if (revision !== transcript.revision || !transcript.segments.some(part =>
          part.start === quote.startSeconds && part.end === quote.endSeconds && part.text.includes(quote.quote))) continue
        if (title !== null) quote.meetingTitle = title.value
        matches.push(quote)
        if (matches.length >= limit) break
      }
      if (matches.length >= limit) break
    }
    // Recheck synchronously after all asynchronous file reads, exposing
    // neither the identity nor the existence of hidden or outdated sources.
    exec.signal.throwIfAborted()
    const visible = matches.filter(item => recheck.get(item.meetingId)())
    return { query: args.query, totalFound: visible.length, matches: visible }
  },
}

export const summarize_meeting = {
  name: 'summarize_meeting',
  description:
    'Сжатая сводка одной встречи QA-архива Golos Meet по её id (формат YYYY-MM-DD_HH-MM-SS). ' +
    'Читает полный транскрипт и сжимает его моделью (DeepSeek V4.1 Flash через OpenRouter): ' +
    'о чём говорили, ключевые договорённости и решения. search_meetings возвращает нужные meetingId. ' +
    'Перед отправкой в облако проверяет политику проекта встречи: если она запрещает облачную ' +
    'обработку (или неизвестна), возвращает отказ «отправка запрещена политикой проекта» и модель не вызывается.',
  parameters: {
    type: 'object',
    properties: {
      meetingId: { type: 'string', description: 'id встречи, например 2026-11-10_14-01-40.' },
      focus: { type: 'string', description: 'Необязательный фокус сводки, например «прайсинг».' },
    },
    required: ['meetingId'],
    additionalProperties: false,
  },
  output: {
    schema: {
      type: 'object',
      properties: {
        meetingId: { type: 'string' },
        segments: { type: 'number' },
        summary: { type: 'string' },
        denied: { type: 'boolean', description: 'true — облачная отправка запрещена политикой проекта; сводка не строилась.' },
        deniedReason: { type: 'string', description: 'Человеческое объяснение отказа.' },
      },
      required: ['meetingId', 'segments', 'summary'],
    },
    render(_args, value) {
      if (value.denied) {
        return [{
          type: 'text',
          text: `Отправка встречи ${value.meetingId} во внешнюю модель запрещена политикой проекта: ${value.deniedReason}. Конспект недоступен.`,
        }]
      }
      return [{ type: 'text', text: `Сводка встречи ${value.meetingId} (${value.segments} реплик):\n\n${value.summary}` }]
    },
  },
  timeoutMs: 180000,
  async execute(args, exec) {
    if (typeof args.meetingId !== 'string' || !/^[\w-]+$/.test(args.meetingId)) {
      throw new Error('summarize_meeting: meetingId must be a folder id like 2026-11-10_14-01-40')
    }
    // Egress gate (#94): honest tool result, no exception, no model call.
    if (!mayShare(args.meetingId)) return denied(args.meetingId)
    const apiKey = process.env.OPENROUTER_API_KEY
    if (typeof apiKey !== 'string' || apiKey === '') {
      throw new Error('summarize_meeting: OPENROUTER_API_KEY is not set in the dsh process environment')
    }
    let transcript
    try { transcript = await readTranscript(args.meetingId) }
    catch { return denied(args.meetingId) }
    const { segments } = transcript
    if (segments.length === 0) {
      throw new Error(`summarize_meeting: transcript for ${args.meetingId} has no segments`)
    }
    const speakerLabel = (speaker) => (speaker === 'me' ? 'Я' : 'Участник')
    const MAX_CHARS = 60000
    let text = ''
    let used = 0
    for (const segment of segments) {
      const line = `[${formatTimecode(Number(segment.start) || 0)}] ${speakerLabel(segment.speaker)}: ${String(segment.text).trim()}\n`
      if (text.length + line.length > MAX_CHARS) break
      text += line
      used += 1
    }
    const focus = typeof args.focus === 'string' && args.focus.trim() !== ''
      ? ` Особое внимание — теме: ${args.focus.trim()}.`
      : ''
    const systemPrompt =
      'Ты — ассистент по встречам Golos Meet. Сжми транскрипт встречи в сводку на русском: ' +
      '1) тема встречи одним предложением; 2) ключевые договорённости и решения списком (без повторов); ' +
      '3) важные цифры, сроки и ответственных. Не выдумывай: всё, что не прозвучало, не упоминай. ' +
      'Начинай сразу с содержимого, без служебных фраз о задаче или наличии материала. ' +
      'Отвечай готовым текстом без markdown-разметки заголовков уровня #.'
    const userPrompt = `Транскрипт встречи ${args.meetingId}:\n\n${text}\nСделай сводку.${focus}`

    exec.signal.throwIfAborted()
    if (!transcript.isCurrent() || !mayShare(args.meetingId)) return denied(args.meetingId)
    const response = await fetch(`${OPENROUTER_BASE_URL}/chat/completions`, {
      method: 'POST', redirect: 'error',
      headers: {
        authorization: `Bearer ${apiKey}`,
        'content-type': 'application/json',
      },
      body: JSON.stringify({
        model: OPENROUTER_MODEL,
        messages: [
          { role: 'system', content: systemPrompt },
          { role: 'user', content: userPrompt },
        ],
        max_tokens: 2000,
        temperature: 0.2,
      }),
      signal: exec.signal,
    })
    if (!response.ok) {
      throw new Error('Ошибка подготовки конспекта. Ответ модели ' + response.status)
    }
    const payload = await response.json()
    exec.signal.throwIfAborted()
    if (!transcript.isCurrent() || !mayShare(args.meetingId)) return denied(args.meetingId)
    const summary = payload?.choices?.[0]?.message?.content
    if (typeof summary !== 'string' || summary === '') {
      throw new Error('summarize_meeting: OpenRouter returned an empty completion')
    }
    return { meetingId: args.meetingId, segments: used, summary: summary.trim() }
  },
}

export function apply(ctx) {
  ctx.tools.register(search_meetings)
  ctx.tools.register(summarize_meeting)
}
