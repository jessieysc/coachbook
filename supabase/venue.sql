-- 教練手帳：場館功能（第 1 段：場館、教練加入、合約、授課費級距、場地費）
-- 在 schema.sql 之後執行。可重複執行。

-- ========== 資料表 ==========
create table if not exists public.venues (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  owner uuid not null references auth.users(id) on delete cascade,
  coach_code text unique,
  settings jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now()
);

-- 場館管理者（老闆、櫃台）
create table if not exists public.venue_admins (
  venue_id uuid not null references public.venues(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  primary key (venue_id, user_id)
);
create index if not exists venue_admins_user_idx on public.venue_admins(user_id);

-- 場館和教練之間的合約（一位教練在一間場館一份）
create table if not exists public.venue_coaches (
  venue_id uuid not null references public.venues(id) on delete cascade,
  coach_id uuid not null references public.coaches(id) on delete cascade,
  coach_name text not null default '',
  status text not null default 'draft' check (status in ('draft','pending','active','ended')),
  start_date text,
  end_date text,
  tiers jsonb not null default '[]'::jsonb,   -- [{lo:1,hi:20,pct:40},{lo:21,hi:null,pct:50}]
  site_fee integer not null default 0,         -- 教練自己的學員，每堂付給場館的場地費
  terms text not null default '',              -- 合約條款（之後補上）
  log jsonb not null default '[]'::jsonb,      -- 簽署紀錄
  updated_at timestamptz not null default now(),
  primary key (venue_id, coach_id)
);
create index if not exists venue_coaches_coach_idx on public.venue_coaches(coach_id);

-- ========== 輔助函式 ==========
create or replace function public.is_venue_admin(p_venue uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.venue_admins where venue_id = p_venue and user_id = auth.uid())
$$;

create or replace function public.my_coach_venues() returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(venue_id), '{}') from public.venue_coaches where coach_id = auth.uid()
$$;

create or replace function public.venue_gen_code() returns text
language plpgsql volatile set search_path = public as $$
declare a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; s text; i int;
begin
  loop
    s := 'V';
    for i in 1..6 loop s := s || substr(a, 1 + floor(random() * length(a))::int, 1); end loop;
    exit when not exists (select 1 from public.venues where coach_code = s);
  end loop;
  return s;
end $$;

-- ========== 權限（RLS）：只能讀，寫入一律走下面的函式 ==========
alter table public.venues enable row level security;
alter table public.venue_admins enable row level security;
alter table public.venue_coaches enable row level security;

drop policy if exists venue_read on public.venues;
create policy venue_read on public.venues for select to authenticated
  using (public.is_venue_admin(id) or id = any(public.my_coach_venues()));
drop policy if exists venue_admin_read on public.venue_admins;
create policy venue_admin_read on public.venue_admins for select to authenticated
  using (user_id = auth.uid() or public.is_venue_admin(venue_id));
drop policy if exists venue_coach_read on public.venue_coaches;
create policy venue_coach_read on public.venue_coaches for select to authenticated
  using (coach_id = auth.uid() or public.is_venue_admin(venue_id));

-- ========== 函式 ==========
-- 建立場館：建立的人自動成為管理者
create or replace function public.create_venue(p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception '請輸入場館名稱'; end if;
  insert into public.venues(name, owner, coach_code) values (trim(p_name), auth.uid(), public.venue_gen_code()) returning id into v;
  insert into public.venue_admins(venue_id, user_id) values (v, auth.uid());
  return v;
end $$;

create or replace function public.venue_update(p_venue uuid, p_name text, p_new_code boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  update public.venues set name = coalesce(nullif(trim(p_name), ''), name),
    coach_code = case when p_new_code then public.venue_gen_code() else coach_code end
   where id = p_venue;
end $$;

-- 教練輸入場館邀請碼加入：建立一份草稿合約，等場館設定條件
create or replace function public.join_venue(p_code text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid; nm text;
begin
  if not exists (select 1 from public.coaches where id = auth.uid()) then raise exception '請先建立教練帳號'; end if;
  select id into v from public.venues where coach_code = upper(trim(p_code));
  if v is null then raise exception '場館邀請碼不正確'; end if;
  select coalesce(settings->>'coach', '教練') into nm from public.coaches where id = auth.uid();
  insert into public.venue_coaches(venue_id, coach_id, coach_name, log)
    values (v, auth.uid(), nm, jsonb_build_array(jsonb_build_object('t', now(), 'who', nm, 'text', '教練加入場館')))
  on conflict (venue_id, coach_id) do update
    set coach_name = excluded.coach_name,
        status = case when venue_coaches.status = 'ended' then 'draft' else venue_coaches.status end,
        log = venue_coaches.log || jsonb_build_array(jsonb_build_object('t', now(), 'who', nm, 'text', '教練重新加入場館')),
        updated_at = now();
  return v;
end $$;

-- 場館編輯合約。p_action：save（存草稿）、send（送出給教練簽署）、end（終止）
-- 已生效的合約一旦修改，就要教練重新簽署
create or replace function public.venue_save_contract(p_venue uuid, p_coach uuid, p_action text,
  p_start text, p_end text, p_tiers jsonb, p_site_fee integer) returns void
language plpgsql security definer set search_path = public as $$
declare cur public.venue_coaches; who text; st text; msg text;
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  select * into cur from public.venue_coaches where venue_id = p_venue and coach_id = p_coach;
  if cur.venue_id is null then raise exception 'contract not found'; end if;
  select name into who from public.venues where id = p_venue;
  if p_action = 'end' then
    update public.venue_coaches set status = 'ended', updated_at = now(),
      log = log || jsonb_build_array(jsonb_build_object('t', now(), 'who', who, 'text', '場館終止合約'))
     where venue_id = p_venue and coach_id = p_coach;
    return;
  end if;
  if p_action not in ('save', 'send') then raise exception 'bad action'; end if;
  if jsonb_typeof(p_tiers) <> 'array' or coalesce(p_site_fee, 0) < 0 then raise exception 'bad values'; end if;
  st := case when p_action = 'send' then 'pending' else 'draft' end;
  msg := case when p_action = 'send' then '場館送出合約，等待教練簽署'
              when cur.status = 'active' then '場館修改已生效的合約，需要教練重新簽署'
              else '場館儲存合約草稿' end;
  update public.venue_coaches set status = st, start_date = p_start, end_date = p_end, tiers = p_tiers,
      site_fee = coalesce(p_site_fee, 0), updated_at = now(),
      log = log || jsonb_build_array(jsonb_build_object('t', now(), 'who', who, 'text', msg))
   where venue_id = p_venue and coach_id = p_coach;
end $$;

-- 教練簽署或退回合約
create or replace function public.coach_sign_contract(p_venue uuid, p_action text) returns void
language plpgsql security definer set search_path = public as $$
declare cur public.venue_coaches;
begin
  select * into cur from public.venue_coaches where venue_id = p_venue and coach_id = auth.uid();
  if cur.venue_id is null or cur.status <> 'pending' then raise exception '這份合約目前不能簽署'; end if;
  if p_action = 'sign' then
    update public.venue_coaches set status = 'active', updated_at = now(),
      log = log || jsonb_build_array(jsonb_build_object('t', now(), 'who', cur.coach_name, 'text', '教練同意並簽署合約'))
     where venue_id = p_venue and coach_id = auth.uid();
  elsif p_action = 'decline' then
    update public.venue_coaches set status = 'draft', updated_at = now(),
      log = log || jsonb_build_array(jsonb_build_object('t', now(), 'who', cur.coach_name, 'text', '教練退回合約，請場館再確認內容'))
     where venue_id = p_venue and coach_id = auth.uid();
  else raise exception 'bad action'; end if;
end $$;

revoke execute on function public.is_venue_admin(uuid), public.my_coach_venues(), public.venue_gen_code(),
  public.create_venue(text), public.venue_update(uuid, text, boolean), public.join_venue(text),
  public.venue_save_contract(uuid, uuid, text, text, text, jsonb, integer),
  public.coach_sign_contract(uuid, text) from public, anon;
grant execute on function public.is_venue_admin(uuid), public.my_coach_venues(),
  public.create_venue(text), public.venue_update(uuid, text, boolean), public.join_venue(text),
  public.venue_save_contract(uuid, uuid, text, text, text, jsonb, integer),
  public.coach_sign_contract(uuid, text) to authenticated;

grant select on public.venues, public.venue_admins, public.venue_coaches to authenticated;

-- ========== 即時同步 ==========
do $$ declare t text; begin
  foreach t in array array['venues','venue_coaches'] loop
    begin
      execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null;
    end;
  end loop;
end $$;

-- ========== 第 2 段：排課選場館、場館行事曆 ==========
-- 課程的場館由 App 寫在 data.venueId，這裡自動帶出成欄位
alter table public.sessions add column if not exists venue_id uuid
  generated always as (nullif(data->>'venueId', '')::uuid) stored;
create index if not exists sessions_venue_idx on public.sessions(venue_id, date);

-- 場館行事曆：場館管理者看得到學員姓名；合作教練只看得到時段和教練名字
-- 只列出跟這間場館有合約（生效中或已終止）的教練的課，教練不能把課掛到沒合作的場館
-- 課表、筆記、影片一律不回傳
create or replace function public.venue_calendar(p_venue uuid, p_from text, p_to text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare admin boolean := public.is_venue_admin(p_venue); out jsonb;
begin
  if not admin and not exists (select 1 from public.venue_coaches
      where venue_id = p_venue and coach_id = auth.uid() and status = 'active') then
    raise exception 'not allowed';
  end if;
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') into out from (
    select s.id, s.coach_id, vc.coach_name as coach, s.date, s.time,
           coalesce((s.data->>'dur')::int, 60) as dur,
           (s.coach_id = auth.uid()) as mine,
           coalesce((select bool_and(a->>'st' = 'cancel') from jsonb_array_elements(s.data->'attendees') a), false) as cancelled,
           case when admin then (
             select coalesce(jsonb_agg(jsonb_build_object('name', coalesce(c.data->>'name', ''), 'st', a->>'st')), '[]')
               from jsonb_array_elements(s.data->'attendees') a left join public.clients c on c.id = a->>'clientId'
           ) end as people
      from public.sessions s
      join public.venue_coaches vc on vc.venue_id = s.venue_id and vc.coach_id = s.coach_id and vc.status in ('active', 'ended')
     where s.venue_id = p_venue and s.date between p_from and p_to
  ) r;
  return out;
end $$;
revoke execute on function public.venue_calendar(uuid, text, text) from public, anon;
grant execute on function public.venue_calendar(uuid, text, text) to authenticated;

-- ========== 第 3 段（之一）：教練新增學員時選「場館學員」 ==========
-- 學員屬於哪間場館由 App 寫在 clients.data.venueId
alter table public.clients add column if not exists venue_id uuid
  generated always as (nullif(data->>'venueId', '')::uuid) stored;
create index if not exists clients_venue_idx on public.clients(venue_id);

-- 行事曆多回傳 kind：venue＝場館學員的課、coach＝教練自己學員的課
create or replace function public.venue_calendar(p_venue uuid, p_from text, p_to text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare admin boolean := public.is_venue_admin(p_venue); out jsonb;
begin
  if not admin and not exists (select 1 from public.venue_coaches
      where venue_id = p_venue and coach_id = auth.uid() and status = 'active') then
    raise exception 'not allowed';
  end if;
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') into out from (
    select s.id, s.coach_id, vc.coach_name as coach, s.date, s.time,
           coalesce((s.data->>'dur')::int, 60) as dur,
           (s.coach_id = auth.uid()) as mine,
           coalesce((select bool_and(a->>'st' = 'cancel') from jsonb_array_elements(s.data->'attendees') a), false) as cancelled,
           case when exists (select 1 from jsonb_array_elements(s.data->'attendees') a join public.clients c on c.id = a->>'clientId'
                              where c.venue_id = p_venue) then 'venue' else 'coach' end as kind,
           case when admin then (
             select coalesce(jsonb_agg(jsonb_build_object('name', coalesce(c.data->>'name', ''), 'st', a->>'st')), '[]')
               from jsonb_array_elements(s.data->'attendees') a left join public.clients c on c.id = a->>'clientId'
           ) end as people
      from public.sessions s
      join public.venue_coaches vc on vc.venue_id = s.venue_id and vc.coach_id = s.coach_id and vc.status in ('active', 'ended')
     where s.venue_id = p_venue and s.date between p_from and p_to
  ) r;
  return out;
end $$;

-- 場館看自己的學員（教練幫場館新增的）和他們的方案、已用堂數
create or replace function public.venue_students(p_venue uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare out jsonb;
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  select coalesce(jsonb_agg(r order by r.name), '[]') into out from (
    select c.id, coalesce(c.data->>'name', '') as name, coalesce(c.data->>'phone', '') as phone,
           coalesce(vc.coach_name, '') as coach,
           (select coalesce(jsonb_agg(jsonb_build_object(
               'id', p.id, 'sessions', (p.data->>'sessions')::int, 'price', (p.data->>'price')::numeric,
               'expire', coalesce(p.data->>'expire', ''), 'buyDate', coalesce(p.data->>'buyDate', ''),
               'used', (select count(*) from public.sessions s, jsonb_array_elements(s.data->'attendees') a
                         where s.coach_id = p.coach_id and a->>'packageId' = p.id and a->>'st' in ('done', 'noshow', 'late'))
             ) order by p.data->>'buyDate'), '[]') from public.packages p where p.client_id = c.id) as packages
      from public.clients c
      join public.venue_coaches vc on vc.venue_id = p_venue and vc.coach_id = c.coach_id
     where c.venue_id = p_venue
  ) r;
  return out;
end $$;

-- 場館修改場館學員的方案（堂數、價格、期限）
create or replace function public.venue_set_package(p_pkg text, p_sessions integer, p_price numeric, p_expire text) returns void
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  select c.venue_id into v from public.packages p join public.clients c on c.id = p.client_id where p.id = p_pkg;
  if v is null or not public.is_venue_admin(v) then raise exception 'not allowed'; end if;
  if p_sessions < 1 or p_price < 0 then raise exception 'bad values'; end if;
  update public.packages set data = data || jsonb_build_object('sessions', p_sessions, 'price', p_price, 'expire', coalesce(p_expire, ''))
   where id = p_pkg;
end $$;

revoke execute on function public.venue_students(uuid), public.venue_set_package(text, integer, numeric, text) from public, anon;
grant execute on function public.venue_students(uuid), public.venue_set_package(text, integer, numeric, text) to authenticated;
