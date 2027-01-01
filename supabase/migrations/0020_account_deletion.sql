-- ============================================================================
-- 0020_account_deletion.sql
-- Eliminação de conta pelo próprio e, pelos administradores, dos pedidos já
-- registados em account_deletion_requests. Precisa da 0019 (is_admin e a
-- política que deixa os administradores apagar ficheiros).
--
-- Os ficheiros têm de sair pela API do Storage, por isso o cliente faz:
--   1. prepare_account_deletion() -> caminhos dos ficheiros
--   2. storage.remove(caminhos)
--   3. delete_account()           -> recusa se ainda houver ficheiros
-- ============================================================================

-- Até aqui, apagar quem criou uma conversa apagava a conversa inteira, com as
-- mensagens dos outros participantes.
alter table public.conversations alter column created_by drop not null;
alter table public.conversations drop constraint conversations_created_by_fkey;
alter table public.conversations add constraint conversations_created_by_fkey
  foreign key (created_by) references public.profiles(id) on delete set null;

-- Decide se quem chama pode apagar p_user (null = a própria conta) e devolve o
-- id a apagar. Interna: não é chamável pela app.
create or replace function public.account_deletion_target(p_user uuid)
returns uuid
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_last_login timestamptz;
begin
  if auth.uid() is null then raise exception 'Sessão necessária.'; end if;

  if p_user is not null and p_user <> auth.uid() then
    if not public.is_admin() then raise exception 'Reservado a administradores.'; end if;
    if not exists (select 1 from public.account_deletion_requests where user_id = p_user and status = 'pending') then
      raise exception 'Este utilizador não pediu a eliminação da conta.';
    end if;
    return p_user;
  end if;

  -- Uma sessão esquecida aberta não chega para apagar a conta. O amr guarda a
  -- hora do login e não muda quando o token é renovado.
  select to_timestamp(max((a->>'timestamp')::bigint)) into v_last_login
  from jsonb_array_elements(coalesce(auth.jwt()->'amr', '[]'::jsonb)) a;
  if v_last_login is null or v_last_login < now() - interval '10 minutes' then
    raise exception 'Por segurança, termine a sessão, entre de novo e repita o pedido nos 10 minutos seguintes.';
  end if;
  return auth.uid();
end;
$$;

create or replace function public.prepare_account_deletion(p_user uuid default null)
returns text[]
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_target uuid := public.account_deletion_target(p_user);
begin
  return coalesce((
    select array_agg(name) from storage.objects
    where bucket_id = 'post-media' and split_part(name, '/', 1) = v_target::text
  ), '{}');
end;
$$;

create or replace function public.delete_account(p_user uuid default null)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_target uuid := public.account_deletion_target(p_user);
  v_conversations uuid[];
begin
  if exists (select 1 from storage.objects
             where bucket_id = 'post-media' and split_part(name, '/', 1) = v_target::text) then
    raise exception 'Ainda há ficheiros por apagar. Tente novamente.';
  end if;

  -- O texto de uma notificação pode citar o que esta pessoa escreveu
  delete from public.notifications where actor_id = v_target;

  select array_agg(conversation_id) into v_conversations
  from public.conversation_participants where user_id = v_target;

  -- Apaga o login; o perfil e tudo o que depende dele vão por cascata
  delete from auth.users where id = v_target;
  if not found then raise exception 'A conta já não existe.'; end if;

  -- Conversas onde não ficou ninguém
  delete from public.conversations c
  where c.id = any (v_conversations)
    and not exists (select 1 from public.conversation_participants cp where cp.conversation_id = c.id);
end;
$$;

create policy "account_deletion_requests_select_admin" on public.account_deletion_requests
  for select to authenticated using (public.is_admin());

revoke execute on function public.account_deletion_target(uuid) from public, anon, authenticated;
revoke execute on function public.prepare_account_deletion(uuid), public.delete_account(uuid) from public, anon;
grant execute on function public.prepare_account_deletion(uuid), public.delete_account(uuid) to authenticated;
