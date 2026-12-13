-- 教練手帳：推播通知。可重複執行。
-- 流程：資料庫事件 → push_queue 排隊 → 每分鐘排程呼叫 Edge Function「push」送出。

-- 推播金鑰（由 Edge Function 第一次執行時自己產生，只有伺服器讀得到）
create table if not exists public.push_config (id int primary key default 1 check (id = 1), public_key text not null, private_jwk jsonb not null);
alter table public.push_config enable row level security;
revoke all on public.push_config from anon, authenticated;

-- 每支手機的通知地址
create table if not exists public.push_subs (
  endpoint text primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  p256dh text not null, auth text not null,
  created_at timestamptz not null default now()
);
create index if not exists push_subs_user_idx on public.push_subs(user_id);
alter table public.push_subs enable row level security;
revoke all on public.push_subs from anon, authenticated;

-- 待送通知
create table if not exists public.push_queue (
  id bigserial primary key,
  user_id uuid not null,
  title text not null, body text not null, url text not null default './',
  dedupe text unique,
  not_before timestamptz not null default now(),
  sent_at timestamptz,
  created_at timestamptz not null default now()
);
create index if not exists push_queue_due_idx on public.push_queue(not_before) where sent_at is null;
alter table public.push_queue enable row level security;
revoke all on public.push_queue from anon, authenticated;

create or replace function public.push_public_key() returns text
language sql stable security definer set search_path = public as $$ select public_key from public.push_config where id = 1 $$;

create or replace function public.push_subscribe(p_endpoint text, p_p256dh text, p_auth text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  insert into public.push_subs(endpoint, user_id, p256dh, auth) values (p_endpoint, auth.uid(), p_p256dh, p_auth)
  on conflict (endpoint) do update set user_id = auth.uid(), p256dh = excluded.p256dh, auth = excluded.auth;
end $$;
create or replace function public.push_unsubscribe(p_endpoint text) returns void
language sql security definer set search_path = public as $$ delete from public.push_subs where endpoint = p_endpoint and user_id = auth.uid() $$;

-- 排一則通知
create or replace function public.push_notify(p_user uuid, p_title text, p_body text, p_url text default './', p_not_before timestamptz default now(), p_dedupe text default null) returns void
language plpgsql security definer set search_path = public as $$
begin
  if p_user is null then return; end if;
  insert into public.push_queue(user_id, title, body, url, not_before, dedupe)
  values (p_user, left(p_title, 80), left(p_body, 200), p_url, p_not_before, p_dedupe)
  on conflict (dedupe) do nothing;
end $$;

-- 一位學員（或學員組）綁定的所有帳號
create or replace function public.client_user_ids(p_client text) returns uuid[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct u) filter (where u is not null), '{}') from (
    select user_id as u from public.clients where id = p_client
    union select user_id from public.client_users where client_id = p_client
  ) t
$$;

-- 教練休息時段結束的時間（不在休息時段就是現在）
create or replace function public.coach_quiet_until(p_coach uuid) returns timestamptz
language plpgsql stable security definer set search_path = public as $$
declare q jsonb; s time; e time; nowt timestamp := now() at time zone 'Asia/Taipei'; t time := (now() at time zone 'Asia/Taipei')::time; endts timestamp;
begin
  select settings->'quiet' into q from public.coaches where id = p_coach;
  if q is null or jsonb_array_length(q) < 2 then return now(); end if;
  s := (q->>0)::time; e := (q->>1)::time;
  if s = e then return now(); end if;
  if s < e then
    if t >= s and t < e then endts := nowt::date + e; else return now(); end if;
  else
    if t >= s then endts := nowt::date + 1 + e; elsif t < e then endts := nowt::date + e; else return now(); end if;
  end if;
  return endts at time zone 'Asia/Taipei';
end $$;

-- ===== 事件 → 通知 =====
-- 訊息：學員傳的 → 教練（休息時段延後）和同組其他組員；教練或系統傳的 → 學員
create or replace function public.push_on_message() returns trigger
language plpgsql security definer set search_path = public as $$
declare cname text; who text; u uuid;
begin
  select coalesce(data->>'name', '學員') into cname from public.clients where id = new.client_id;
  if new.data->>'from' = 'client' then
    who := coalesce(new.data->>'byName', cname);
    perform public.push_notify(new.coach_id, who, coalesce(new.data->>'text', ''), './?go=msg', public.coach_quiet_until(new.coach_id));
    foreach u in array public.client_user_ids(new.client_id) loop
      if u is distinct from auth.uid() then perform public.push_notify(u, who, coalesce(new.data->>'text', ''), './?go=msg'); end if;
    end loop;
  elsif new.data->>'from' in ('coach', 'sys') then
    foreach u in array public.client_user_ids(new.client_id) loop
      perform public.push_notify(u, case when new.data->>'from' = 'sys' then '課程通知' else '教練' end, coalesce(new.data->>'text', ''), './?go=msg');
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists push_on_message on public.messages;
create trigger push_on_message after insert on public.messages for each row execute function public.push_on_message();

-- 學員動態（申請預約、改時間、取消、改期）→ 教練；學員組的取消／改期申請 → 其他組員
create or replace function public.push_on_feed() returns trigger
language plpgsql security definer set search_path = public as $$
declare t text := coalesce(new.data->>'text', ''); u uuid; cid text := new.client_id;
begin
  if auth.uid() is not distinct from new.coach_id then return null; end if;
  perform public.push_notify(new.coach_id, '學員動態', t, './?go=today');
  if t like '%等其他組員同意%' and cid is not null then
    foreach u in array public.client_user_ids(cid) loop
      if u is distinct from auth.uid() then perform public.push_notify(u, '等你同意', t, './'); end if;
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists push_on_feed on public.feed;
create trigger push_on_feed after insert on public.feed for each row execute function public.push_on_feed();

-- 團課被取消 → 已報名的學員
create or replace function public.push_on_class() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if new.status = 'cancel' and old.status <> 'cancel' then
    for r in select m.user_id from public.group_bookings b join public.venue_members m on m.id = b.member_id
              where b.class_id = new.id and b.status = 'booked' loop
      perform public.push_notify(r.user_id, '團課取消', new.date || ' ' || new.time || '「' || new.title || '」取消了，不會扣堂', './');
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists push_on_class on public.group_classes;
create trigger push_on_class after update on public.group_classes for each row execute function public.push_on_class();

-- 團課方案：學員申請 → 場館；開通或婉拒 → 學員
create or replace function public.push_on_order() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record; mu uuid; mn text;
begin
  select user_id, name into mu, mn from public.venue_members where id = new.member_id;
  if tg_op = 'INSERT' then
    for r in select user_id from public.venue_admins where venue_id = new.venue_id loop
      perform public.push_notify(r.user_id, '團課方案申請', mn || ' 申請購買「' || coalesce(nullif(new.plan->>'name', ''), '團課方案') || '」', './?go=vstu');
    end loop;
  elsif new.status <> old.status and new.status in ('done', 'rejected') then
    perform public.push_notify(mu, '團課方案', case when new.status = 'done' then '「' || coalesce(nullif(new.plan->>'name', ''), '團課方案') || '」已經開通，可以報名團課了' else '場館婉拒了你的購買申請' end, './?go=mme');
  end if;
  return null;
end $$;
drop trigger if exists push_on_order on public.group_orders;
create trigger push_on_order after insert or update on public.group_orders for each row execute function public.push_on_order();

-- 合約：場館送出 → 教練；教練簽署 → 場館
create or replace function public.push_on_contract() returns trigger
language plpgsql security definer set search_path = public as $$
declare r record; vn text;
begin
  if new.status = old.status then return null; end if;
  select name into vn from public.venues where id = new.venue_id;
  if new.status = 'pending' then
    perform public.push_notify(new.coach_id, '合約待簽署', vn || ' 送出合約給你，請到設定查看並簽署', './?go=settings');
  elsif new.status = 'active' then
    for r in select user_id from public.venue_admins where venue_id = new.venue_id loop
      perform public.push_notify(r.user_id, '合約已簽署', new.coach_name || ' 已簽署合約', './?go=vcoach');
    end loop;
  end if;
  return null;
end $$;
drop trigger if exists push_on_contract on public.venue_coaches;
create trigger push_on_contract after update on public.venue_coaches for each row execute function public.push_on_contract();

-- 上課前 2 小時提醒（排程每分鐘呼叫）
create or replace function public.push_enqueue_reminders() returns void
language plpgsql security definer set search_path = public as $$
declare r record; u uuid; lo timestamp := (now() at time zone 'Asia/Taipei') + interval '110 minutes'; hi timestamp := (now() at time zone 'Asia/Taipei') + interval '125 minutes';
begin
  for r in select s.id, s.date, s.time, s.data, a->>'clientId' as cid from public.sessions s, jsonb_array_elements(s.data->'attendees') a
            where s.date in (to_char(lo, 'YYYY-MM-DD'), to_char(hi, 'YYYY-MM-DD')) and a->>'st' = 'booked'
              and (s.date || ' ' || s.time)::timestamp between lo and hi loop
    foreach u in array public.client_user_ids(r.cid) loop
      perform public.push_notify(u, '上課提醒', '今天 ' || r.time || ' 有課' || coalesce('・' || nullif(r.data->>'venue', ''), ''), './', now(), 'rem:' || r.id || ':' || u);
    end loop;
  end loop;
  for r in select g.id, g.time, g.title, m.user_id from public.group_classes g join public.group_bookings b on b.class_id = g.id and b.status = 'booked'
            join public.venue_members m on m.id = b.member_id
            where g.status = 'open' and g.date in (to_char(lo, 'YYYY-MM-DD'), to_char(hi, 'YYYY-MM-DD'))
              and (g.date || ' ' || g.time)::timestamp between lo and hi loop
    perform public.push_notify(r.user_id, '團課提醒', '今天 ' || r.time || '「' || r.title || '」', './', now(), 'grem:' || r.id || ':' || r.user_id);
  end loop;
end $$;

revoke execute on function public.push_notify(uuid, text, text, text, timestamptz, text), public.client_user_ids(text),
  public.coach_quiet_until(uuid), public.push_enqueue_reminders() from public, anon, authenticated;
revoke execute on function public.push_public_key(), public.push_subscribe(text, text, text), public.push_unsubscribe(text) from public, anon;
grant execute on function public.push_public_key(), public.push_subscribe(text, text, text), public.push_unsubscribe(text) to authenticated;

-- 伺服器（Edge Function 用的 service_role）可以讀寫推播表格
grant select, insert, update, delete on public.push_config, public.push_subs, public.push_queue to service_role;
grant usage, select on sequence public.push_queue_id_seq to service_role;
grant execute on function public.push_enqueue_reminders() to service_role;
