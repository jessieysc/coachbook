-- 教練手帳：學員可以在教練確認前改時間或取消申請；場館可選擇學員看不看得到團課教練。可重複執行。

create or replace function public.student_add_request(p_id text, p_client text, p_data jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare st text := case when p_data->>'status' = 'withdrawn' then 'withdrawn' else 'pending' end;
begin
  if not (p_client = any(public.my_client_ids())) then raise exception 'not allowed'; end if;
  insert into public.requests(id, coach_id, client_id, data)
    values (p_id, (select coach_id from public.clients where id = p_client), p_client, p_data || jsonb_build_object('status', st))
    on conflict (id) do update
      set data = public.requests.data || jsonb_build_object('date', p_data->>'date', 'time', p_data->>'time', 'status', st)
      where public.requests.client_id = p_client and public.requests.data->>'status' = 'pending';
end $$;

create or replace function public.member_classes(p_venue uuid, p_from text, p_to text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare m uuid; show boolean; out jsonb;
begin
  select id into m from public.venue_members where venue_id = p_venue and user_id = auth.uid();
  if m is null then raise exception 'not allowed'; end if;
  select coalesce((settings->>'groupShowCoach')::boolean, true) into show from public.venues where id = p_venue;
  select coalesce(jsonb_agg(r order by r.date, r.time), '[]') into out from (
    select g.id, g.title, g.date, g.time, g.dur, g.capacity, g.status,
           case when show then coalesce(vc.coach_name, '') else '' end as coach,
           (select count(*) from public.group_bookings b where b.class_id = g.id and b.status in ('booked','done','noshow')) as booked,
           (select b.status from public.group_bookings b where b.class_id = g.id and b.member_id = m) as mine
      from public.group_classes g
      left join public.venue_coaches vc on vc.venue_id = g.venue_id and vc.coach_id = g.coach_id
     where g.venue_id = p_venue and g.date between p_from and p_to
  ) r;
  return out;
end $$;
