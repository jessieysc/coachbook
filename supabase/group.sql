-- 教練手帳：場館團課（第 3 段之二）。在 venue.sql 之後執行，可重複執行。

alter table public.venues add column if not exists student_code text unique;

-- 場館的團課學員（學員輸入場館邀請碼加入）
create table if not exists public.venue_members (
  id uuid primary key default gen_random_uuid(),
  venue_id uuid not null references public.venues(id) on delete cascade,
  user_id uuid references auth.users(id) on delete set null,
  name text not null default '',
  phone text not null default '',
  created_at timestamptz not null default now(),
  unique (venue_id, user_id)
);
-- 團課方案：學員買了幾堂團課
create table if not exists public.group_packages (
  id uuid primary key default gen_random_uuid(),
  venue_id uuid not null references public.venues(id) on delete cascade,
  member_id uuid not null references public.venue_members(id) on delete cascade,
  sessions integer not null check (sessions > 0),
  price numeric not null default 0 check (price >= 0),
  buy_date text not null default to_char(now() at time zone 'Asia/Taipei', 'YYYY-MM-DD'),
  expire text not null default ''
);
-- 團課：人數上限、指派教練、依實到人數的教練課費級距 [{lo,hi,amt}]
create table if not exists public.group_classes (
  id uuid primary key default gen_random_uuid(),
  venue_id uuid not null references public.venues(id) on delete cascade,
  title text not null default '團課',
  date text not null,
  time text not null,
  dur integer not null default 60,
  capacity integer not null check (capacity > 0),
  coach_id uuid references public.coaches(id) on delete set null,
  pay_tiers jsonb not null default '[]'::jsonb,
  status text not null default 'open' check (status in ('open','cancel')),
  created_at timestamptz not null default now()
);
create index if not exists group_classes_venue_idx on public.group_classes(venue_id, date);
create index if not exists group_classes_coach_idx on public.group_classes(coach_id, date);
-- 報名：booked 已報名、cancel 期限內取消、late 逾時取消（扣堂）、done 到課、noshow 未到（扣堂）
create table if not exists public.group_bookings (
  class_id uuid not null references public.group_classes(id) on delete cascade,
  member_id uuid not null references public.venue_members(id) on delete cascade,
  package_id uuid references public.group_packages(id) on delete set null,
  status text not null default 'booked' check (status in ('booked','cancel','late','done','noshow')),
  updated_at timestamptz not null default now(),
  primary key (class_id, member_id)
);

create or replace function public.my_member_ids() returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(id), '{}') from public.venue_members where user_id = auth.uid()
$$;

-- 已用（含已報名保留）的堂數
create or replace function public.gpkg_used(p_pkg uuid) returns integer
language sql stable security definer set search_path = public as $$
  select count(*)::int from public.group_bookings where package_id = p_pkg and status in ('booked','done','noshow','late')
$$;

alter table public.venue_members enable row level security;
alter table public.group_packages enable row level security;
alter table public.group_classes enable row level security;
alter table public.group_bookings enable row level security;

drop policy if exists gm_read on public.venue_members;
create policy gm_read on public.venue_members for select to authenticated
  using (user_id = auth.uid() or public.is_venue_admin(venue_id));
drop policy if exists gp_read on public.group_packages;
create policy gp_read on public.group_packages for select to authenticated
  using (member_id = any(public.my_member_ids()) or public.is_venue_admin(venue_id));
drop policy if exists gc_read on public.group_classes;
create policy gc_read on public.group_classes for select to authenticated
  using (public.is_venue_admin(venue_id) or coach_id = auth.uid()
         or venue_id in (select venue_id from public.venue_members where user_id = auth.uid()));
drop policy if exists gb_read on public.group_bookings;
create policy gb_read on public.group_bookings for select to authenticated
  using (member_id = any(public.my_member_ids())
         or exists (select 1 from public.group_classes g where g.id = class_id and public.is_venue_admin(g.venue_id)));

-- ---------- 場館用 ----------
create or replace function public.venue_set_settings(p_venue uuid, p_settings jsonb, p_new_student_code boolean) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  update public.venues set settings = settings || coalesce(p_settings, '{}'::jsonb),
    student_code = case when p_new_student_code or student_code is null then 'S' || substr(public.venue_gen_code(), 2) else student_code end
   where id = p_venue;
end $$;

-- 新增或修改團課。p_weeks：新增時連續幾週（同一時間）
create or replace function public.venue_save_class(p_venue uuid, p_id uuid, p_title text, p_date text, p_time text, p_dur integer,
  p_capacity integer, p_coach uuid, p_tiers jsonb, p_weeks integer) returns void
language plpgsql security definer set search_path = public as $$
declare i int; booked int;
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  if p_capacity < 1 or jsonb_typeof(p_tiers) <> 'array' then raise exception 'bad values'; end if;
  if p_coach is not null and not exists (select 1 from public.venue_coaches where venue_id = p_venue and coach_id = p_coach and status = 'active') then
    raise exception '只能指派合約生效中的教練';
  end if;
  if p_id is not null then
    select count(*) into booked from public.group_bookings where class_id = p_id and status = 'booked';
    if p_capacity < booked then raise exception '已經有 % 人報名，人數上限不能低於這個數字', booked; end if;
    update public.group_classes set title = p_title, date = p_date, time = p_time, dur = p_dur, capacity = p_capacity,
      coach_id = p_coach, pay_tiers = p_tiers where id = p_id and venue_id = p_venue;
    return;
  end if;
  for i in 0 .. greatest(coalesce(p_weeks, 1), 1) - 1 loop
    insert into public.group_classes(venue_id, title, date, time, dur, capacity, coach_id, pay_tiers)
    values (p_venue, p_title, to_char(p_date::date + i * 7, 'YYYY-MM-DD'), p_time, p_dur, p_capacity, p_coach, p_tiers);
  end loop;
end $$;

-- 取消團課：報名的人都不扣堂
create or replace function public.venue_cancel_class(p_class uuid) returns void
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  select venue_id into v from public.group_classes where id = p_class;
  if v is null or not public.is_venue_admin(v) then raise exception 'not allowed'; end if;
  update public.group_classes set status = 'cancel' where id = p_class;
  update public.group_bookings set status = 'cancel', updated_at = now() where class_id = p_class and status = 'booked';
end $$;

-- 場館點名：done 到課、noshow 未到、booked 改回已報名
create or replace function public.venue_mark_booking(p_class uuid, p_member uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  select venue_id into v from public.group_classes where id = p_class;
  if v is null or not public.is_venue_admin(v) then raise exception 'not allowed'; end if;
  if p_status not in ('done','noshow','booked') then raise exception 'bad status'; end if;
  update public.group_bookings set status = p_status, updated_at = now() where class_id = p_class and member_id = p_member;
end $$;

-- 團課方案：新增或修改
create or replace function public.venue_save_gpkg(p_venue uuid, p_id uuid, p_member uuid, p_sessions integer, p_price numeric, p_expire text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  if p_sessions < 1 or p_price < 0 then raise exception 'bad values'; end if;
  if p_id is null then
    if not exists (select 1 from public.venue_members where id = p_member and venue_id = p_venue) then raise exception 'not allowed'; end if;
    insert into public.group_packages(venue_id, member_id, sessions, price, expire) values (p_venue, p_member, p_sessions, p_price, coalesce(p_expire, ''));
  else
    if p_sessions < public.gpkg_used(p_id) then raise exception '堂數不能少於已使用的堂數'; end if;
    update public.group_packages set sessions = p_sessions, price = p_price, expire = coalesce(p_expire, '') where id = p_id and venue_id = p_venue;
  end if;
end $$;

create or replace function public.venue_member_update(p_member uuid, p_name text, p_phone text) returns void
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  select venue_id into v from public.venue_members where id = p_member;
  if v is null or not public.is_venue_admin(v) then raise exception 'not allowed'; end if;
  update public.venue_members set name = coalesce(nullif(trim(p_name), ''), name), phone = coalesce(p_phone, phone) where id = p_member;
end $$;

-- ---------- 學員用 ----------
create or replace function public.join_venue_student(p_code text, p_name text, p_phone text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid; m uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  select id into v from public.venues where student_code = upper(trim(p_code));
  if v is null then raise exception '場館邀請碼不正確'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception '請輸入你的名字'; end if;
  insert into public.venue_members(venue_id, user_id, name, phone) values (v, auth.uid(), trim(p_name), coalesce(p_phone, ''))
  on conflict (venue_id, user_id) do update set name = excluded.name
  returning id into m;
  return v;
end $$;

-- 學員看團課：人數、自己的狀態；看不到其他學員是誰
create or replace function public.member_classes(p_venue uuid, p_from text, p_to text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare m uuid; out jsonb;
begin
  select id into m from public.venue_members where venue_id = p_venue and user_id = auth.uid();
  if m is null then raise exception 'not allowed'; end if;
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') into out from (
    select g.id, g.title, g.date, g.time, g.dur, g.capacity, g.status,
           coalesce(vc.coach_name, '') as coach,
           (select count(*) from public.group_bookings b where b.class_id = g.id and b.status in ('booked','done','noshow')) as booked,
           (select b.status from public.group_bookings b where b.class_id = g.id and b.member_id = m) as mine
      from public.group_classes g
      left join public.venue_coaches vc on vc.venue_id = g.venue_id and vc.coach_id = g.coach_id
     where g.venue_id = p_venue and g.date between p_from and p_to
  ) r;
  return out;
end $$;

-- 報名：名額內直接成立，從最早到期、還有剩的團課方案扣
create or replace function public.book_class(p_class uuid) returns void
language plpgsql security definer set search_path = public as $$
declare g public.group_classes; m uuid; pk uuid; n int; cur text;
begin
  select * into g from public.group_classes where id = p_class for update;
  if g.id is null or g.status <> 'open' then raise exception '這堂課不開放報名'; end if;
  if (g.date || ' ' || g.time)::timestamp < (now() at time zone 'Asia/Taipei') then raise exception '這堂課已經開始了'; end if;
  select id into m from public.venue_members where venue_id = g.venue_id and user_id = auth.uid();
  if m is null then raise exception 'not allowed'; end if;
  select status into cur from public.group_bookings where class_id = p_class and member_id = m;
  if cur = 'booked' then return; end if;
  if cur in ('late','done','noshow') then raise exception '這堂課已經扣過堂，不能再報名'; end if;
  select count(*) into n from public.group_bookings where class_id = p_class and status = 'booked';
  if n >= g.capacity then raise exception '這堂課已經額滿'; end if;
  select p.id into pk from public.group_packages p
   where p.member_id = m and (p.expire = '' or p.expire >= g.date) and p.sessions > public.gpkg_used(p.id)
   order by nullif(p.expire, '') nulls last, p.buy_date limit 1;
  if pk is null then raise exception '團課堂數不足，請先跟場館購買'; end if;
  insert into public.group_bookings(class_id, member_id, package_id, status) values (p_class, m, pk, 'booked')
  on conflict (class_id, member_id) do update set status = 'booked', package_id = pk, updated_at = now();
end $$;

-- 取消報名：期限內不扣堂，超過期限扣 1 堂
create or replace function public.cancel_booking(p_class uuid) returns text
language plpgsql security definer set search_path = public as $$
declare g public.group_classes; m uuid; h int; st text;
begin
  select * into g from public.group_classes where id = p_class;
  select id into m from public.venue_members where venue_id = g.venue_id and user_id = auth.uid();
  if m is null then raise exception 'not allowed'; end if;
  if not exists (select 1 from public.group_bookings where class_id = p_class and member_id = m and status = 'booked') then
    raise exception '你沒有報名這堂課';
  end if;
  select coalesce((settings->>'groupCancelHours')::int, 12) into h from public.venues where id = g.venue_id;
  st := case when (now() at time zone 'Asia/Taipei') < (g.date || ' ' || g.time)::timestamp - make_interval(hours => h) then 'cancel' else 'late' end;
  update public.group_bookings set status = st, package_id = case when st = 'cancel' then null else package_id end, updated_at = now()
   where class_id = p_class and member_id = m;
  return st;
end $$;

-- 教練看自己被指派的團課（含報名名單）
create or replace function public.coach_group_classes(p_from text, p_to text) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') from (
    select g.id, g.title, g.date, g.time, g.dur, g.capacity, g.status, v.name as venue,
           (select coalesce(jsonb_agg(jsonb_build_object('name', m.name, 'st', b.status) order by m.name), '[]')
              from public.group_bookings b join public.venue_members m on m.id = b.member_id
             where b.class_id = g.id and b.status in ('booked','done','noshow')) as people
      from public.group_classes g join public.venues v on v.id = g.venue_id
     where g.coach_id = auth.uid() and g.date between p_from and p_to
  ) r
$$;

-- 場館行事曆：加上團課
create or replace function public.venue_calendar(p_venue uuid, p_from text, p_to text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare admin boolean := public.is_venue_admin(p_venue); out jsonb;
begin
  if not admin and not exists (select 1 from public.venue_coaches
      where venue_id = p_venue and coach_id = auth.uid() and status = 'active') then
    raise exception 'not allowed';
  end if;
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') into out from (
    select s.id::text as id, s.coach_id, vc.coach_name as coach, s.date, s.time,
           coalesce((s.data->>'dur')::int, 60) as dur,
           (s.coach_id = auth.uid()) as mine,
           coalesce((select bool_and(a->>'st' = 'cancel') from jsonb_array_elements(s.data->'attendees') a), false) as cancelled,
           case when exists (select 1 from jsonb_array_elements(s.data->'attendees') a join public.clients c on c.id = a->>'clientId'
                              where c.venue_id = p_venue) then 'venue' else 'coach' end as kind,
           case when admin then (
             select coalesce(jsonb_agg(jsonb_build_object('name', coalesce(c.data->>'name', ''), 'st', a->>'st')), '[]')
               from jsonb_array_elements(s.data->'attendees') a left join public.clients c on c.id = a->>'clientId'
           ) end as people,
           null::text as title, null::int as capacity, null::int as booked
      from public.sessions s
      join public.venue_coaches vc on vc.venue_id = s.venue_id and vc.coach_id = s.coach_id and vc.status in ('active', 'ended')
     where s.venue_id = p_venue and s.date between p_from and p_to
    union all
    select g.id::text, g.coach_id, coalesce(vc.coach_name, '未指派'), g.date, g.time, g.dur,
           (g.coach_id = auth.uid()), (g.status = 'cancel'), 'group',
           case when admin or g.coach_id = auth.uid() then (
             select coalesce(jsonb_agg(jsonb_build_object('name', m.name, 'st', b.status)), '[]')
               from public.group_bookings b join public.venue_members m on m.id = b.member_id
              where b.class_id = g.id and b.status in ('booked','done','noshow')
           ) end,
           g.title, g.capacity,
           (select count(*)::int from public.group_bookings b where b.class_id = g.id and b.status in ('booked','done','noshow'))
      from public.group_classes g
      left join public.venue_coaches vc on vc.venue_id = g.venue_id and vc.coach_id = g.coach_id
     where g.venue_id = p_venue and g.date between p_from and p_to
  ) r;
  return out;
end $$;

-- 場館看團課學員和方案
create or replace function public.venue_members_list(p_venue uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare out jsonb;
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  select coalesce(jsonb_agg(r order by r.name), '[]') into out from (
    select m.id, m.name, m.phone, (m.user_id is not null) as linked,
      (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'sessions', p.sessions, 'price', p.price, 'expire', p.expire,
          'buyDate', p.buy_date, 'used', public.gpkg_used(p.id)) order by p.buy_date), '[]')
         from public.group_packages p where p.member_id = m.id) as packages
    from public.venue_members m where m.venue_id = p_venue
  ) r;
  return out;
end $$;

revoke execute on function public.my_member_ids(), public.gpkg_used(uuid),
  public.venue_set_settings(uuid, jsonb, boolean),
  public.venue_save_class(uuid, uuid, text, text, text, integer, integer, uuid, jsonb, integer),
  public.venue_cancel_class(uuid), public.venue_mark_booking(uuid, uuid, text),
  public.venue_save_gpkg(uuid, uuid, uuid, integer, numeric, text), public.venue_member_update(uuid, text, text),
  public.join_venue_student(text, text, text), public.member_classes(uuid, text, text),
  public.book_class(uuid), public.cancel_booking(uuid), public.coach_group_classes(text, text),
  public.venue_members_list(uuid) from public, anon;
grant execute on function public.my_member_ids(), public.gpkg_used(uuid),
  public.venue_set_settings(uuid, jsonb, boolean),
  public.venue_save_class(uuid, uuid, text, text, text, integer, integer, uuid, jsonb, integer),
  public.venue_cancel_class(uuid), public.venue_mark_booking(uuid, uuid, text),
  public.venue_save_gpkg(uuid, uuid, uuid, integer, numeric, text), public.venue_member_update(uuid, text, text),
  public.join_venue_student(text, text, text), public.member_classes(uuid, text, text),
  public.book_class(uuid), public.cancel_booking(uuid), public.coach_group_classes(text, text),
  public.venue_members_list(uuid) to authenticated;
grant select on public.venue_members, public.group_packages, public.group_classes, public.group_bookings to authenticated;

-- 建立場館時一併產生學員邀請碼
create or replace function public.create_venue(p_name text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  if coalesce(trim(p_name), '') = '' then raise exception '請輸入場館名稱'; end if;
  insert into public.venues(name, owner, coach_code, student_code)
    values (trim(p_name), auth.uid(), public.venue_gen_code(), 'S' || substr(public.venue_gen_code(), 2)) returning id into v;
  insert into public.venue_admins(venue_id, user_id) values (v, auth.uid());
  return v;
end $$;

-- 現有場館補上學員邀請碼
update public.venues set student_code = 'S' || substr(public.venue_gen_code(), 2) where student_code is null;

do $$ declare t text; begin
  foreach t in array array['group_classes','group_bookings','group_packages','venue_members'] loop
    begin execute format('alter publication supabase_realtime add table public.%I', t);
    exception when duplicate_object then null; end;
  end loop;
end $$;

-- ========== 調整：教練每天加開時段、團課課費進報表 ==========
-- 學員看得到的教練資訊加上每天加開的時段（dayslots）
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
    union
    select g.date || ' ' || g.time from public.group_classes g
     where g.coach_id = cc and g.date >= today and g.status = 'open'
  ) t;
  return jsonb_build_object('coach', s->>'coach', 'slots', s->'slots', 'dayslots', coalesce(s->'dayslots', '{}'::jsonb), 'quiet', s->'quiet', 'busy', busy);
end $$;

-- 教練的團課：多回傳場館 id 和課費級距，報表才算得出團課課費
create or replace function public.coach_group_classes(p_from text, p_to text) returns jsonb
language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') from (
    select g.id, g.venue_id, g.title, g.date, g.time, g.dur, g.capacity, g.status, g.pay_tiers, v.name as venue,
           (select coalesce(jsonb_agg(jsonb_build_object('name', m.name, 'st', b.status) order by m.name), '[]')
              from public.group_bookings b join public.venue_members m on m.id = b.member_id
             where b.class_id = g.id and b.status in ('booked','done','noshow')) as people
      from public.group_classes g join public.venues v on v.id = g.venue_id
     where g.coach_id = auth.uid() and g.date between p_from and p_to
  ) r
$$;
