-- 教練手帳：一對二／小班「學員組」。一組人是一筆學員資料、一份方案，組員各自用自己的帳號綁定。
-- 取消或改期要全組同意（伺服器端檢查）。可重複執行。

create table if not exists public.client_users (
  client_id text not null references public.clients(id) on delete cascade,
  member_id text not null,
  user_id uuid references auth.users(id) on delete set null,
  invite_code text unique,
  primary key (client_id, member_id)
);
create index if not exists client_users_user_idx on public.client_users(user_id);
alter table public.client_users enable row level security;
drop policy if exists cu_read on public.client_users;
create policy cu_read on public.client_users for select to authenticated
  using (user_id = auth.uid() or exists (select 1 from public.clients c where c.id = client_id and c.coach_id = auth.uid()));
grant select on public.client_users to authenticated;

-- 學員能看的學員資料：自己綁定的，或自己所在的學員組
create or replace function public.my_client_ids() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct id), '{}') from (
    select id from public.clients where user_id = auth.uid()
    union select client_id from public.client_users where user_id = auth.uid()
  ) t
$$;
create or replace function public.my_coach_scope() returns text[]
language sql stable security definer set search_path = public as $$
  select coalesce(array_agg(distinct x), '{}') from (
    select id::text as x from public.coaches where id = auth.uid()
    union select coach_id::text from public.clients where id = any(public.my_client_ids())
  ) t
$$;
drop policy if exists student_read on public.clients;
create policy student_read on public.clients for select to authenticated using (id = any(public.my_client_ids()));

-- 教練幫組員產生邀請碼（已綁定的組員不再產生）
create or replace function public.coach_member_code(p_client text, p_member text) returns text
language plpgsql security definer set search_path = public as $$
declare code text; a text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'; i int; cur public.client_users;
begin
  if not exists (select 1 from public.clients where id = p_client and coach_id = auth.uid()) then raise exception 'not allowed'; end if;
  select * into cur from public.client_users where client_id = p_client and member_id = p_member;
  if cur.user_id is not null then return null; end if;
  if cur.invite_code is not null then return cur.invite_code; end if;
  loop
    code := '';
    for i in 1..6 loop code := code || substr(a, 1 + floor(random() * length(a))::int, 1); end loop;
    exit when not exists (select 1 from public.client_users where invite_code = code)
          and not exists (select 1 from public.clients where upper(invite_code) = code);
  end loop;
  insert into public.client_users(client_id, member_id, invite_code) values (p_client, p_member, code)
  on conflict (client_id, member_id) do update set invite_code = excluded.invite_code;
  return code;
end $$;

-- 綁定邀請碼：一位學員，或學員組裡的一位組員
create or replace function public.claim_invite(p_code text) returns text
language plpgsql security definer set search_path = public as $$
declare cid text;
begin
  if auth.uid() is null then raise exception 'not signed in'; end if;
  update public.clients set user_id = auth.uid(), invite_code = null
   where upper(invite_code) = upper(trim(p_code)) and user_id is null
   returning id into cid;
  if cid is null then
    update public.client_users set user_id = auth.uid(), invite_code = null
     where upper(invite_code) = upper(trim(p_code)) and user_id is null
     returning client_id into cid;
  end if;
  if cid is null then raise exception '邀請碼不正確或已經使用過'; end if;
  return cid;
end $$;

-- 學員改課：學員組的取消或改期，要全組同意（每個人只能替自己按同意）
create or replace function public.student_save_session(p_id text, p_data jsonb, p_client_ids text[]) returns void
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

revoke execute on function public.coach_member_code(text, text) from public, anon;
grant execute on function public.coach_member_code(text, text) to authenticated;
