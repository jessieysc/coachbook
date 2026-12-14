-- 教練手帳：團課「學員看不看得到教練」改成每堂課自己設定，預設看不到。可重複執行。
alter table public.group_classes add column if not exists show_coach boolean not null default false;

drop function if exists public.venue_save_class(uuid, uuid, text, text, text, integer, integer, uuid, jsonb, integer);
create or replace function public.venue_save_class(p_venue uuid, p_id uuid, p_title text, p_date text, p_time text, p_dur integer,
  p_capacity integer, p_coach uuid, p_tiers jsonb, p_weeks integer, p_show_coach boolean default false) returns void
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
      coach_id = p_coach, pay_tiers = p_tiers, show_coach = coalesce(p_show_coach, false) where id = p_id and venue_id = p_venue;
    return;
  end if;
  for i in 0 .. greatest(coalesce(p_weeks, 1), 1) - 1 loop
    insert into public.group_classes(venue_id, title, date, time, dur, capacity, coach_id, pay_tiers, show_coach)
    values (p_venue, p_title, to_char(p_date::date + i * 7, 'YYYY-MM-DD'), p_time, p_dur, p_capacity, p_coach, p_tiers, coalesce(p_show_coach, false));
  end loop;
end $$;
revoke execute on function public.venue_save_class(uuid, uuid, text, text, text, integer, integer, uuid, jsonb, integer, boolean) from public, anon;
grant execute on function public.venue_save_class(uuid, uuid, text, text, text, integer, integer, uuid, jsonb, integer, boolean) to authenticated;

-- 學員看到的團課：只有該堂課設定公開時才給教練名字（在伺服器端擋，名字不會送到學員手機）
create or replace function public.member_classes(p_venue uuid, p_from text, p_to text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare m uuid; out jsonb;
begin
  select id into m from public.venue_members where venue_id = p_venue and user_id = auth.uid();
  if m is null then raise exception 'not allowed'; end if;
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') into out from (
    select g.id, g.title, g.date, g.time, g.dur, g.capacity, g.status,
           case when g.show_coach then coalesce(vc.coach_name, '') else '' end as coach,
           (select count(*) from public.group_bookings b where b.class_id = g.id and b.status in ('booked','done','noshow')) as booked,
           (select b.status from public.group_bookings b where b.class_id = g.id and b.member_id = m) as mine
      from public.group_classes g
      left join public.venue_coaches vc on vc.venue_id = g.venue_id and vc.coach_id = g.coach_id
     where g.venue_id = p_venue and g.date between p_from and p_to
  ) r;
  return out;
end $$;
