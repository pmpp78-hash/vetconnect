-- ============================================================================
-- 0019_moderation_and_verification.sql
-- Moderação (administradores, bloqueios, denúncias) e verificação da cédula.
--
-- DEPOIS de correr este ficheiro, define o primeiro administrador. Troca o
-- email pelo da tua conta VetConnect e corre no SQL Editor:
--
--   insert into public.admins (user_id)
--   select id from auth.users where email = 'o-teu-email@exemplo.pt';
-- ============================================================================

-- ---------------------------------------------------------------------------
-- 1. Administradores. Sem políticas de escrita: só se alteram no SQL Editor.
-- ---------------------------------------------------------------------------
create table public.admins (
  user_id    uuid primary key references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now()
);
alter table public.admins enable row level security;
create policy "admins_select_own" on public.admins for select to authenticated using (auth.uid() = user_id);

create or replace function public.is_admin()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (select 1 from public.admins where user_id = auth.uid());
$$;

-- ---------------------------------------------------------------------------
-- 2. Notificações novas: resultado da verificação e conteúdo removido.
-- ---------------------------------------------------------------------------
alter table public.notifications drop constraint notifications_type_check;
alter table public.notifications add constraint notifications_type_check
  check (type in ('like','comment','case_comment','msg','verification','moderation'));

-- ---------------------------------------------------------------------------
-- 3. Bloqueios. Cada pessoa só vê e altera os que fez, mas o efeito é mútuo:
--    nenhum dos dois vê o conteúdo do outro.
-- ---------------------------------------------------------------------------
create table public.blocks (
  blocker_id uuid not null references public.profiles(id) on delete cascade,
  blocked_id uuid not null references public.profiles(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key (blocker_id, blocked_id),
  check (blocker_id <> blocked_id)
);
create index blocks_blocked_idx on public.blocks (blocked_id);
alter table public.blocks enable row level security;
create policy "blocks_select_own" on public.blocks for select to authenticated using (auth.uid() = blocker_id);
create policy "blocks_insert_own" on public.blocks for insert to authenticated with check (auth.uid() = blocker_id);
create policy "blocks_delete_own" on public.blocks for delete to authenticated using (auth.uid() = blocker_id);

-- Quem está bloqueado em relação a mim, nos dois sentidos. As políticas abaixo
-- usam-na numa subconsulta, para ser avaliada uma vez por pedido e não por linha.
create or replace function public.blocked_user_ids()
returns setof uuid
language sql
security definer
set search_path = public
stable
as $$
  select blocked_id from public.blocks where blocker_id = auth.uid()
  union
  select blocker_id from public.blocks where blocked_id = auth.uid();
$$;

create or replace function public.handle_new_block()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from public.follows
  where (follower_id = new.blocker_id and following_id = new.blocked_id)
     or (follower_id = new.blocked_id and following_id = new.blocker_id);
  return new;
end;
$$;
create trigger blocks_after_insert after insert on public.blocks
  for each row execute function public.handle_new_block();

-- Políticas RESTRICTIVE: somam-se às existentes, não as substituem.
create policy "posts_hide_blocked" on public.posts as restrictive for select to authenticated
  using (author_id not in (select public.blocked_user_ids()));
create policy "post_comments_hide_blocked" on public.post_comments as restrictive for select to authenticated
  using (author_id not in (select public.blocked_user_ids()));
create policy "soap_cases_hide_blocked" on public.soap_cases as restrictive for select to authenticated
  using (author_id not in (select public.blocked_user_ids()));
create policy "soap_case_comments_hide_blocked" on public.soap_case_comments as restrictive for select to authenticated
  using (author_id not in (select public.blocked_user_ids()));
create policy "jobs_hide_blocked" on public.jobs as restrictive for select to authenticated
  using (author_id not in (select public.blocked_user_ids()));
create policy "market_items_hide_blocked" on public.market_items as restrictive for select to authenticated
  using (seller_id not in (select public.blocked_user_ids()));
create policy "courses_hide_blocked" on public.courses as restrictive for select to authenticated
  using (author_id not in (select public.blocked_user_ids()));
create policy "live_events_hide_blocked" on public.live_events as restrictive for select to authenticated
  using (host_id not in (select public.blocked_user_ids()));
create policy "live_event_messages_hide_blocked" on public.live_event_messages as restrictive for select to authenticated
  using (author_id not in (select public.blocked_user_ids()));
create policy "meetings_hide_blocked" on public.meetings as restrictive for select to authenticated
  using (host_id not in (select public.blocked_user_ids()));

-- Interagir exige poder ver: a subconsulta passa pela RLS da tabela de origem,
-- por isso falha quando o autor está bloqueado, mesmo que se conheça o id.
create policy "post_likes_visible_post" on public.post_likes as restrictive for insert to authenticated
  with check (exists (select 1 from public.posts p where p.id = post_id));
create policy "post_comments_visible_post" on public.post_comments as restrictive for insert to authenticated
  with check (exists (select 1 from public.posts p where p.id = post_id));
create policy "soap_case_comments_visible_case" on public.soap_case_comments as restrictive for insert to authenticated
  with check (exists (select 1 from public.soap_cases c where c.id = case_id));
create policy "job_applications_visible_job" on public.job_applications as restrictive for insert to authenticated
  with check (exists (select 1 from public.jobs j where j.id = job_id));
create policy "course_enrollments_visible_course" on public.course_enrollments as restrictive for insert to authenticated
  with check (exists (select 1 from public.courses c where c.id = course_id));
create policy "live_event_registrations_visible_event" on public.live_event_registrations as restrictive for insert to authenticated
  with check (exists (select 1 from public.live_events e where e.id = event_id));
create policy "live_event_messages_visible_event" on public.live_event_messages as restrictive for insert to authenticated
  with check (exists (select 1 from public.live_events e where e.id = event_id));
create policy "follows_not_blocked" on public.follows as restrictive for insert to authenticated
  with check (following_id not in (select public.blocked_user_ids()));
create policy "conversation_participants_not_blocked" on public.conversation_participants as restrictive for insert to authenticated
  with check (user_id not in (select public.blocked_user_ids()));
create policy "meeting_participants_not_blocked" on public.meeting_participants as restrictive for insert to authenticated
  with check (user_id not in (select public.blocked_user_ids()));

-- Mensagens diretas. Os grupos não são afetados: quem bloqueou pode continuar
-- num grupo onde a outra pessoa também está.
create or replace function public.is_blocked_dm(conv_id uuid)
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select exists (
    select 1
    from public.conversations c
    join public.conversation_participants cp on cp.conversation_id = c.id
    where c.id = conv_id and not c.is_group
      and cp.user_id in (select public.blocked_user_ids())
  );
$$;
create policy "messages_not_blocked" on public.messages as restrictive for insert to authenticated
  with check (not public.is_blocked_dm(conversation_id));

create or replace function public.get_or_create_dm(other_user_id uuid)
returns uuid
language plpgsql
security definer
set search_path = public
as $$
declare
  existing_id uuid;
  new_id uuid;
begin
  if other_user_id in (select public.blocked_user_ids()) then
    raise exception 'Não é possível contactar este utilizador.';
  end if;

  select cp1.conversation_id into existing_id
  from public.conversation_participants cp1
  join public.conversation_participants cp2 on cp2.conversation_id = cp1.conversation_id
  join public.conversations c on c.id = cp1.conversation_id
  where cp1.user_id = auth.uid() and cp2.user_id = other_user_id
    and c.is_group = false
    and (select count(*) from public.conversation_participants cp3 where cp3.conversation_id = cp1.conversation_id) = 2
  limit 1;

  if existing_id is not null then
    return existing_id;
  end if;

  insert into public.conversations (created_by) values (auth.uid()) returning id into new_id;
  insert into public.conversation_participants (conversation_id, user_id) values
    (new_id, auth.uid()),
    (new_id, other_user_id);

  return new_id;
end;
$$;

-- ---------------------------------------------------------------------------
-- 4. Denúncias. Criadas só por report_content(), que descobre o autor e guarda
--    uma cópia do texto: o denunciante não pode forjar nenhum dos dois, e a
--    cópia sobrevive a edições posteriores. Só os administradores as leem.
-- ---------------------------------------------------------------------------
create table public.reports (
  id               uuid primary key default gen_random_uuid(),
  reporter_id      uuid references public.profiles(id) on delete set null,
  reported_user_id uuid references public.profiles(id) on delete cascade,
  target_type      text not null check (target_type in
                     ('post','post_comment','soap_case','soap_case_comment','job','market_item','course','live_event','profile')),
  target_id        uuid not null,
  reason           text not null check (reason in ('spam','abuse','privacy','misinformation','fraud','other')),
  details          text not null default '',
  snapshot         text not null default '',
  status           text not null default 'open' check (status in ('open','dismissed','removed','handled')),
  created_at       timestamptz not null default now(),
  resolved_at      timestamptz,
  resolved_by      uuid references public.profiles(id) on delete set null
);
create unique index reports_one_open_per_reporter on public.reports (reporter_id, target_type, target_id) where status = 'open';
create index reports_status_idx on public.reports (status, created_at);
alter table public.reports enable row level security;
create policy "reports_select_admin" on public.reports for select to authenticated using (public.is_admin());

create or replace function public.report_content(p_type text, p_target uuid, p_reason text, p_details text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_author uuid;
  v_text   text;
begin
  if auth.uid() is null then raise exception 'Sessão necessária.'; end if;

  case p_type
    when 'post' then
      select author_id, concat_ws(E'\n', content, soap->>'title', soap->>'S', soap->>'O', soap->>'A', soap->>'P')
        into v_author, v_text from public.posts where id = p_target;
    when 'post_comment' then
      select author_id, text into v_author, v_text from public.post_comments where id = p_target;
    when 'soap_case' then
      select author_id, concat_ws(E'\n', title, subjective, objective, assessment, plan)
        into v_author, v_text from public.soap_cases where id = p_target;
    when 'soap_case_comment' then
      select author_id, text into v_author, v_text from public.soap_case_comments where id = p_target;
    when 'job' then
      select author_id, concat_ws(E'\n', title, company, loc, salary, description)
        into v_author, v_text from public.jobs where id = p_target;
    when 'market_item' then
      select seller_id, concat_ws(E'\n', title, price, loc, description)
        into v_author, v_text from public.market_items where id = p_target;
    when 'course' then
      select author_id, concat_ws(E'\n', title, type, price) into v_author, v_text from public.courses where id = p_target;
    when 'live_event' then
      select host_id, concat_ws(E'\n', title, description) into v_author, v_text from public.live_events where id = p_target;
    when 'profile' then
      select id, concat_ws(E'\n', full_name, specialty, bio) into v_author, v_text from public.profiles where id = p_target;
    else
      raise exception 'Tipo de conteúdo inválido.';
  end case;

  if v_author is null then raise exception 'O conteúdo já não existe.'; end if;
  if v_author = auth.uid() then raise exception 'Não pode denunciar o seu próprio conteúdo.'; end if;

  insert into public.reports (reporter_id, reported_user_id, target_type, target_id, reason, details, snapshot)
  values (auth.uid(), v_author, p_type, p_target, p_reason, left(coalesce(p_details, ''), 1000), left(coalesce(v_text, ''), 4000))
  on conflict (reporter_id, target_type, target_id) where status = 'open' do nothing;
end;
$$;

-- Fecha todas as denúncias abertas sobre o mesmo conteúdo.
-- p_action: 'dismissed' (sem problema), 'handled' (tratado fora da app), 'removed' (apaga).
create or replace function public.resolve_reports(p_type text, p_target uuid, p_action text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_author uuid;
begin
  if not public.is_admin() then raise exception 'Reservado a administradores.'; end if;
  if p_action not in ('dismissed','handled','removed') then raise exception 'Ação inválida.'; end if;

  select reported_user_id into v_author from public.reports
  where target_type = p_type and target_id = p_target and status = 'open' limit 1;
  if not found then raise exception 'Esta denúncia já foi tratada.'; end if;

  if p_action = 'removed' then
    case p_type
      when 'post'              then delete from public.posts where id = p_target;
      when 'post_comment'      then delete from public.post_comments where id = p_target;
      when 'soap_case'         then delete from public.soap_cases where id = p_target;
      when 'soap_case_comment' then delete from public.soap_case_comments where id = p_target;
      when 'job'               then delete from public.jobs where id = p_target;
      when 'market_item'       then delete from public.market_items where id = p_target;
      when 'course'            then delete from public.courses where id = p_target;
      when 'live_event'        then delete from public.live_events where id = p_target;
      else raise exception 'Um perfil não pode ser removido por aqui.';
    end case;
    -- found: o autor pode já ter apagado o conteúdo entretanto
    if found then
      insert into public.notifications (recipient_id, type, target)
      values (v_author, 'moderation', 'O conteúdo não cumpria as regras da comunidade.');
    end if;
  end if;

  update public.reports set status = p_action, resolved_at = now(), resolved_by = auth.uid()
  where target_type = p_type and target_id = p_target and status = 'open';
end;
$$;

-- Permite apagar também os ficheiros de uma publicação removida.
create policy "post_media_delete_admin"
  on storage.objects for delete to authenticated
  using (bucket_id = 'post-media' and public.is_admin());

-- ---------------------------------------------------------------------------
-- 5. Verificação da cédula. O estado vive aqui e não em profiles, porque o
--    dono pode escrever em qualquer coluna do seu perfil.
-- ---------------------------------------------------------------------------
create table public.license_verifications (
  user_id      uuid primary key references public.profiles(id) on delete cascade,
  full_name    text not null,
  license      text not null,
  status       text not null default 'pending' check (status in ('pending','approved','rejected')),
  note         text not null default '',
  submitted_at timestamptz not null default now(),
  reviewed_at  timestamptz,
  reviewed_by  uuid references public.profiles(id) on delete set null
);
alter table public.license_verifications enable row level security;
create policy "license_verifications_select_own_or_admin" on public.license_verifications
  for select to authenticated using (auth.uid() = user_id or public.is_admin());

-- Pedidos já submetidos, que até aqui ficavam em profiles.settings.
insert into public.license_verifications (user_id, full_name, license)
select id, trim(full_name), trim(license) from public.profiles
where settings->>'license_verification' = 'pending'
  and trim(coalesce(license, '')) <> '' and trim(coalesce(full_name, '')) <> '';

create or replace function public.submit_license(p_license text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_name text;
  v_license text := trim(coalesce(p_license, ''));
begin
  if auth.uid() is null then raise exception 'Sessão necessária.'; end if;
  if v_license = '' then raise exception 'Indique o número da cédula.'; end if;
  update public.profiles set license = v_license where id = auth.uid() returning trim(coalesce(full_name, '')) into v_name;
  if coalesce(v_name, '') = '' then raise exception 'Preencha primeiro o nome no perfil.'; end if;

  insert into public.license_verifications (user_id, full_name, license) values (auth.uid(), v_name, v_license)
  on conflict (user_id) do update
    set full_name = excluded.full_name, license = excluded.license, status = 'pending',
        note = '', submitted_at = now(), reviewed_at = null, reviewed_by = null;
end;
$$;

-- p_submitted_at garante que se decide sobre o pedido que estava no ecrã, e não
-- sobre outro submetido entretanto.
create or replace function public.review_license(p_user uuid, p_submitted_at timestamptz, p_approve boolean, p_note text default '')
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then raise exception 'Reservado a administradores.'; end if;
  update public.license_verifications
  set status = case when p_approve then 'approved' else 'rejected' end,
      note = left(trim(coalesce(p_note, '')), 500), reviewed_at = now(), reviewed_by = auth.uid()
  where user_id = p_user and submitted_at = p_submitted_at and status = 'pending';
  if not found then raise exception 'O pedido mudou ou já foi tratado. Atualize a lista.'; end if;

  insert into public.notifications (recipient_id, type, target)
  values (p_user, 'verification', case when p_approve then 'Aprovada' else concat_ws(': ', 'Recusada', nullif(left(trim(p_note), 500), '')) end);
end;
$$;

-- Só expõe quem está verificado, nunca o motivo ou o estado. O nome e a cédula
-- têm de continuar iguais aos verificados: mudar um deles retira o selo.
create or replace function public.verified_user_ids(ids uuid[])
returns setof uuid
language sql
security definer
set search_path = public
stable
as $$
  select v.user_id
  from public.license_verifications v
  join public.profiles p on p.id = v.user_id
  where v.user_id = any (ids) and v.status = 'approved'
    and trim(p.full_name) = v.full_name and trim(p.license) = v.license;
$$;

-- ---------------------------------------------------------------------------
-- 6. Nada disto é para visitantes sem sessão.
-- ---------------------------------------------------------------------------
revoke execute on function
  public.is_admin(), public.blocked_user_ids(), public.is_blocked_dm(uuid), public.handle_new_block(),
  public.report_content(text, uuid, text, text), public.resolve_reports(text, uuid, text),
  public.submit_license(text), public.review_license(uuid, timestamptz, boolean, text), public.verified_user_ids(uuid[])
  from public, anon;
grant execute on function
  public.is_admin(), public.blocked_user_ids(), public.is_blocked_dm(uuid),
  public.report_content(text, uuid, text, text), public.resolve_reports(text, uuid, text),
  public.submit_license(text), public.review_license(uuid, timestamptz, boolean, text), public.verified_user_ids(uuid[])
  to authenticated;
