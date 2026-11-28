-- Virtual (online) visits: staff record a visit without a scan, for sessions held online.
--
-- - visit_ledger.method says HOW a check-in happened: 'scan' (QR pass/card at the desk) or
--   'virtual' (recorded by staff for an online session). Only set on 'deduct' rows.
-- - visit_ledger.request_id makes a recorded visit idempotent: the same form submitted twice
--   (double click, retry) is one visit, never two.
-- - The deduction rules live in ONE place, record_visit_for_account() (hard rule 5): lock the
--   account, duplicate guard, soonest-expiring package first. record_visit() (scanner, kiosk)
--   and record_virtual_visit() (client page) are thin wrappers around it.
-- - Server-only, like every business function: revoked from browsers, granted to service_role.

alter table visit_ledger
  add column method     text check (method in ('scan', 'virtual')),
  add column request_id uuid;

create unique index visit_ledger_request_uidx on visit_ledger (request_id) where request_id is not null;

-- every check-in before this migration was a scan
update visit_ledger set method = 'scan' where kind = 'deduct' and method is null;

-- ------------------------------------------------------------------
-- The shared deduction (never call from the app directly; use the two wrappers)
-- ------------------------------------------------------------------
create or replace function record_visit_for_account(
  p_account     uuid,
  p_provider_id uuid,
  p_user_id     uuid,
  p_force       boolean,
  p_method      text,
  p_credential  uuid,
  p_request_id  uuid
)
returns table (
  result       text,
  ledger_id    bigint,
  client_name  text,
  remaining    integer,
  next_expiry  timestamptz
)
language plpgsql
as $$
declare
  v_name       text;
  v_purchase   uuid;
  v_ledger     bigint;
  v_remaining  integer;
  v_expiry     timestamptz;
  v_any_left   boolean;
begin
  if p_method not in ('scan', 'virtual') then
    raise exception 'unknown check-in method %', p_method;
  end if;

  -- serialize all check-ins for this account so two devices can't double-spend a visit
  perform 1 from visit_accounts where id = p_account and provider_id = p_provider_id for update;
  if not found then
    return query select 'unknown_code'::text, null::bigint, null::text, null::int, null::timestamptz;
    return;
  end if;

  select cl.full_name into v_name
    from visit_accounts a join clients cl on cl.id = a.client_id
   where a.id = p_account;

  -- the same request again (double click, retry): return the visit already recorded
  if p_request_id is not null then
    select id into v_ledger from visit_ledger
     where request_id = p_request_id and visit_account_id = p_account and kind = 'deduct';
    if found then
      select ab.usable_visits, ab.next_expiry into v_remaining, v_expiry
        from account_balances ab where ab.visit_account_id = p_account;
      return query select 'ok'::text, v_ledger, v_name, v_remaining, v_expiry;
      return;
    end if;
  end if;

  -- duplicate guard: a check-in in the last 2 minutes that was not undone
  if not p_force and exists (
    select 1 from visit_ledger d
     where d.visit_account_id = p_account
       and d.kind = 'deduct'
       and d.created_at > now() - interval '2 minutes'
       and not exists (select 1 from visit_ledger u where u.reverses_id = d.id)
  ) then
    select ab.usable_visits, ab.next_expiry into v_remaining, v_expiry
      from account_balances ab where ab.visit_account_id = p_account;
    return query select 'duplicate_recent'::text, null::bigint, v_name, v_remaining, v_expiry;
    return;
  end if;

  -- the soonest-expiring package that still has visits and is not expired
  select b.purchase_id into v_purchase
    from purchase_balances b
   where b.visit_account_id = p_account
     and b.remaining > 0
     and (b.expires_at is null or b.expires_at > now())
   order by b.expires_at asc nulls last, b.purchase_id
   limit 1;

  if v_purchase is null then
    select exists (select 1 from purchase_balances b
                    where b.visit_account_id = p_account and b.remaining > 0)
      into v_any_left;
    return query select (case when v_any_left then 'expired' else 'no_visits' end)::text,
                        null::bigint, v_name, 0, null::timestamptz;
    return;
  end if;

  insert into visit_ledger (provider_id, visit_account_id, purchase_id, kind, delta, credential_id,
                            performed_by, note, method, request_id)
  values (p_provider_id, p_account, v_purchase, 'deduct', -1, p_credential, p_user_id,
          case when p_method = 'virtual' then 'Check-in (online)' else 'Check-in' end,
          p_method, p_request_id)
  returning id into v_ledger;

  select ab.usable_visits, ab.next_expiry into v_remaining, v_expiry
    from account_balances ab where ab.visit_account_id = p_account;

  return query select 'ok'::text, v_ledger, v_name, v_remaining, v_expiry;
end;
$$;

-- ------------------------------------------------------------------
-- record_visit: scanner and kiosk (same signature and results as before)
-- ------------------------------------------------------------------
create or replace function record_visit(
  p_token       text,
  p_provider_id uuid,
  p_user_id     uuid default null,
  p_force       boolean default false
)
returns table (
  result       text,
  ledger_id    bigint,
  client_name  text,
  remaining    integer,
  next_expiry  timestamptz
)
language plpgsql
as $$
declare
  c credentials;
begin
  select * into c from credentials
   where token = p_token and provider_id = p_provider_id;

  if not found then
    return query select 'unknown_code'::text, null::bigint, null::text, null::int, null::timestamptz;
    return;
  end if;
  if c.status = 'revoked' then
    return query select 'revoked'::text, null::bigint, null::text, null::int, null::timestamptz;
    return;
  end if;
  if c.status = 'unassigned' then
    return query select 'unassigned'::text, null::bigint, null::text, null::int, null::timestamptz;
    return;
  end if;

  return query select * from record_visit_for_account(
    c.visit_account_id, p_provider_id, p_user_id, p_force, 'scan', c.id, null);
end;
$$;

-- ------------------------------------------------------------------
-- record_virtual_visit: staff record an online session from the client page.
-- Results: ok | duplicate_recent | no_visits | expired | unknown_code (client not in this business)
-- ------------------------------------------------------------------
create or replace function record_virtual_visit(
  p_provider_id uuid,
  p_client_id   uuid,
  p_user_id     uuid,
  p_request_id  uuid,
  p_force       boolean default false
)
returns table (
  result       text,
  ledger_id    bigint,
  client_name  text,
  remaining    integer,
  next_expiry  timestamptz
)
language plpgsql
as $$
declare
  v_account uuid;
begin
  if p_request_id is null then
    raise exception 'a request id is required';
  end if;

  select id into v_account from visit_accounts
   where client_id = p_client_id and provider_id = p_provider_id;
  if not found then
    return query select 'unknown_code'::text, null::bigint, null::text, null::int, null::timestamptz;
    return;
  end if;

  return query select * from record_visit_for_account(
    v_account, p_provider_id, p_user_id, p_force, 'virtual', null, p_request_id);
end;
$$;

-- server only (see 0005)
revoke execute on function
  record_visit_for_account(uuid, uuid, uuid, boolean, text, uuid, uuid),
  record_visit(text, uuid, uuid, boolean),
  record_virtual_visit(uuid, uuid, uuid, uuid, boolean)
from public, anon, authenticated;

grant execute on function
  record_visit_for_account(uuid, uuid, uuid, boolean, text, uuid, uuid),
  record_visit(text, uuid, uuid, boolean),
  record_virtual_visit(uuid, uuid, uuid, uuid, boolean)
to service_role;
