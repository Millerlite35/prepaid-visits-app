-- Run after migrations (incl. 0022) + seed.sql. Raises an error on the first failure.
-- Uses a throwaway client under the demo provider and rolls everything back.
begin;

do $$
declare
  pid   uuid := '00000000-0000-0000-0000-0000000000a1';
  other uuid;
  tmpl  uuid;
  cl    uuid;
  acct  uuid;
  cred  credentials;
  pur   uuid;
  r     record;
  led   bigint;
  bal   integer;
  req   uuid := gen_random_uuid();
begin
  -- setup: client with a paid 3-visit package and a pass
  insert into clients (provider_id, full_name, email) values (pid, 'Sam Online', 'sam.online@example.com') returning id into cl;
  insert into visit_accounts (provider_id, client_id) values (pid, cl) returning id into acct;
  insert into credentials (provider_id, visit_account_id, kind) values (pid, acct, 'wallet') returning * into cred;
  select id into tmpl from package_templates where provider_id = pid and name = 'Starter';
  insert into purchases (provider_id, visit_account_id, package_template_id, package_name, visits_purchased,
                         price_cents, expires_days, terms_version, terms_accepted_at)
  values (pid, acct, tmpl, 'Starter', 3, 24000, 365, 1, now()) returning id into pur;
  perform mark_purchase_paid(pur, 'pi_virtual_test');

  -- 1. an online visit deducts one, labelled 'virtual'
  select * into r from record_virtual_visit(pid, cl, null, req);
  assert r.result = 'ok' and r.remaining = 2 and r.client_name = 'Sam Online',
         'online visit failed: ' || coalesce(r.result, 'null');
  led := r.ledger_id;
  assert (select method from visit_ledger where id = led) = 'virtual', 'ledger row must say virtual';
  assert (select note from visit_ledger where id = led) = 'Check-in (online)', 'ledger note must say online';

  -- 2. the same request again (double click) is the same visit, not a second one
  select * into r from record_virtual_visit(pid, cl, null, req);
  assert r.result = 'ok' and r.ledger_id = led and r.remaining = 2, 'repeat request must not deduct again';

  -- 3. a NEW request within 2 minutes is flagged, not deducted (unless forced)
  select * into r from record_virtual_visit(pid, cl, null, gen_random_uuid());
  assert r.result = 'duplicate_recent', 'expected duplicate warning, got ' || r.result;
  select usable_visits into bal from account_balances where visit_account_id = acct;
  assert bal = 2, 'duplicate must not deduct';
  select * into r from record_virtual_visit(pid, cl, null, gen_random_uuid(), true);
  assert r.result = 'ok' and r.remaining = 1, 'forced online visit should deduct';

  -- 4. undo works on online visits like scans
  assert undo_visit(led) = 2, 'undo should restore one visit';

  -- 5. scans still work and are labelled 'scan'
  select * into r from record_visit(cred.token, pid, null, true);
  assert r.result = 'ok' and r.remaining = 1, 'scan after online visits failed: ' || r.result;
  assert (select method from visit_ledger where id = r.ledger_id) = 'scan', 'scan row must say scan';

  -- 6. a client from another business is refused
  insert into providers (display_name, slug, private_access_key) values ('Other Test Biz', 'other-test-biz-vv', 'test-key-virtual-visits-0001') returning id into other;
  select * into r from record_virtual_visit(other, cl, null, gen_random_uuid());
  assert r.result = 'unknown_code', 'client of another business must be refused, got ' || r.result;

  -- 7. no visits left
  perform record_virtual_visit(pid, cl, null, gen_random_uuid(), true);
  select * into r from record_virtual_visit(pid, cl, null, gen_random_uuid(), true);
  assert r.result = 'no_visits', 'expected no_visits, got ' || r.result;

  -- 8. browsers can't call the new functions; the server can
  assert not has_function_privilege('anon', 'record_virtual_visit(uuid, uuid, uuid, uuid, boolean)', 'execute'),
         'browsers must not call record_virtual_visit';
  assert not has_function_privilege('authenticated', 'record_virtual_visit(uuid, uuid, uuid, uuid, boolean)', 'execute'),
         'signed-in users must not call record_virtual_visit directly';
  assert not has_function_privilege('authenticated', 'record_visit_for_account(uuid, uuid, uuid, boolean, text, uuid, uuid)', 'execute'),
         'signed-in users must not call record_visit_for_account';
  assert has_function_privilege('service_role', 'record_virtual_visit(uuid, uuid, uuid, uuid, boolean)', 'execute'),
         'the server must be able to call record_virtual_visit';
end;
$$;

rollback;   -- leave no test data behind

-- Only reached if every check above passed.
select 'ALL VIRTUAL VISIT TESTS PASSED' as result;
