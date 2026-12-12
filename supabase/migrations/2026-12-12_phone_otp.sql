-- SMS codes for sign-up and password reset (2026-12-12, the owner's ask:
-- "a mobile SMS sender to register new users and reset password OTP",
-- MsgOwl, the phone code alone is enough).
--
-- Only the phone-otp edge function (service role) reads or writes this
-- table: RLS is on with no policies, so the browser can't see it. The code
-- itself is never stored, only a SHA-256 of it with a server-side pepper.
create table if not exists public.phone_otps (
  id          bigint generated always as identity primary key,
  phone       text        not null,            -- 7 local digits, e.g. 7771234
  purpose     text        not null check (purpose in ('signup','reset')),
  code_hash   text        not null,
  ip          text,
  attempts    int         not null default 0,  -- wrong tries on this code
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null,
  used_at     timestamptz
);
create index if not exists phone_otps_phone_idx on public.phone_otps (phone, created_at desc);
create index if not exists phone_otps_ip_idx    on public.phone_otps (ip, created_at desc);
create index if not exists phone_otps_time_idx  on public.phone_otps (created_at desc);

alter table public.phone_otps enable row level security;
revoke all on public.phone_otps from anon, authenticated;

-- Old rows are only needed for the hourly limits: keep a day.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.unschedule(jobid) from cron.job where jobname = 'purge-phone-otps';
    perform cron.schedule('purge-phone-otps', '17 * * * *',
      $q$delete from public.phone_otps where created_at < now() - interval '1 day'$q$);
  end if;
end $$;
