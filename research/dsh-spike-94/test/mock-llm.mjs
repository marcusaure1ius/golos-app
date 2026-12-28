/**
 * Observe every request received by the local model, including any title
 * generation. An assistant's final string alone cannot prove the absence of
 * an earlier request containing restricted source data.
 */
import { createServer } from 'node:http'
import { once } from 'node:events'
import assert from 'node:assert/strict'
import { ids, quote, deniedPrefix } from './fixture.mjs'

const language = 'Отвечай только на русском языке'
const tools = ['search_meetings', 'summarize_meeting']
const summary = 'Ответ тестовой модели о согласованной цене.'

function stream(res, delta, end) {
  res.writeHead(200, { 'content-type': 'text/event-stream', 'cache-control': 'no-cache' })
  for (const [part, finish_reason] of [[{ role: 'assistant' }, null], [delta, null], [{}, end]]) {
    const frame = { id: 'mock', object: 'chat.completion.chunk', created: 0, model: 'mock',
      choices: [{ index: 0, delta: part, finish_reason }] }
    res.write('data: ' + JSON.stringify(frame) + '\n\n')
  }
  res.end('data: [DONE]\n\n')
}

export async function observe(caseName) {
  const search = caseName === 'search'
  const allowed = caseName === 'allowed'
  const result = { initial: 0, returns: 0, summary: 0, aux: 0 }
  const errors = new Set()
  const check = (condition, reason) => { if (!condition) errors.add(reason) }
  const server = createServer(async (request, response) => {
    try {
      const chunks = []
      for await (const data of request) chunks.push(data)
      const body = Buffer.concat(chunks).toString('utf8')
      const payload = JSON.parse(body)
      check(request.url === '/v1/chat/completions', 'неожиданный метод модели')
      const messages = payload.messages
      check(!JSON.stringify(payload).includes(deniedPrefix), 'закрытые данные дошли до модели')
      const tool = messages.find(item => item.role === 'tool')
      if (!payload.tools?.length) {
        const transcript = messages.find(item => typeof item.content === 'string' &&
          item.content.startsWith('Транскрипт встречи '))
        if (transcript) {
          result.summary++
          check(allowed && transcript.content.includes(ids.allowed) &&
            transcript.content.includes('[01:08]') && transcript.content.includes(quote),
            'лишний или неверный запрос конспекта')
        } else {
          result.aux++
          check(!body.includes(quote), 'текст записи попал во вспомогательный запрос')
        }
        const content = transcript ? summary : 'Тестовая сессия'
        if (payload.stream) { stream(response, { content }, 'stop'); return }
        response.writeHead(200, { 'content-type': 'application/json' })
        response.end(JSON.stringify({
          id: 'mock-rest', object: 'chat.completion', created: 0, model: payload.model,
          choices: [{ index: 0, finish_reason: 'stop', message: { role: 'assistant', content } }],
          usage: { prompt_tokens: 10, completion_tokens: 10, total_tokens: 20 },
        }))
        return
      }
      const catalog = payload.tools.map(item => item.function?.name).sort()
      check(JSON.stringify(catalog) === JSON.stringify(tools), 'состав инструментов')
      check(messages.some(item => item.role === 'system' && JSON.stringify(item.content).includes(language)),
        'нет инструкции об ответе на русском')
      if (!tool) {
        result.initial++
        const args = search ? { query: 'прайсинг за ноябрь', since: '2026-11-01', until: '2026-11-30' }
          : { meetingId: ids[caseName] }
        stream(response, { tool_calls: [{ index: 0, id: 'call-mock-1', type: 'function',
          function: { name: search ? tools[0] : tools[1], arguments: JSON.stringify(args) } }] }, 'tool_calls')
        return
      }
      result.returns++
      const text = JSON.stringify(tool.content)
      if (search) {
        check(text.includes(ids.allowed) && text.includes('[01:08]') && text.includes(quote),
          'нет точной цитаты с источником и временем')
        check(Object.values(ids).every(id => id === ids.allowed || !text.includes(id)),
          'названа закрытая запись')
      } else if (allowed) {
        check(text.includes(summary) && text.includes(ids.allowed), 'нет подтверждённого конспекта')
      } else {
        check(text.includes('запрещена политикой проекта') && !text.includes(summary), 'нет отказа')
      }
      stream(response, { content: 'MOCK-E2E-DONE' }, 'stop')
    } catch {
      errors.add('ошибка протокола модели')
      response.writeHead(400).end()
    }
  })
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  return {
    baseURL: 'http://127.0.0.1:' + server.address().port + '/v1',
    close() { server.close(); server.closeAllConnections() },
    verify() {
      check(result.initial === 1 && result.returns === 1, 'неверное число обращений к инструменту')
      check(result.summary === Number(allowed), 'неверное число конспектов')
      assert.equal(errors.size, 0, [...errors].join(', '))
      return result
    },
  }
}
