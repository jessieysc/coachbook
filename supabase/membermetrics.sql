-- 教練手帳：一對二／小班的身體數據每位組員分開記。學員只能改自己那一份。可重複執行。
create or replace function public.student_set_member_metrics(p_client text, p_member text, p_metrics jsonb) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not exists (select 1 from public.client_users where client_id = p_client and member_id = p_member and user_id = auth.uid()) then
    raise exception 'not allowed';
  end if;
  if jsonb_typeof(p_metrics) <> 'array' then raise exception 'bad values'; end if;
  update public.clients
     set data = jsonb_set(data, '{members}', (
           select coalesce(jsonb_agg(case when m->>'id' = p_member then m || jsonb_build_object('metrics', p_metrics) else m end order by ord), '[]'::jsonb)
             from jsonb_array_elements(coalesce(data->'members', '[]'::jsonb)) with ordinality as x(m, ord))),
         updated_at = now()
   where id = p_client;
end $$;
revoke execute on function public.student_set_member_metrics(text, text, jsonb) from public, anon;
grant execute on function public.student_set_member_metrics(text, text, jsonb) to authenticated;
