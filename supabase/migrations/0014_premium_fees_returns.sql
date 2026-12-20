-- Hughes Living Auctions — buyer's premium, fees in place of walk-aways, returns
--
-- The sale moves to the model the big return-liquidation houses run:
--
--   * a buyer's premium on the hammer, published, and part of the taxed price
--   * seven days to pay and collect, instead of four
--   * walking away from a win is no longer free. Handing a lot back, or letting
--     its window run out, puts a fee on the paddle, and a paddle with an unpaid
--     fee cannot bid until it is cleared
--   * seven days after collection to bring a piece back
--
-- 0012's free walk-aways, the gold tier and the automatic suspension all go.
-- The fee does their job: it is proportionate, it is the same for everyone,
-- and it blocks exactly the paddle that owes it. Staff can still suspend and
-- restore by hand (0013).
--
-- NOT here: charging a card. The fee is recorded as owed and the office marks
-- it paid. Card on file, and charging it, arrive with the payment processor.

-- ---------------------------------------------------------------- the numbers
-- Basis points, like the tax rate. CHANGING ONE IS A MIGRATION, on purpose.
create or replace function buyer_premium_bps()
returns integer language sql immutable parallel safe as $$ select 1000 $$;

create or replace function relist_fee_bps()
returns integer language sql immutable parallel safe as $$ select 500 $$;

create or replace function relist_fee_min_cents()
returns integer language sql immutable parallel safe as $$ select 100 $$;

create or replace function return_days()
returns integer language sql immutable parallel safe as $$ select 7 $$;

create or replace function settlement_days()
returns integer language sql immutable parallel safe as $$ select 7 $$;

comment on function buyer_premium_bps is
  'Buyer''s premium on the hammer, in basis points. 1000 = 10%. Published on every lot and in the terms.';
comment on function relist_fee_bps is
  'Fee for handing a won lot back or letting its window run out, in basis points of the hammer. 500 = 5%.';
comment on function relist_fee_min_cents is
  'Floor on the relist fee, so a fee on a dollar lot is still a fee.';
comment on function return_days is
  'Days after collection in which a lot may be brought back.';

create or replace function premium_cents(amount_cents integer)
returns integer language sql immutable parallel safe as $$
  select floor((amount_cents::numeric * buyer_premium_bps() / 10000) + 0.5)::integer
$$;

create or replace function relist_fee_cents(hammer_cents integer)
returns integer language sql immutable parallel safe as $$
  select greatest(relist_fee_min_cents(),
                  floor((hammer_cents::numeric * relist_fee_bps() / 10000) + 0.5)::integer)
$$;

-- ---------------------------------------------------------------- who is bidding
-- A winner has to be reachable to arrange pickup, and an email prefix is not a
-- name to check against a photo ID. Registration now asks for both. Neither
-- column is granted to the browser: 0001's column grant on bidders stays as
-- it was, so they are readable only through the office functions.
alter table bidders add column if not exists full_name text;
alter table bidders add column if not exists phone     text;

comment on column bidders.phone is
  'For arranging pickup. Never exposed to other bidders or to the browser.';

-- to_jsonb(new) rather than new.raw_user_meta_data, so the same function runs
-- against the local auth shim, whose auth.users has no metadata column.
create or replace function handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
declare
  v_meta jsonb := coalesce(to_jsonb(new) -> 'raw_user_meta_data', '{}'::jsonb);
  v_name text  := nullif(left(trim(v_meta ->> 'full_name'), 120), '');
  v_tel  text  := nullif(left(trim(v_meta ->> 'phone'), 40), '');
begin
  insert into bidders (id, email, display_name, full_name, phone)
  values (new.id, new.email,
          coalesce(v_name, split_part(coalesce(new.email, ''), '@', 1)),
          v_name, v_tel)
  on conflict (id) do nothing;
  return new;
end;
$$;

-- ---------------------------------------------------------------- the total
-- The premium is part of what the piece sold for, so tax is on hammer plus
-- premium. Protection is still left untaxed, for the reason 0009 gives.
-- The return shape changes, so the old function is dropped, not replaced.
drop function if exists lot_total_cents(integer, boolean);

create function lot_total_cents(
  p_hammer_cents integer,
  p_protection   boolean default false
)
returns table (
  hammer_cents     integer,
  premium_cents    integer,
  protection_cents integer,
  tax_cents        integer,
  total_cents      integer
)
language sql immutable parallel safe as $$
  select p_hammer_cents,
         premium_cents(p_hammer_cents),
         case when p_protection then protection_cents(p_hammer_cents) else 0 end,
         tax_cents(p_hammer_cents + premium_cents(p_hammer_cents)),
         p_hammer_cents
           + premium_cents(p_hammer_cents)
           + case when p_protection then protection_cents(p_hammer_cents) else 0 end
           + tax_cents(p_hammer_cents + premium_cents(p_hammer_cents))
$$;

-- ---------------------------------------------------------------- fees
-- One row per fee, never edited except to record that it was paid or waived.
-- At most one fee per buyer per lot: declining and then running out the clock
-- is one walk-away, not two.
create table if not exists fees (
  id            bigint generated always as identity primary key,
  bidder_id     uuid    not null references bidders (id),
  lot_id        bigint  not null references lots (id),
  kind          text    not null check (kind in ('cancellation', 'relist')),
  amount_cents  integer not null check (amount_cents > 0),
  created_at    timestamptz not null default now(),
  paid_at       timestamptz,
  waived_at     timestamptz,
  closed_by     uuid references bidders (id),
  unique (bidder_id, lot_id),
  check (paid_at is null or waived_at is null)
);

create index if not exists fees_unpaid on fees (bidder_id)
  where paid_at is null and waived_at is null;

comment on table fees is
  'Fees owed for won lots that were handed back or not collected. A paddle with an open fee cannot bid.';

alter table fees enable row level security;

drop policy if exists fees_own on fees;
create policy fees_own on fees for select to authenticated
  using (bidder_id = auth.uid());

revoke all on fees from public, anon, authenticated;
grant select (id, lot_id, kind, amount_cents, created_at, paid_at, waived_at)
  on fees to authenticated;

create or replace function fees_due_cents(p_bidder uuid)
returns integer
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(sum(amount_cents), 0)::integer from fees
   where bidder_id = p_bidder and paid_at is null and waived_at is null
$$;

-- ---------------------------------------------------------------- the gate
-- place_bid and buy_now both write a row to bids, so one trigger covers both
-- without copying either function. Raised as 42501, the same code a suspended
-- paddle gets, with a message that says what to do about it.
create or replace function bids_refuse_unpaid_fees()
returns trigger
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_due integer := fees_due_cents(new.bidder_id);
begin
  if v_due > 0 then
    raise exception 'unpaid fees on this paddle' using errcode = '42501',
      hint = 'Fees of $' || to_char(v_due / 100.0, 'FM999990.00') ||
             ' must be paid before this paddle can bid.';
  end if;
  return new;
end;
$$;

drop trigger if exists bids_unpaid_fees on bids;
create trigger bids_unpaid_fees before insert on bids
  for each row execute function bids_refuse_unpaid_fees();

-- ---------------------------------------------------------------- standing
-- The return shape changes (no allowance, no gold), so these are dropped.
-- staff_suspended depends on buyer_standing and goes first.
drop function if exists staff_suspended();
drop function if exists my_standing();
drop function if exists buyer_standing(uuid);
drop function if exists walkaways_base();
drop function if exists paid_lots_per_extra_walkaway();

create function buyer_standing(p_bidder uuid)
returns table (
  paid_lots       integer,
  walked_lots     integer,
  fees_due_cents  integer,
  suspended       boolean,
  can_bid         boolean
)
language sql stable security definer set search_path = public, pg_temp as $$
  with c as (
    select
      (select count(*)::integer from lots
        where high_bidder = p_bidder and settled_at is not null) as paid,
      (select count(*)::integer from lots
        where high_bidder = p_bidder and settled_at is null
          and (declined_at is not null or forfeited_at is not null)) as walked,
      fees_due_cents(p_bidder) as due,
      coalesce((select b.suspended from bidders b where b.id = p_bidder), false) as susp
  )
  select c.paid, c.walked, c.due, c.susp, (c.due = 0 and not c.susp) from c
$$;

create function my_standing()
returns table (
  paid_lots       integer,
  walked_lots     integer,
  fees_due_cents  integer,
  suspended       boolean,
  can_bid         boolean
)
language sql stable security definer set search_path = public, pg_temp as $$
  select * from buyer_standing(auth.uid()) where auth.uid() is not null
$$;

-- Your own fees, with the lot each one is for.
create or replace function my_fees()
returns table (
  fee_id        bigint,
  lot_no        integer,
  title         text,
  kind          text,
  amount_cents  integer,
  created_at    timestamptz,
  paid_at       timestamptz,
  waived_at     timestamptz
)
language sql stable security definer set search_path = public, pg_temp as $$
  select f.id, l.lot_no, l.title, f.kind, f.amount_cents, f.created_at, f.paid_at, f.waived_at
    from fees f join lots l on l.id = f.lot_id
   where f.bidder_id = auth.uid()
   order by f.created_at desc
$$;

-- ---------------------------------------------------------------- declining
-- Same checks as before. The walk-away allowance is gone; the fee replaces it.
create or replace function decline_lot(p_lot_no integer)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_bidder uuid := auth.uid();
  v_lot    lots%rowtype;
  v_fee    integer;
begin
  if v_bidder is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;

  select * into v_lot from lots where lot_no = p_lot_no for update;
  if not found then
    raise exception 'no such lot %', p_lot_no using errcode = 'P0002';
  end if;
  if v_lot.high_bidder is distinct from v_bidder then
    raise exception 'that lot is not yours to decline' using errcode = '42501';
  end if;
  if v_lot.settled_at is not null then
    raise exception 'lot % is already settled', p_lot_no using errcode = 'P0001';
  end if;
  if v_lot.declined_at is not null then
    return jsonb_build_object('lot_no', p_lot_no, 'declined', true, 'already', true);
  end if;
  if v_lot.forfeited_at is not null then
    raise exception 'lot % has already been relisted', p_lot_no using errcode = 'P0001';
  end if;

  v_fee := relist_fee_cents(v_lot.current_price_cents);

  update lots set declined_at = now() where id = v_lot.id;

  insert into fees (bidder_id, lot_id, kind, amount_cents)
  values (v_bidder, v_lot.id, 'cancellation', v_fee)
  on conflict (bidder_id, lot_id) do nothing;

  insert into lot_events (lot_id, kind, actor, detail)
  values (v_lot.id, 'declined', v_bidder,
          jsonb_build_object('price_cents', v_lot.current_price_cents,
                             'fee_cents', v_fee));

  return jsonb_build_object('lot_no', p_lot_no, 'declined', true, 'already', false,
                            'fee_cents', v_fee);
end;
$$;

-- ---------------------------------------------------------------- relisting
-- Same sweep as 0010. A lot whose window ran out puts a relist fee on the
-- winner; a declined lot already carries its cancellation fee. Nobody is
-- suspended automatically any more.
create or replace function relist_unsettled_lots(p_hours_open integer default 72)
returns integer
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_lot   lots%rowtype;
  v_new   bigint;
  v_fee   integer;
  v_count integer := 0;
begin
  for v_lot in
    select * from lots
     where status in ('closed')
       and sold
       and settled_at is null
       and forfeited_at is null
       and (declined_at is not null or (settle_by is not null and settle_by <= now()))
     order by settle_by
     for update skip locked
  loop
    update lots set forfeited_at = now() where id = v_lot.id;

    insert into lots (category, title, alt_text, image_path, grade, pallet,
                      found, fixed, still, retail_cents, opening_cents,
                      reserve_cents, buy_now_cents, status, opens_at,
                      ends_at, original_ends_at,
                      width_in, depth_in, height_in, room, style, brand, material,
                      relist_of)
    values (v_lot.category, v_lot.title, v_lot.alt_text, v_lot.image_path,
            v_lot.grade, v_lot.pallet, v_lot.found, v_lot.fixed, v_lot.still,
            v_lot.retail_cents, v_lot.opening_cents, v_lot.reserve_cents,
            v_lot.buy_now_cents, 'open', now(),
            now() + (p_hours_open || ' hours')::interval,
            now() + (p_hours_open || ' hours')::interval,
            v_lot.width_in, v_lot.depth_in, v_lot.height_in,
            v_lot.room, v_lot.style, v_lot.brand, v_lot.material,
            v_lot.id)
    returning id into v_new;

    insert into lot_images (lot_id, path, alt, kind, position)
    select v_new, i.path, i.alt, i.kind, i.position
      from lot_images i where i.lot_id = v_lot.id
    on conflict (lot_id, path) do nothing;

    v_fee := null;
    if v_lot.declined_at is null and v_lot.high_bidder is not null then
      v_fee := relist_fee_cents(v_lot.current_price_cents);
      insert into fees (bidder_id, lot_id, kind, amount_cents)
      values (v_lot.high_bidder, v_lot.id, 'relist', v_fee)
      on conflict (bidder_id, lot_id) do nothing;
    end if;

    insert into lot_events (lot_id, kind, actor, detail)
    values (v_lot.id, 'forfeited', v_lot.high_bidder,
            jsonb_build_object(
              'reason', case when v_lot.declined_at is not null
                             then 'declined' else 'window expired' end,
              'price_cents', v_lot.current_price_cents,
              'fee_cents', v_fee,
              'relisted_as', (select lot_no from lots where id = v_new)));

    v_count := v_count + 1;
  end loop;
  return v_count;
end;
$$;

-- ---------------------------------------------------------------- the office
-- Open fees, and the two ways one closes. Gated on is_staff inside, like every
-- other office function.
create or replace function staff_fees()
returns table (
  fee_id        bigint,
  paddle        integer,
  display_name  text,
  email         text,
  phone         text,
  lot_no        integer,
  title         text,
  kind          text,
  amount_cents  integer,
  created_at    timestamptz
)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;
  return query
  select f.id, b.paddle, b.display_name, b.email, b.phone, l.lot_no, l.title, f.kind,
         f.amount_cents, f.created_at
    from fees f
    join bidders b on b.id = f.bidder_id
    join lots l on l.id = f.lot_id
   where f.paid_at is null and f.waived_at is null
   order by f.created_at;
end;
$$;

create or replace function staff_close_fee(p_fee_id bigint, p_waive boolean default false)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_fee fees%rowtype;
begin
  if not is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;

  select * into v_fee from fees where id = p_fee_id for update;
  if not found then
    raise exception 'no such fee %', p_fee_id using errcode = 'P0002';
  end if;
  if v_fee.paid_at is not null or v_fee.waived_at is not null then
    raise exception 'fee % is already closed', p_fee_id using errcode = 'P0001';
  end if;

  update fees
     set paid_at   = case when p_waive then null else now() end,
         waived_at = case when p_waive then now() else null end,
         closed_by = auth.uid()
   where id = p_fee_id;

  insert into lot_events (lot_id, kind, actor, detail)
  values (v_fee.lot_id, case when p_waive then 'fee_waived' else 'fee_paid' end,
          v_fee.bidder_id,
          jsonb_build_object('fee_id', p_fee_id, 'amount_cents', v_fee.amount_cents));

  return jsonb_build_object('fee_id', p_fee_id, 'waived', p_waive, 'paid', not p_waive);
end;
$$;

-- The suspended list, without the walk-away columns it used to carry.
create function staff_suspended()
returns table (
  paddle            integer,
  display_name      text,
  email             text,
  suspended_at      timestamptz,
  suspended_reason  text,
  paid_lots         integer,
  walked_lots       integer,
  fees_due_cents    integer,
  restored_before   boolean
)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;

  return query
  select b.paddle, b.display_name, b.email, b.suspended_at, b.suspended_reason,
         s.paid_lots, s.walked_lots, s.fees_due_cents,
         b.restored_at is not null
    from bidders b
    cross join lateral buyer_standing(b.id) s
   where b.suspended
   order by b.suspended_at desc nulls last;
end;
$$;

-- Repeated walk-aways are a judgement call now, so the office needs the
-- button 0012 kept to itself.
create or replace function staff_suspend_bidder(p_paddle integer, p_reason text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_id uuid;
begin
  if not is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'a suspension needs a reason' using errcode = 'P0001';
  end if;

  update bidders
     set suspended = true, suspended_at = now(), suspended_reason = p_reason
   where paddle = p_paddle and not suspended
  returning id into v_id;

  if v_id is null then
    raise exception 'paddle % does not exist or is already suspended', p_paddle
      using errcode = 'P0002';
  end if;

  return jsonb_build_object('paddle', p_paddle, 'suspended', true);
end;
$$;

-- ---------------------------------------------------------------- returns
-- Seven days from collection. The buyer asks; the office looks at the piece
-- and accepts or refuses. A flaw printed on the Still line is not a reason,
-- and that judgement is a person's, so nothing here decides it.
alter table lots add column if not exists return_requested_at timestamptz;
alter table lots add column if not exists return_reason       text;
alter table lots add column if not exists returned_at         timestamptz;
alter table lots add column if not exists return_refused_at   timestamptz;

comment on column lots.return_requested_at is
  'When the buyer asked to bring the lot back. Must fall inside return_days() of settled_at.';

create or replace function request_return(p_lot_no integer, p_reason text)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_bidder uuid := auth.uid();
  v_lot    lots%rowtype;
begin
  if v_bidder is null then
    raise exception 'not authenticated' using errcode = '28000';
  end if;

  select * into v_lot from lots where lot_no = p_lot_no for update;
  if not found then
    raise exception 'no such lot %', p_lot_no using errcode = 'P0002';
  end if;
  if v_lot.high_bidder is distinct from v_bidder then
    raise exception 'that lot is not yours to return' using errcode = '42501';
  end if;
  if v_lot.settled_at is null then
    raise exception 'lot % has not been collected', p_lot_no using errcode = 'P0001';
  end if;
  if v_lot.grade = 'd' then
    raise exception 'grade D lots are sold as parts and cannot be returned'
      using errcode = 'P0001';
  end if;
  if v_lot.return_requested_at is not null then
    return jsonb_build_object('lot_no', p_lot_no, 'requested', true, 'already', true);
  end if;
  if now() > v_lot.settled_at + (return_days() || ' days')::interval then
    raise exception 'the return window for lot % has closed', p_lot_no
      using errcode = 'P0001';
  end if;
  if coalesce(trim(p_reason), '') = '' then
    raise exception 'a return needs a reason' using errcode = 'P0001';
  end if;

  update lots set return_requested_at = now(), return_reason = left(trim(p_reason), 500)
   where id = v_lot.id;

  insert into lot_events (lot_id, kind, actor, detail)
  values (v_lot.id, 'return_requested', v_bidder,
          jsonb_build_object('reason', left(trim(p_reason), 500)));

  return jsonb_build_object('lot_no', p_lot_no, 'requested', true, 'already', false);
end;
$$;

create or replace function staff_resolve_return(p_lot_no integer, p_accept boolean)
returns jsonb
language plpgsql security definer set search_path = public, pg_temp as $$
declare
  v_lot lots%rowtype;
begin
  if not is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;

  select * into v_lot from lots where lot_no = p_lot_no for update;
  if not found then
    raise exception 'no such lot %', p_lot_no using errcode = 'P0002';
  end if;
  if v_lot.return_requested_at is null then
    raise exception 'no return was requested for lot %', p_lot_no using errcode = 'P0001';
  end if;
  if v_lot.returned_at is not null or v_lot.return_refused_at is not null then
    raise exception 'the return on lot % is already resolved', p_lot_no using errcode = 'P0001';
  end if;

  update lots
     set returned_at       = case when p_accept then now() else null end,
         return_refused_at = case when p_accept then null else now() end
   where id = v_lot.id;

  insert into lot_events (lot_id, kind, actor, detail)
  values (v_lot.id, case when p_accept then 'returned' else 'return_refused' end,
          v_lot.high_bidder,
          jsonb_build_object('price_cents', v_lot.current_price_cents));

  return jsonb_build_object('lot_no', p_lot_no, 'accepted', p_accept);
end;
$$;

-- Returns waiting on the office.
create or replace function staff_returns()
returns table (
  lot_no               integer,
  title                text,
  paddle               integer,
  display_name         text,
  email                text,
  phone                text,
  price_cents          integer,
  settled_at           timestamptz,
  return_requested_at  timestamptz,
  return_reason        text
)
language plpgsql stable security definer set search_path = public, pg_temp as $$
begin
  if not is_staff() then
    raise exception 'not staff' using errcode = '42501';
  end if;
  return query
  select l.lot_no, l.title, b.paddle, b.display_name, b.email, b.phone,
         l.current_price_cents, l.settled_at, l.return_requested_at, l.return_reason
    from lots l join bidders b on b.id = l.high_bidder
   where l.return_requested_at is not null
     and l.returned_at is null and l.return_refused_at is null
   order by l.return_requested_at;
end;
$$;

-- ---------------------------------------------------------------- exposure
-- The return state is the buyer's business and the office's, not the public's,
-- so those columns are NOT granted on lots. my_returns() answers for the caller.
create or replace function my_returns()
returns table (
  lot_no               integer,
  return_requested_at  timestamptz,
  returned_at          timestamptz,
  return_refused_at    timestamptz,
  return_by            timestamptz
)
language sql stable security definer set search_path = public, pg_temp as $$
  select l.lot_no, l.return_requested_at, l.returned_at, l.return_refused_at,
         l.settled_at + (return_days() || ' days')::interval
    from lots l
   where l.high_bidder = auth.uid() and l.settled_at is not null
$$;

revoke execute on function buyer_premium_bps()                   from public;
revoke execute on function relist_fee_bps()                      from public;
revoke execute on function relist_fee_min_cents()                from public;
revoke execute on function return_days()                         from public;
revoke execute on function premium_cents(integer)                from public;
revoke execute on function relist_fee_cents(integer)             from public;
revoke execute on function lot_total_cents(integer, boolean)     from public;
revoke execute on function fees_due_cents(uuid)                  from public;
revoke execute on function bids_refuse_unpaid_fees()             from public;
revoke execute on function buyer_standing(uuid)                  from public;
revoke execute on function my_standing()                         from public;
revoke execute on function my_fees()                             from public;
revoke execute on function my_returns()                          from public;
revoke execute on function decline_lot(integer)                  from public;
revoke execute on function relist_unsettled_lots(integer)        from public;
revoke execute on function staff_fees()                          from public;
revoke execute on function staff_close_fee(bigint, boolean)      from public;
revoke execute on function staff_suspended()                     from public;
revoke execute on function staff_suspend_bidder(integer, text)   from public;
revoke execute on function request_return(integer, text)         from public;
revoke execute on function staff_resolve_return(integer, boolean) from public;
revoke execute on function staff_returns()                       from public;

grant execute on function buyer_premium_bps()               to anon, authenticated;
grant execute on function relist_fee_bps()                  to anon, authenticated;
grant execute on function relist_fee_min_cents()            to anon, authenticated;
grant execute on function return_days()                     to anon, authenticated;
grant execute on function premium_cents(integer)            to anon, authenticated;
grant execute on function relist_fee_cents(integer)         to anon, authenticated;
grant execute on function lot_total_cents(integer, boolean) to anon, authenticated;
grant execute on function my_standing()                     to authenticated;
grant execute on function my_fees()                         to authenticated;
grant execute on function my_returns()                      to authenticated;
grant execute on function decline_lot(integer)              to authenticated;
grant execute on function request_return(integer, text)     to authenticated;
-- gated on is_staff inside:
grant execute on function staff_fees()                          to authenticated;
grant execute on function staff_close_fee(bigint, boolean)      to authenticated;
grant execute on function staff_suspended()                     to authenticated;
grant execute on function staff_suspend_bidder(integer, text)   to authenticated;
grant execute on function staff_resolve_return(integer, boolean) to authenticated;
grant execute on function staff_returns()                        to authenticated;
-- fees_due_cents and buyer_standing take any uuid; neither is a browser's to call.

-- ---------------------------------------------------------------- verify
do $$
declare
  t record;
begin
  -- $260 hammer, protection taken: premium $26.00, protection $15.60,
  -- tax 8.25% of $286.00 = $23.595, which rounds half-up to $23.60
  select * into t from lot_total_cents(26000, true);
  if t.premium_cents <> 2600 then
    raise exception 'premium on $260 should be $26.00, got %', t.premium_cents / 100.0;
  end if;
  if t.tax_cents <> 2360 then
    raise exception 'tax on $286 should be $23.60, got %', t.tax_cents / 100.0;
  end if;
  if t.total_cents <> 26000 + 2600 + 1560 + 2360 then
    raise exception 'total does not add up: %', t.total_cents;
  end if;

  if relist_fee_cents(26000) <> 1300 then
    raise exception 'relist fee on $260 should be $13.00';
  end if;
  if relist_fee_cents(100) <> 100 then
    raise exception 'relist fee on $1 should be the $1 minimum';
  end if;

  if has_function_privilege('authenticated', 'buyer_standing(uuid)', 'execute') then
    raise exception 'buyer_standing is reachable from the browser';
  end if;
  if has_function_privilege('authenticated', 'fees_due_cents(uuid)', 'execute') then
    raise exception 'fees_due_cents is reachable from the browser';
  end if;
  if has_function_privilege('anon', 'staff_close_fee(bigint, boolean)', 'execute') then
    raise exception 'staff_close_fee is reachable by anon';
  end if;
  if has_table_privilege('anon', 'fees', 'select') then
    raise exception 'fees is readable by anon';
  end if;
  if has_column_privilege('authenticated', 'bidders', 'phone', 'select') then
    raise exception 'bidders.phone is readable from the browser';
  end if;
  if has_column_privilege('authenticated', 'lots', 'return_reason', 'select') then
    raise exception 'return_reason is readable from the browser';
  end if;

  raise notice 'premium %, relist fee % (min $%), % days to collect, % days to return',
    buyer_premium_bps() / 100.0 || '%', relist_fee_bps() / 100.0 || '%',
    relist_fee_min_cents() / 100, settlement_days(), return_days();
end $$;
