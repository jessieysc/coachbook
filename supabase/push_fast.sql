-- 教練手帳：通知即時送出。push_notify 排進佇列後馬上呼叫推播函式（送出動作在交易提交後才發生）；
-- 每分鐘的排程繼續當後援（補送失敗的、和延後到安靜時段結束的通知）。可重複執行。
-- 同一則通知就算被兩次呼叫同時送出，手機上也會因為相同 tag 被覆蓋成一則。
create extension if not exists pg_net;
create or replace function public.push_notify(p_user uuid, p_title text, p_body text, p_url text default './', p_not_before timestamptz default now(), p_dedupe text default null) returns void
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  if p_user is null then return; end if;
  insert into public.push_queue(user_id, title, body, url, not_before, dedupe)
  values (p_user, left(p_title, 80), left(p_body, 200), p_url, p_not_before, p_dedupe)
  on conflict (dedupe) do nothing;
  get diagnostics n = row_count;
  if n > 0 and p_not_before <= now() and p_dedupe is null then
    perform net.http_post(url := 'https://daxcwkgpkqkjypqkzlwu.supabase.co/functions/v1/push',
      headers := '{"Content-Type":"application/json"}'::jsonb, body := '{}'::jsonb);
  end if;
end $$;
revoke execute on function public.push_notify(uuid, text, text, text, timestamptz, text) from public, anon, authenticated;
