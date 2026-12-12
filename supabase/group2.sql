-- 教練手帳：團課方案兩種（堂數、期間）＋ 學員在 App 申請購買。在 group.sql 之後執行，可重複執行。

alter table public.group_packages add column if not exists kind text not null default 'count';
alter table public.group_packages add column if not exists start_date text not null default '';
alter table public.group_packages add column if not exists name text not null default '';
alter table public.group_packages alter column sessions drop not null;
alter table public.group_packages drop constraint if exists group_packages_sessions_check;
alter table public.group_packages drop constraint if exists group_packages_kind_check;
alter table public.group_packages add constraint group_packages_kind_check check (kind in ('count','period'));
alter table public.group_packages add constraint group_packages_sessions_check
  check ((kind = 'count' and sessions > 0) or (kind = 'period' and start_date <> '' and expire <> ''));

-- 學員在 App 申請購買的紀錄（場館確認收款後才開通）
create table if not exists public.group_orders (
  id uuid primary key default gen_random_uuid(),
  venue_id uuid not null references public.venues(id) on delete cascade,
  member_id uuid not null references public.venue_members(id) on delete cascade,
  plan jsonb not null,
  status text not null default 'pending' check (status in ('pending','done','rejected','cancel')),
  created_at timestamptz not null default now()
);
alter table public.group_orders enable row level security;
drop policy if exists go_read on public.group_orders;
create policy go_read on public.group_orders for select to authenticated
  using (member_id = any(public.my_member_ids()) or public.is_venue_admin(venue_id));
grant select on public.group_orders to authenticated;

-- 學員申請購買場館公開的方案（方案存在 venues.settings.gplans）
create or replace function public.member_order(p_venue uuid, p_plan text) returns void
language plpgsql security definer set search_path = public as $$
declare m uuid; pl jsonb;
begin
  select id into m from public.venue_members where venue_id = p_venue and user_id = auth.uid();
  if m is null then raise exception 'not allowed'; end if;
  select x into pl from public.venues v, jsonb_array_elements(coalesce(v.settings->'gplans', '[]'::jsonb)) x
   where v.id = p_venue and x->>'id' = p_plan;
  if pl is null then raise exception '這個方案已經下架了'; end if;
  if exists (select 1 from public.group_orders where member_id = m and status = 'pending' and plan->>'id' = p_plan) then
    raise exception '已經申請過這個方案，請等場館確認';
  end if;
  insert into public.group_orders(venue_id, member_id, plan) values (p_venue, m, pl);
end $$;

create or replace function public.member_cancel_order(p_order uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.group_orders set status = 'cancel'
   where id = p_order and status = 'pending' and member_id = any(public.my_member_ids());
end $$;

-- 新增或修改學員的團課方案（兩種）
create or replace function public.venue_save_gpkg2(p_venue uuid, p_id uuid, p_member uuid, p_kind text, p_name text,
  p_sessions integer, p_price numeric, p_start text, p_expire text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  if p_kind not in ('count','period') or p_price < 0 then raise exception 'bad values'; end if;
  if p_kind = 'count' and coalesce(p_sessions, 0) < 1 then raise exception '請填堂數'; end if;
  if p_kind = 'period' and (coalesce(p_start, '') = '' or coalesce(p_expire, '') = '' or p_expire < p_start) then
    raise exception '請填正確的開始和結束日期';
  end if;
  if p_id is null then
    if not exists (select 1 from public.venue_members where id = p_member and venue_id = p_venue) then raise exception 'not allowed'; end if;
    insert into public.group_packages(venue_id, member_id, kind, name, sessions, price, start_date, expire)
    values (p_venue, p_member, p_kind, coalesce(p_name, ''), case when p_kind = 'count' then p_sessions end, p_price,
            coalesce(p_start, ''), coalesce(p_expire, ''));
  else
    if p_kind = 'count' and p_sessions < public.gpkg_used(p_id) then raise exception '堂數不能少於已使用的堂數'; end if;
    update public.group_packages set kind = p_kind, name = coalesce(p_name, ''), sessions = case when p_kind = 'count' then p_sessions end,
      price = p_price, start_date = coalesce(p_start, ''), expire = coalesce(p_expire, '')
     where id = p_id and venue_id = p_venue;
  end if;
end $$;

-- 場館確認收款並開通（或婉拒）
create or replace function public.venue_order_done(p_order uuid, p_action text, p_start text) returns void
language plpgsql security definer set search_path = public as $$
declare o public.group_orders; d int; st text;
begin
  select * into o from public.group_orders where id = p_order;
  if o.id is null or not public.is_venue_admin(o.venue_id) then raise exception 'not allowed'; end if;
  if o.status <> 'pending' then raise exception '這筆申請已經處理過了'; end if;
  if p_action = 'reject' then update public.group_orders set status = 'rejected' where id = p_order; return; end if;
  st := coalesce(nullif(p_start, ''), to_char(now() at time zone 'Asia/Taipei', 'YYYY-MM-DD'));
  d := coalesce((o.plan->>'days')::int, 0);
  if o.plan->>'kind' = 'period' then
    perform public.venue_save_gpkg2(o.venue_id, null, o.member_id, 'period', o.plan->>'name', null, (o.plan->>'price')::numeric,
      st, to_char(st::date + greatest(d, 1) - 1, 'YYYY-MM-DD'));
  else
    perform public.venue_save_gpkg2(o.venue_id, null, o.member_id, 'count', o.plan->>'name', (o.plan->>'sessions')::int, (o.plan->>'price')::numeric,
      st, case when d > 0 then to_char(st::date + d - 1, 'YYYY-MM-DD') else '' end);
  end if;
  update public.group_orders set status = 'done' where id = p_order;
end $$;

-- 報名：期間方案優先（不扣堂數），再用最早到期、還有剩的堂數方案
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
   where p.member_id = m and (
         (p.kind = 'period' and p.start_date <= g.date and p.expire >= g.date)
      or (p.kind = 'count' and (p.expire = '' or p.expire >= g.date) and p.sessions > public.gpkg_used(p.id)))
   order by (p.kind = 'period') desc, nullif(p.expire, '') nulls last, p.buy_date limit 1;
  if pk is null then raise exception '沒有可以用的團課方案，請先購買'; end if;
  insert into public.group_bookings(class_id, member_id, package_id, status) values (p_class, m, pk, 'booked')
  on conflict (class_id, member_id) do update set status = 'booked', package_id = pk, updated_at = now();
end $$;

-- 場館看團課學員：方案加上種類、名稱、開始日；另外列出待確認的購買申請
create or replace function public.venue_members_list(p_venue uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare out jsonb;
begin
  if not public.is_venue_admin(p_venue) then raise exception 'not allowed'; end if;
  select coalesce(jsonb_agg(r order by r.name), '[]') into out from (
    select m.id, m.name, m.phone, (m.user_id is not null) as linked,
      (select coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'kind', p.kind, 'name', p.name, 'sessions', p.sessions, 'price', p.price,
          'start', p.start_date, 'expire', p.expire, 'buyDate', p.buy_date, 'used', public.gpkg_used(p.id)) order by p.buy_date), '[]')
         from public.group_packages p where p.member_id = m.id) as packages,
      (select coalesce(jsonb_agg(jsonb_build_object('id', o.id, 'plan', o.plan, 'at', o.created_at) order by o.created_at), '[]')
         from public.group_orders o where o.member_id = m.id and o.status = 'pending') as orders
    from public.venue_members m where m.venue_id = p_venue
  ) r;
  return out;
end $$;

revoke execute on function public.member_order(uuid, text), public.member_cancel_order(uuid),
  public.venue_save_gpkg2(uuid, uuid, uuid, text, text, integer, numeric, text, text),
  public.venue_order_done(uuid, text, text) from public, anon;
grant execute on function public.member_order(uuid, text), public.member_cancel_order(uuid),
  public.venue_save_gpkg2(uuid, uuid, uuid, text, text, integer, numeric, text, text),
  public.venue_order_done(uuid, text, text) to authenticated;

do $$ begin
  begin execute 'alter publication supabase_realtime add table public.group_orders';
  exception when duplicate_object then null; end;
end $$;

-- 學員看得到的場館資訊：名稱、取消期限、公開的團課方案（看不到邀請碼）
create or replace function public.member_venue_info(p_venue uuid) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare out jsonb;
begin
  if not exists (select 1 from public.venue_members where venue_id = p_venue and user_id = auth.uid()) then raise exception 'not allowed'; end if;
  select jsonb_build_object('name', v.name, 'settings', jsonb_build_object(
           'groupCancelHours', coalesce((v.settings->>'groupCancelHours')::int, 12),
           'gplans', coalesce(v.settings->'gplans', '[]'::jsonb)))
    into out from public.venues v where v.id = p_venue;
  return out;
end $$;
revoke execute on function public.member_venue_info(uuid) from public, anon;
grant execute on function public.member_venue_info(uuid) to authenticated;
