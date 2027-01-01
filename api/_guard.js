/**
 * Proteção comum das rotas de IA: exige sessão Supabase, limita o tamanho do
 * pedido e aplica a quota por utilizador (migração 0018).
 * O prefixo "_" impede a Vercel de expor este ficheiro como rota.
 */
const MAX_INPUT_CHARS = 30000

export async function guard(req, res) {
  if (req.method !== 'POST') {
    res.status(405).json({ error: 'Método não permitido' })
    return false
  }

  const url = process.env.VITE_SUPABASE_URL
  const anonKey = process.env.VITE_SUPABASE_ANON_KEY
  if (!url || !anonKey) {
    res.status(500).json({ error: 'Supabase não configurado no servidor' })
    return false
  }

  const auth = req.headers.authorization || ''
  if (!auth.startsWith('Bearer ')) {
    res.status(401).json({ error: 'Inicia sessão para usar esta funcionalidade' })
    return false
  }

  if (JSON.stringify(req.body || {}).length > MAX_INPUT_CHARS) {
    res.status(413).json({ error: 'Pedido demasiado longo' })
    return false
  }

  const headers = { apikey: anonKey, Authorization: auth, 'Content-Type': 'application/json' }
  try {
    const user = await fetch(`${url}/auth/v1/user`, { headers })
    if (!user.ok) {
      res.status(401).json({ error: 'Sessão inválida ou expirada' })
      return false
    }

    const quota = await fetch(`${url}/rest/v1/rpc/consume_ai_quota`, {
      method: 'POST', headers, body: '{}',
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
