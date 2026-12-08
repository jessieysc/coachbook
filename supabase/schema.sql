-- 教練手帳：Supabase 資料庫結構、權限與函式
-- 在 Supabase 的 SQL Editor 整段貼上執行一次即可（可重複執行）。

-- ========== 資料表 ==========
create table if not exists public.coaches (
  id uuid primary key references auth.users(id) on delete cascade,
  settings jsonb not null default '{}'::jsonb,
  exlib jsonb not null default '[]'::jsonb,
  updated_at timestamptz not null default now()
);

create table if not exists public.clients (
  id text primary key,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  user_id uuid references auth.users(id) on delete set null,
  invite_code text unique,
  data jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
create index if not exists clients_coach_idx on public.clients(coach_id);
create index if not exists clients_user_idx on public.clients(user_id);

-- 教練寫給自己看的備註，學員讀不到
create table if not exists public.client_private (
  client_id text primary key references public.clients(id) on delete cascade,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  note text not null default ''
);

create table if not exists public.packages (
  id text primary key,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  client_id text not null references public.clients(id) on delete cascade,
  data jsonb not null
);
create index if not exists packages_client_idx on public.packages(client_id);

create table if not exists public.sessions (
  id text primary key,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  client_ids text[] not null default '{}',
  date text,
  time text,
  data jsonb not null,
  updated_at timestamptz not null default now()
);
create index if not exists sessions_coach_idx on public.sessions(coach_id);
create index if not exists sessions_clients_idx on public.sessions using gin(client_ids);

create table if not exists public.requests (
  id text primary key,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  client_id text not null references public.clients(id) on delete cascade,
  data jsonb not null
);

create table if not exists public.messages (
  id text primary key,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  client_id text not null references public.clients(id) on delete cascade,
  data jsonb not null,
  created_at timestamptz not null default now()
);
create index if not exists messages_client_idx on public.messages(client_id);

create table if not exists public.feed (
  id text primary key,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  client_id text references public.clients(id) on delete cascade,
  data jsonb not null
);

-- ========== 輔助函式 ==========
create or replace function public.my_client_ids() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from public.clients where user_id = auth.uid()
$$;

-- 我可以存取影片的教練資料夾：自己（教練）＋我的教練（學員）
create or replace function public.my_coach_scope() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct x), '{}') from (
    select id::text as x from public.coaches where id = auth.uid()
    union
    select coach_id::text from public.clients where user_id = auth.uid()
  ) t
$$;

-- ========== 權限（RLS） ==========
alter table public.coaches enable row level security;
alter table public.clients enable row level security;
alter table public.client_private enable row level security;
alter table public.packages enable row level security;
alter table public.sessions enable row level security;
alter table public.requests enable row level security;
alter table public.messages enable row level security;
alter table public.feed enable row level security;

do $$ declare t text; begin
  foreach t in array array['coaches','clients','client_private','packages','sessions','requests','messages','feed'] loop
    execute format('drop policy if exists coach_all on public.%I', t);
  end loop;
end $$;

create policy coach_all on public.coaches for all to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
create policy coach_all on public.clients for all to authenticated
  using (coach_id = auth.uid()) with check (coach_id = auth.uid());
create policy coach_all on public.client_private for all to authenticated
  using (coach_id = auth.uid()) with check (coach_id = auth.uid());
create policy coach_all on public.packages for all to authenticated
  using (coach_id = auth.uid()) with check (coach_id = auth.uid());
create policy coach_all on public.sessions for all to authenticated
  using (coach_id = auth.uid()) with check (coach_id = auth.uid());
create policy coach_all on public.requests for all to authenticated
  using (coach_id = auth.uid()) with check (coach_id = auth.uid());
create policy coach_all on public.messages for all to authenticated
  using (coach_id = auth.uid()) with check (coach_id = auth.uid());
create policy coach_all on public.feed for all to authenticated
  using (coach_id = auth.uid()) with check (coach_id = auth.uid());

-- 學員只能讀自己的資料
drop policy if exists student_read on public.clients;
create policy student_read on public.clients for select to authenticated using (user_id = auth.uid());
drop policy if exists student_read on public.packages;
create policy student_read on public.packages for select to authenticated using (client_id = any(public.my_client_ids()));
drop policy if exists student_read on public.sessions;
create policy student_read on public.sessions for select to authenticated using (client_ids && public.my_client_ids());
drop policy if exists student_read on public.requests;
create policy student_read on public.requests for select to authenticated using (client_id = any(public.my_client_ids()));
drop policy if exists student_read on public.messages;
create policy student_read on public.messages for select to authenticated using (client_id = any(public.my_client_ids()));
-- 學員可以傳訊息（只能用學員身分）
drop policy if exists student_send on public.messages;
create policy student_send on public.messages for insert to authenticated
  with check (client_id = any(public.my_client_ids()) and data->>'from' = 'client'
              and coach_id = (select coach_id from public.clients where id = client_id));

-- ========== 學員用的函式 ==========
-- 輸入邀請碼綁定到教練
create or replace function public.claim_invite(p_code text) returns text
language plpgsql security definer set search_path = public as $$
declare cid text;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  update public.clients set user_id = auth.uid(), invite_code = null
   where upper(invite_code) = upper(trim(p_code)) and user_id is null
   returning id into cid;
  if cid is null then raise exception '邀請碼不正確或已經使用過'; end if;
  return cid;
end $$;

-- 學員看得到的教練資訊：名字、可預約時段、休息時段、已被佔用的時段
create or replace function public.coach_public(p_client text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare cc uuid; s jsonb; busy jsonb; today text;
begin
  if not (p_client = any(public.my_client_ids())) then raise exception 'not allowed'; end if;
  select coach_id into cc from public.clients where id = p_client;
  select settings into s from public.coaches where id = cc;
  today := to_char(now() at time zone 'Asia/Taipei', 'YYYY-MM-DD');
  select coalesce(jsonb_agg(x), '[]') into busy from (
    select se.date || ' ' || se.time as x from public.sessions se
     where se.coach_id = cc and se.date >= today
       and exists (select 1 from jsonb_array_elements(se.data->'attendees') a where a->>'st' <> 'cancel')
    union
    select r.data->>'date' || ' ' || (r.data->>'time') from public.requests r
     where r.coach_id = cc and r.data->>'status' = 'pending'
  ) t;
  return jsonb_build_object('coach', s->>'coach', 'slots', s->'slots', 'quiet', s->'quiet', 'busy', busy);
end $$;

-- 學員取消／改期：只能改自己在那堂課的資料，其他同學的資料不能動
create or replace function public.student_save_session(p_id text, p_data jsonb, p_client_ids text[]) returns void
language plpgsql security definer set search_path = public as $$
declare mine text[] := public.my_client_ids(); old public.sessions; cc uuid; others_old jsonb; others_new jsonb;
begin
  -- 參加的學員名單一律由課程內容算出來，不採用傳進來的值
  select coalesce(array_agg(a->>'clientId'), '{}') into p_client_ids from jsonb_array_elements(p_data->'attendees') a;
  select * into old from public.sessions where id = p_id;
  if old.id is null then
    -- 新增的課（改期時從小班課分出來）：只能有自己一個人、狀態是已預約
    if coalesce(array_length(p_client_ids,1),0) <> 1 or not (p_client_ids[1] = any(mine))
       or p_data->'attendees'->0->>'st' <> 'booked' then raise exception 'not allowed'; end if;
    select coach_id into cc from public.clients where id = p_client_ids[1];
    insert into public.sessions(id, coach_id, client_ids, date, time, data)
      values (p_id, cc, p_client_ids, p_data->>'date', p_data->>'time', p_data);
    return;
  end if;
  if not (old.client_ids && mine) then raise exception 'not allowed'; end if;
  select coalesce(jsonb_agg(a order by a->>'clientId'), '[]') into others_old
    from jsonb_array_elements(old.data->'attendees') a where not (a->>'clientId' = any(mine));
  select coalesce(jsonb_agg(a order by a->>'clientId'), '[]') into others_new
    from jsonb_array_elements(p_data->'attendees') a where not (a->>'clientId' = any(mine));
  if others_old <> others_new then raise exception 'cannot change other students'; end if;
  if (old.date <> p_data->>'date' or old.time <> p_data->>'time') and jsonb_array_length(old.data->'attendees') > 1 then
    raise exception 'cannot move a group session';
  end if;
  update public.sessions set data = p_data, client_ids = p_client_ids, date = p_data->>'date', time = p_data->>'time', updated_at = now()
   where id = p_id;
end $$;

create or replace function public.student_add_request(p_id text, p_client text, p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (p_client = any(public.my_client_ids())) then raise exception 'not allowed'; end if;
  insert into public.requests(id, coach_id, client_id, data)
    values (p_id, (select coach_id from public.clients where id = p_client), p_client, p_data || '{"status":"pending"}'::jsonb)
    on conflict (id) do nothing;
end $$;

create or replace function public.student_add_feed(p_id text, p_client text, p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (p_client = any(public.my_client_ids())) then raise exception 'not allowed'; end if;
  insert into public.feed(id, coach_id, client_id, data)
    values (p_id, (select coach_id from public.clients where id = p_client), p_client, p_data)
    on conflict (id) do nothing;
end $$;

-- 學員可以更新自己的健康狀況和身體數據
create or replace function public.student_set_client(p_client text, p_health text, p_metrics jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (p_client = any(public.my_client_ids())) then raise exception 'not allowed'; end if;
  update public.clients
     set data = data || jsonb_build_object('health', p_health, 'metrics', p_metrics), updated_at = now()
   where id = p_client;
end $$;

revoke execute on function public.claim_invite(text), public.coach_public(text),
  public.student_save_session(text, jsonb, text[]), public.student_add_request(text, text, jsonb),
  public.student_add_feed(text, text, jsonb), public.student_set_client(text, text, jsonb),
  public.my_client_ids(), public.my_coach_scope() from public, anon;
grant execute on function public.claim_invite(text), public.coach_public(text),
  public.student_save_session(text, jsonb, text[]), public.student_add_request(text, text, jsonb),
  public.student_add_feed(text, text, jsonb), public.student_set_client(text, text, jsonb),
  public.my_client_ids(), public.my_coach_scope() to authenticated;

-- ========== 影片（Storage） ==========
insert into storage.buckets (id, name, public, file_size_limit)
values ('videos', 'videos', false, 52428800)
on conflict (id) do update set public = false, file_size_limit = 52428800;

drop policy if exists videos_read on storage.objects;
create policy videos_read on storage.objects for select to authenticated
  using (bucket_id = 'videos' and (storage.foldername(name))[1] = any(public.my_coach_scope()));
drop policy if exists videos_write on storage.objects;
create policy videos_write on storage.objects for insert to authenticated
  with check (bucket_id = 'videos' and (storage.foldername(name))[1] = any(public.my_coach_scope()));
drop policy if exists videos_delete on storage.objects;
create policy videos_delete on storage.objects for delete to authenticated
  using (bucket_id = 'videos' and (owner = auth.uid() or (storage.foldername(name))[1] = auth.uid()::text));

-- ========== 即時同步 ==========
do $$ declare t text; begin
  foreach t in array array['clients','packages','sessions','requests','messages','feed'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null;
    end;
  end loop;
end $$;

-- ========== 資料表存取權限 ==========
-- 新的 Supabase 專案不會自動把資料表開放給 App 使用，要明確授權給登入的使用者。
-- 實際能讀寫哪些資料，仍由上面的 RLS 規則把關；沒登入的人（anon）完全沒有權限。
grant usage on schema public to authenticated;
grant select, insert, update, delete on
  public.coaches, public.clients, public.client_private, public.packages,
  public.sessions, public.requests, public.messages, public.feed
  to authenticated;
