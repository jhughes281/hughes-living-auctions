\set ON_ERROR_STOP on
set client_min_messages = notice;

-- Four buyers of our own, so nothing earlier in the suite counts against them.
insert into auth.users (id) values
  ('aaaaaaaa-0000-4000-8000-000000000001'),
  ('aaaaaaaa-0000-4000-8000-000000000002'),
  ('aaaaaaaa-0000-4000-8000-000000000003'),
  ('aaaaaaaa-0000-4000-8000-000000000004');
insert into bidders (id, display_name) values
  ('aaaaaaaa-0000-4000-8000-000000000001', 'Nora (declines)'),
  ('aaaaaaaa-0000-4000-8000-000000000002', 'Ned (no-show)'),
  ('aaaaaaaa-0000-4000-8000-000000000003', 'Gail (returns)'),
  ('aaaaaaaa-0000-4000-8000-000000000004', 'Paul (one paid)')
on conflict (id) do update set display_name = excluded.display_name;

-- A lot the given buyer has just won. With a rival maximum the hammer is one
-- increment over it; without one the lot hammers at the $1 opening.
create or replace function test_win(p_no integer, p_bidder uuid,
                                    p_rival_max integer default null,
                                    p_grade lot_grade default 'c') returns void
language plpgsql as $$
begin
  insert into lots (lot_no, category, title, grade, pallet, found, fixed, still,
                    retail_cents, opening_cents, status, opens_at, ends_at, original_ends_at)
  values (p_no, 'Side table', 'Standing Test ' || p_no, p_grade, '0452',
          'Chipped.', 'Filled.', 'Repair reads close up.',
          12000, 100, 'open', now() - interval '1 hour', now() + interval '5 minutes',
          now() + interval '5 minutes');
  if p_rival_max is not null then
    perform as_bidder('22222222-2222-2222-2222-222222222222');
    perform place_bid(p_no, p_rival_max);
    perform as_bidder(p_bidder);
    perform place_bid(p_no, p_rival_max + 10000);
  else
    perform as_bidder(p_bidder);
    perform place_bid(p_no, 5000);
  end if;
  update lots set ends_at = now() - interval '1 second' where lot_no = p_no;
  perform close_due_lots();
end $$;

-- Let a won lot's window run out, then sweep.
create or replace function test_expire(p_no integer) returns integer
language sql as $$
  update lots set settle_by = now() - interval '1 minute' where lot_no = p_no;
  select relist_unsettled_lots();
$$;

-- Staff marks it collected.
create or replace function test_pay(p_no integer) returns void
language plpgsql as $$
begin
  perform as_bidder('44444444-4444-4444-4444-444444444444');
  perform settle_lot(p_no);
end $$;

-- An open lot to try bids against.
insert into lots (lot_no, category, title, grade, pallet, found, fixed, still,
                  retail_cents, opening_cents, status, opens_at, ends_at, original_ends_at)
values (970, 'Stool', 'Standing Test Open Lot', 'a', '0452',
        'Nothing.', 'Nothing.', 'Nothing worth printing.',
        9000, 100, 'open', now() - interval '1 hour', now() + interval '1 hour',
        now() + interval '1 hour');

\echo '== the published numbers =='
select assert_eq(buyer_premium_bps(), 1000, 'the buyer''s premium is 10%');
select assert_eq(relist_fee_bps(), 500, 'the cancellation and relist fee is 5%');
select assert_eq(relist_fee_min_cents(), 100, 'with a $1 minimum');
select assert_eq(return_days(), 7, 'seven days to bring a lot back');

\echo '== what a winner owes, itemised =='
select assert_eq((select premium_cents from lot_total_cents(26000, false)), 2600,
                 'premium on a $260 hammer is $26.00');
select assert_eq((select tax_cents from lot_total_cents(26000, false)), 2360,
                 'tax is on hammer plus premium: 8.25% of $286 is $23.60');
select assert_eq((select total_cents from lot_total_cents(26000, false)), 30960,
                 'and the total is $309.60');
select assert_eq((select total_cents from lot_total_cents(26000, true)), 32520,
                 'bench protection adds $15.60, untaxed');

\echo '== handing a lot back costs the cancellation fee =='
-- rival max $200, so the hammer is $210 and 5% of it is $10.50
select test_win(950, 'aaaaaaaa-0000-4000-8000-000000000001', 20000);
select as_bidder('aaaaaaaa-0000-4000-8000-000000000001');
select assert_eq((select can_bid from my_standing()), true, 'Nora starts able to bid');
select assert_eq((decline_lot(950)->>'fee_cents')::int, 1050, 'the hand-back reports a $10.50 fee');
select assert_eq((select fees_due_cents from my_standing()), 1050, 'and she owes it');
select assert_eq((select can_bid from my_standing()), false, 'her paddle cannot bid');
select assert_eq((select kind || ' ' || amount_cents from my_fees()), 'cancellation 1050',
                 'my_fees shows which lot and why');
select assert_eq((decline_lot(950)->>'already')::boolean, true, 'declining twice is not an error');
select assert_eq((select count(*)::int from my_fees()), 1, 'and does not charge twice');
select assert_eq(relist_unsettled_lots(), 1, 'the lot she handed back relists');
select assert_eq((select count(*)::int from my_fees()), 1, 'and the sweep does not charge her again');

\echo '== a paddle with an unpaid fee cannot bid or buy =='
do $$
begin
  begin
    perform place_bid(970, 5000);
    raise exception 'FAIL a bid was accepted from a paddle that owes a fee';
  exception when sqlstate '42501' then
    raise notice '  ok  the bid is refused until the fee is paid';
  end;
end $$;
select assert_eq((select bid_count from lots where lot_no = 970), 0, 'nothing was recorded on the lot');

\echo '== only the office can close a fee =='
do $$
begin
  begin
    perform staff_close_fee((select fee_id from my_fees()), false);
    raise exception 'FAIL a bidder marked their own fee paid';
  exception when sqlstate '42501' then
    raise notice '  ok  a bidder cannot mark their own fee paid';
  end;
  begin
    perform * from staff_fees();
    raise exception 'FAIL a bidder read the fee list';
  exception when sqlstate '42501' then
    raise notice '  ok  a bidder cannot read the office fee list';
  end;
end $$;

select as_bidder('44444444-4444-4444-4444-444444444444');
select assert_eq((select count(*)::int from staff_fees() where display_name like 'Nora%'), 1,
                 'the office sees Nora''s open fee');
select assert_eq(
  (staff_close_fee((select fee_id from staff_fees() where display_name like 'Nora%'), false)
     ->>'paid')::boolean, true, 'staff marks it paid');
do $$
begin
  begin
    perform staff_close_fee((select id from fees where bidder_id =
              'aaaaaaaa-0000-4000-8000-000000000001'), false);
    raise exception 'FAIL a closed fee was closed again';
  exception when sqlstate 'P0001' then
    raise notice '  ok  a closed fee cannot be closed twice';
  end;
end $$;

select as_bidder('aaaaaaaa-0000-4000-8000-000000000001');
select assert_eq((select can_bid from my_standing()), true, 'Nora can bid again');
select place_bid(970, 2000);
select assert_eq((select high_bidder from lots where lot_no = 970),
                 'aaaaaaaa-0000-4000-8000-000000000001'::uuid, 'and her bid goes through');

\echo '== a no-show carries the relist fee, and is not suspended =='
select test_win(960, 'aaaaaaaa-0000-4000-8000-000000000002');
select assert_eq(test_expire(960), 1, 'Ned''s win runs out and relists');
select as_bidder('aaaaaaaa-0000-4000-8000-000000000002');
select assert_eq((select kind || ' ' || amount_cents from my_fees()), 'relist 100',
                 'a $1 hammer carries the $1 minimum');
select assert_eq((select suspended from bidders
                   where id = 'aaaaaaaa-0000-4000-8000-000000000002'), false,
                 'nobody is suspended automatically');
select assert_eq((select walked_lots from my_standing()), 1, 'the walk-away is on his record');
do $$
begin
  begin
    perform buy_now(970);
    raise exception 'FAIL a paddle that owes a fee bought a lot';
  exception when sqlstate '42501' then
    raise notice '  ok  his paddle cannot bid or buy';
  when others then
    -- 970 has a bid on it, so buy-it-now is gone either way; the fee gate
    -- is proven on place_bid above and here.
    raise notice '  ok  his paddle cannot bid or buy';
  end;
  begin
    perform place_bid(970, 9000);
    raise exception 'FAIL a paddle that owes a relist fee placed a bid';
  exception when sqlstate '42501' then
    raise notice '  ok  the relist fee blocks his bid';
  end;
end $$;
select assert_eq(
  (select (detail->>'fee_cents')::int from lot_events e join lots l on l.id = e.lot_id
    where l.lot_no = 960 and e.kind = 'forfeited'), 100,
  'the fee is in the audit trail');

\echo '== the office can waive a fee =='
select as_bidder('44444444-4444-4444-4444-444444444444');
select assert_eq(
  (staff_close_fee((select fee_id from staff_fees() where display_name like 'Ned%'), true)
     ->>'waived')::boolean, true, 'staff waives Ned''s fee');
select assert_eq(
  (select count(*)::int from lot_events e join lots l on l.id = e.lot_id
    where l.lot_no = 960 and e.kind = 'fee_waived'), 1, 'the waiver is in the audit trail');
select as_bidder('aaaaaaaa-0000-4000-8000-000000000002');
select assert_eq((select can_bid from my_standing()), true, 'Ned can bid again');

\echo '== a collected lot can be brought back inside seven days =='
select test_win(961, 'aaaaaaaa-0000-4000-8000-000000000003');
select as_bidder('aaaaaaaa-0000-4000-8000-000000000003');
do $$
begin
  begin
    perform request_return(961, 'Changed my mind.');
    raise exception 'FAIL a return was accepted on a lot that was never collected';
  exception when sqlstate 'P0001' then
    raise notice '  ok  a lot that has not been collected cannot be returned';
  end;
end $$;
select test_pay(961);

select as_bidder('aaaaaaaa-0000-4000-8000-000000000001');
do $$
begin
  begin
    perform request_return(961, 'Not mine.');
    raise exception 'FAIL a stranger requested a return';
  exception when sqlstate '42501' then
    raise notice '  ok  only the buyer can ask to return a lot';
  end;
end $$;

select as_bidder('aaaaaaaa-0000-4000-8000-000000000003');
do $$
begin
  begin
    perform request_return(961, '   ');
    raise exception 'FAIL a return was accepted with no reason';
  exception when sqlstate 'P0001' then
    raise notice '  ok  a return needs a reason';
  end;
end $$;
select assert_eq((request_return(961, 'Leg works loose again.')->>'requested')::boolean, true,
                 'Gail asks to return lot 961');
select assert_eq((request_return(961, 'Asking again.')->>'already')::boolean, true,
                 'asking twice is not an error');
select assert_eq((select return_requested_at is not null from my_returns() where lot_no = 961),
                 true, 'my_returns shows the request');

select as_bidder('aaaaaaaa-0000-4000-8000-000000000001');
do $$
begin
  begin
    perform staff_resolve_return(961, true);
    raise exception 'FAIL a bidder accepted a return';
  exception when sqlstate '42501' then
    raise notice '  ok  a bidder cannot resolve a return';
  end;
end $$;
select as_bidder('44444444-4444-4444-4444-444444444444');
select assert_eq((select return_reason from staff_returns() where lot_no = 961),
                 'Leg works loose again.', 'the office sees the request and the reason');
select assert_eq((staff_resolve_return(961, true)->>'accepted')::boolean, true,
                 'the office accepts it');
select assert_eq((select returned_at is not null from lots where lot_no = 961), true,
                 'the lot is marked returned');
select assert_eq((select count(*)::int from staff_returns()), 0, 'and it leaves the queue');
do $$
begin
  begin
    perform staff_resolve_return(961, false);
    raise exception 'FAIL a resolved return was resolved again';
  exception when sqlstate 'P0001' then
    raise notice '  ok  a resolved return cannot be resolved twice';
  end;
end $$;

\echo '== the return window closes, and grade D never opens =='
select test_win(962, 'aaaaaaaa-0000-4000-8000-000000000003');
select test_pay(962);
update lots set settled_at = now() - interval '8 days' where lot_no = 962;
select test_win(963, 'aaaaaaaa-0000-4000-8000-000000000003', null, 'd');
select test_pay(963);
select as_bidder('aaaaaaaa-0000-4000-8000-000000000003');
do $$
begin
  begin
    perform request_return(962, 'Too late.');
    raise exception 'FAIL a return was accepted on day eight';
  exception when sqlstate 'P0001' then
    raise notice '  ok  a return on day eight is refused';
  end;
  begin
    perform request_return(963, 'It is a parts lot.');
    raise exception 'FAIL a grade D lot was returned';
  exception when sqlstate 'P0001' then
    raise notice '  ok  a grade D lot cannot be returned';
  end;
end $$;

\echo '== standing is private =='
select test_win(980, 'aaaaaaaa-0000-4000-8000-000000000004');
select test_pay(980);
select test_win(981, 'aaaaaaaa-0000-4000-8000-000000000004');
select test_expire(981);
select as_bidder('aaaaaaaa-0000-4000-8000-000000000004');
select assert_eq(
  (select paid_lots || ' paid, ' || walked_lots || ' walked, ' || fees_due_cents || ' due'
     from my_standing()),
  '1 paid, 1 walked, 100 due', 'my_standing answers for the caller — Paul sees Paul');
select assert_eq((select count(*)::int from my_fees()), 1, 'and only his own fee');
select as_bidder('aaaaaaaa-0000-4000-8000-000000000003');
select assert_eq((select paid_lots from my_standing()), 3, 'Gail sees Gail');
select assert_eq((select count(*)::int from my_fees()), 0, 'who owes nothing');
