/**
 * Proteção comum das rotas: requireSession() exige sessão Supabase e limita o
 * tamanho do pedido; guard() soma-lhe a quota de IA por utilizador (migração 0018).
 * O prefixo "_" impede a Vercel de expor este ficheiro como rota.
 */
const MAX_INPUT_CHARS = 30000

// Devolve { url, headers, user } para chamar o Supabase em nome do utilizador
// (com a RLS dele), ou null se já respondeu com o erro.
export async function requireSession(req, res) {
  if (req.method !== 'POST') {
    res.status(405).json({ error: 'Método não permitido' })
    return null
  }

  const url = process.env.VITE_SUPABASE_URL
  const anonKey = process.env.VITE_SUPABASE_ANON_KEY
  if (!url || !anonKey) {
    res.status(500).json({ error: 'Supabase não configurado no servidor' })
    return null
  }

  const auth = req.headers.authorization || ''
  if (!auth.startsWith('Bearer ')) {
    res.status(401).json({ error: 'Inicia sessão para usar esta funcionalidade' })
    return null
  }

  if (JSON.stringify(req.body || {}).length > MAX_INPUT_CHARS) {
    res.status(413).json({ error: 'Pedido demasiado longo' })
    return null
  }

  const headers = { apikey: anonKey, Authorization: auth, 'Content-Type': 'application/json' }
  try {
    const response = await fetch(`${url}/auth/v1/user`, { headers })
    if (!response.ok) {
      res.status(401).json({ error: 'Sessão inválida ou expirada' })
      return null
    }
    return { url, headers, user: await response.json() }
  } catch {
    res.status(503).json({ error: 'Não foi possível validar o pedido' })
    return null
  }
}

export async function guard(req, res) {
  const session = await requireSession(req, res)
  if (!session) return false
  try {
    const quota = await fetch(`${session.url}/rest/v1/rpc/consume_ai_quota`, {
      method: 'POST', headers: session.headers, body: '{}',
    })
    if (!quota.ok) {
      res.status(503).json({ error: 'Não foi possível verificar a quota de IA' })
      return false
    }
    if ((await quota.json()) !== true) {
      res.status(429).json({ error: 'Limite de pedidos de IA atingido. Tenta mais tarde.' })
      return false
    }
  } catch {
    res.status(503).json({ error: 'Não foi possível validar o pedido' })
    return false
  }
  return true
}
