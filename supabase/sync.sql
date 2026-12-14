-- 教練手帳：資料不會因為網路不穩或同時修改而不見。可重複執行。
-- 1. 每筆課程、學員、方案、預約都有版本號 rev，每次修改自動 +1。App 存檔時會帶著「我拿到的是第幾版」，
--    雲端已經被別人改過的話就不會直接蓋掉，而是先把兩邊的修改合併再存。
do $$ declare t text; begin
  foreach t in array array['sessions','clients','packages','requests'] loop
    execute format('alter table public.%I add column if not exists rev bigint not null default 0', t);
  end loop;
end $$;
create or replace function public.bump_rev() returns trigger language plpgsql as $$
begin new.rev := coalesce(old.rev, 0) + 1; return new; end $$;
do $$ declare t text; begin
  foreach t in array array['sessions','clients','packages','requests'] loop
    execute format('drop trigger if exists bump_rev on public.%I', t);
    execute format('create trigger bump_rev before update on public.%I for each row execute function public.bump_rev()', t);
  end loop;
end $$;

-- 2. 學員存課程時帶版本號；版本不對就回 conflict，App 會先合併再存
drop function if exists public.student_save_session(text, jsonb, text[]);
create or replace function public.student_save_session(p_id text, p_data jsonb, p_client_ids text[], p_rev bigint default null) returns void
language plpgsql security definer set search_path = public as $$
declare mine text[] := public.my_client_ids(); old public.sessions; cc uuid; others_old jsonb; others_new jsonb;
  att jsonb; oatt jsonb; nm int; myms text[]; oldby text[]; newby text[];
begin
  select coalesce(array_agg(a->>'clientId'), '{}') into p_client_ids from jsonb_array_elements(p_data->'attendees') a;
  select * into old from public.sessions where id = p_id;
  if old.id is null then
    if coalesce(array_length(p_client_ids,1),0) <> 1 or not (p_client_ids[1] = any(mine))
       or p_data->'attendees'->0->>'st' <> 'booked' then raise exception 'not allowed'; end if;
    select coach_id into cc from public.clients where id = p_client_ids[1];
    insert into public.sessions(id, coach_id, client_ids, date, time, data)
      values (p_id, cc, p_client_ids, p_data->>'date', p_data->>'time', p_data);
    return;
  end if;
  if not (old.client_ids && mine) then raise exception 'not allowed'; end if;
  if p_rev is not null and old.rev <> p_rev then raise exception 'conflict'; end if;
  select coalesce(jsonb_agg(a order by a->>'clientId'), '[]') into others_old
    from jsonb_array_elements(old.data->'attendees') a where not (a->>'clientId' = any(mine));
  select coalesce(jsonb_agg(a order by a->>'clientId'), '[]') into others_new
    from jsonb_array_elements(p_data->'attendees') a where not (a->>'clientId' = any(mine));
  if others_old <> others_new then raise exception 'cannot change other students'; end if;
  if (old.date <> p_data->>'date' or old.time <> p_data->>'time') and jsonb_array_length(old.data->'attendees') > 1 then
    raise exception 'cannot move a group session';
  end if;
  for att in select a from jsonb_array_elements(p_data->'attendees') a where a->>'clientId' = any(mine) loop
    select coalesce(jsonb_array_length(data->'members'), 0) into nm from public.clients where id = att->>'clientId';
    if nm > 1 then
      select a into oatt from jsonb_array_elements(old.data->'attendees') a where a->>'clientId' = att->>'clientId';
      select coalesce(array_agg(member_id), '{}') into myms from public.client_users where client_id = att->>'clientId' and user_id = auth.uid();
      oldby := array(select jsonb_array_elements_text(coalesce(oatt->'req'->'by', '[]'::jsonb)));
      newby := array(select jsonb_array_elements_text(coalesce(att->'req'->'by', '[]'::jsonb)));
      if exists (select 1 from unnest(newby) x where not (x = any(oldby)) and not (x = any(myms))) then
        raise exception '只能替自己按同意';
      end if;
      if (coalesce(oatt->>'st', '') = 'booked' and att->>'st' in ('cancel', 'late'))
         or old.date <> p_data->>'date' or old.time <> p_data->>'time' then
        if (select count(distinct x) from unnest(oldby || myms) x) < nm then
          raise exception '要所有組員都同意才能取消或改期';
        end if;
      end if;
    end if;
  end loop;
  update public.sessions set data = p_data, client_ids = p_client_ids, date = p_data->>'date', time = p_data->>'time', updated_at = now()
   where id = p_id;
end $$;
revoke execute on function public.student_save_session(text, jsonb, text[], bigint) from public, anon;
grant execute on function public.student_save_session(text, jsonb, text[], bigint) to authenticated;

-- 3. 每天凌晨 3 點（台灣時間）自動備份，保留 7 天。backup 這個 schema 不會開放給 App 讀寫。
create schema if not exists backup;
revoke all on schema backup from public, anon, authenticated;
create table if not exists backup.snapshots (
  id bigserial primary key,
  taken_at timestamptz not null default now(),
  tbl text not null,
  rows jsonb not null
);
create index if not exists snapshots_taken_idx on backup.snapshots(taken_at);
create or replace function backup.take() returns void language plpgsql security definer set search_path = public as $$
declare t text;
begin
  foreach t in array array['coaches','clients','client_private','packages','sessions','requests','messages','feed','client_users',
    'venues','venue_admins','venue_coaches','venue_members','group_packages','group_classes','group_bookings','group_orders'] loop
    if to_regclass('public.' || t) is not null then
      execute format('insert into backup.snapshots(tbl, rows) select %L, coalesce(jsonb_agg(to_jsonb(x)), ''[]''::jsonb) from public.%I x', t, t);
    end if;
  end loop;
  delete from backup.snapshots where taken_at < now() - interval '7 days 12 hours';
end $$;
revoke execute on function backup.take() from public, anon, authenticated;
select cron.unschedule('coachbook-backup') where exists (select 1 from cron.job where jobname = 'coachbook-backup');
select cron.schedule('coachbook-backup', '0 19 * * *', 'select backup.take()');
select backup.take();
