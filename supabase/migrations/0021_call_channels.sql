-- ============================================================================
-- 0021_call_channels.sql
-- Quem pode entrar nos canais privados do Realtime usados para montar as
-- chamadas (src/lib/call.js). O som e a imagem não passam por aqui.
--
-- Canais: call:conversation:<id>, call:meeting:<id>, call:quick:<uuid>
-- ============================================================================
create or replace function public.can_join_call(p_topic text)
returns boolean
language plpgsql
security definer
set search_path = public
stable
as $$
declare
  v_kind text := split_part(p_topic, ':', 2);
  v_id   uuid;
begin
  if auth.uid() is null
     or coalesce(p_topic, '') !~ '^call:(conversation|meeting|quick):[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then
    return false;
  end if;
  v_id := split_part(p_topic, ':', 3)::uuid;

  case v_kind
    when 'conversation' then
      return public.is_conversation_participant(v_id) and not public.is_blocked_dm(v_id);
    when 'meeting' then -- as reuniões são públicas, exceto entre pessoas bloqueadas
      return exists (select 1 from public.meetings
                     where id = v_id and host_id not in (select public.blocked_user_ids()));
    else -- quick: basta ter conta e o link, que tem um uuid aleatório
      return true;
  end case;
end;
$$;
revoke execute on function public.can_join_call(text) from public, anon;
grant execute on function public.can_join_call(text) to authenticated;

create policy "calls_receive" on realtime.messages for select to authenticated
  using (extension = 'broadcast' and public.can_join_call((select realtime.topic())));
create policy "calls_send" on realtime.messages for insert to authenticated
  with check (extension = 'broadcast' and public.can_join_call((select realtime.topic())));
