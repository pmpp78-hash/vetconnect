-- 0018_security_fixes.sql

-- 1. Só quem criou um GRUPO pode adicionar participantes. As conversas
--    diretas são criadas por get_or_create_dm() (SECURITY DEFINER).
drop policy "conversation_participants_insert" on public.conversation_participants;

create policy "conversation_participants_insert"
  on public.conversation_participants for insert to authenticated
  with check (
    exists (
      select 1 from public.conversations c
      where c.id = conversation_id and c.created_by = auth.uid() and c.is_group
    )
  );

-- 2. Quota das rotas de IA: 20 pedidos por hora e 60 por dia, por utilizador.
--    RLS sem políticas: a tabela só é acessível através da função.
create table public.ai_usage (
  user_id    uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
create index ai_usage_user_time on public.ai_usage (user_id, created_at);
alter table public.ai_usage enable row level security;

create or replace function public.consume_ai_quota()
returns boolean
language plpgsql
security definer
set search_path = public
as $$
declare
  uid uuid := auth.uid();
begin
  if uid is null then return false; end if;
  -- serializa pedidos simultâneos do mesmo utilizador
  perform pg_advisory_xact_lock(hashtext(uid::text));
  delete from public.ai_usage where user_id = uid and created_at < now() - interval '1 day';
  if (select count(*) from public.ai_usage where user_id = uid) >= 60
     or (select count(*) from public.ai_usage where user_id = uid and created_at > now() - interval '1 hour') >= 20
  then
    return false;
  end if;
  insert into public.ai_usage (user_id) values (uid);
  return true;
end;
$$;

revoke execute on function public.consume_ai_quota() from public, anon;
grant execute on function public.consume_ai_quota() to authenticated;
