/**
 * POST /api/video-room  { kind: 'conversation' | 'meeting' | 'quick', id, audioOnly? }
 * Devolve { url, token } de uma sala privada no Daily. Só se entra com um token,
 * e só há token para quem tem acesso à conversa ou reunião.
 */
import { requireSession } from './_guard.js'

const DAILY_API = 'https://api.daily.co/v1'
const MAX_CALL_SECONDS = 3 * 60 * 60 // um separador esquecido não gasta minutos sem fim
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const PREFIX = { conversation: 'c', meeting: 'm', quick: 'q' }

async function daily(path, body) {
  const response = await fetch(`${DAILY_API}${path}`, {
    method: body ? 'POST' : 'GET',
    headers: { Authorization: `Bearer ${process.env.DAILY_API_KEY}`, 'Content-Type': 'application/json' },
    body: body && JSON.stringify(body),
  })
  return { ok: response.ok, status: response.status, data: await response.json().catch(() => ({})) }
}

async function getOrCreateRoom(name) {
  const existing = await daily(`/rooms/${name}`)
  if (existing.ok) return existing.data
  if (existing.status !== 404) throw new Error(`Daily ${existing.status}: ${existing.data.info || existing.data.error}`)
  const created = await daily('/rooms', {
    name,
    privacy: 'private',
    properties: { geo: 'eu-central-1', enable_chat: true, enable_screenshare: true },
  })
  if (created.ok) return created.data
  // Duas pessoas a entrar ao mesmo tempo: a outra criou-a primeiro
  const retry = await daily(`/rooms/${name}`)
  if (retry.ok) return retry.data
  throw new Error(`Daily ${created.status}: ${created.data.info || created.data.error}`)
}

// As leituras usam a sessão do utilizador, por isso a RLS decide o que ele vê
async function canJoin({ url, headers, user }, kind, id) {
  const query = async (path, options) => {
    const response = await fetch(`${url}/rest/v1/${path}`, { headers, ...options })
    if (!response.ok) throw new Error(`Supabase ${response.status} em ${path.split('?')[0]}`)
    return response.json()
  }
  if (kind === 'quick') return true // basta ter sessão e o link, que tem um UUID aleatório
  if (kind === 'meeting') return (await query(`meetings?select=id&id=eq.${id}`)).length === 1
  const member = await query(`conversation_participants?select=user_id&conversation_id=eq.${id}&user_id=eq.${user.id}`)
  if (member.length !== 1) return false
  return !(await query('rpc/is_blocked_dm', { method: 'POST', body: JSON.stringify({ conv_id: id }) }))
}

export default async function handler(req, res) {
  const session = await requireSession(req, res)
  if (!session) return

  const { kind, id, audioOnly } = req.body || {}
  if (!Object.hasOwn(PREFIX, kind) || !UUID.test(id)) return res.status(400).json({ error: 'Sala inválida' })
  if (!process.env.DAILY_API_KEY) return res.status(503).json({ error: 'As videochamadas ainda não estão configuradas' })

  try {
    if (!(await canJoin(session, kind, id))) return res.status(403).json({ error: 'Não tem acesso a esta sala' })

    const profile = await fetch(`${session.url}/rest/v1/profiles?select=full_name&id=eq.${session.user.id}`, { headers: session.headers })
    const [me] = profile.ok ? await profile.json() : []
    const room = await getOrCreateRoom(`${PREFIX[kind]}-${id.toLowerCase().replaceAll('-', '')}`)
    const token = await daily('/meeting-tokens', {
      properties: {
        room_name: room.name,
        user_name: me?.full_name || 'Utilizador',
        user_id: session.user.id,
        exp: Math.floor(Date.now() / 1000) + MAX_CALL_SECONDS,
        eject_at_token_exp: true,
        start_video_off: audioOnly === true,
      },
    })
    if (!token.ok) throw new Error(`Daily ${token.status}: ${token.data.info || token.data.error}`)
    return res.status(200).json({ url: room.url, token: token.data.token })
  } catch (err) {
    console.error(err)
    return res.status(502).json({ error: 'Não foi possível abrir a sala. Tente novamente.' })
  }
}
