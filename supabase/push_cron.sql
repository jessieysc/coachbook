-- 教練手帳：每分鐘呼叫推播函式送出通知；每天清掉 7 天前已送出的通知。可重複執行。
create extension if not exists pg_net;
create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname in ('coachbook-push', 'coachbook-push-clean');
select cron.schedule('coachbook-push', '* * * * *',
  $$select net.http_post(url := 'https://daxcwkgpkqkjypqkzlwu.supabase.co/functions/v1/push', headers := '{"Content-Type":"application/json"}'::jsonb, body := '{}'::jsonb)$$);
select cron.schedule('coachbook-push-clean', '17 3 * * *',
  $$delete from public.push_queue where sent_at < now() - interval '7 days'$$);
