-- Allow managers to correct historical auction terms while preserving settled instalments.
-- Preserve the manager check and deletion protection while allowing corrections to historical auction terms.
create or replace function public.auctions_guard()
returns trigger language plpgsql set search_path = '' as $$
begin
  if not public.is_manager() then
    raise exception 'Only the owner or a manager can change an auction';
  end if;
  if tg_op = 'DELETE' then
    if exists (select 1 from public.payouts where auction_id = old.id)
      or exists (
        select 1 from public.installments i
        where i.group_id = old.group_id and i.month_label = old.month_label
          and (i.paid > 0 or exists (select 1 from public.payment_allocations a where a.installment_id = i.id))
      ) then
      raise exception 'This auction has linked payout or payment history and cannot be deleted';
    end if;
    return old;
  end if;
  return new;
end
$$;
create or replace function public.update_auction_full(
  p_auction_id uuid,
  p_winner uuid,
  p_bid bigint,
  p_div bigint,
  p_auction_date date,
  p_commission bigint,
  p_prize bigint,
  p_bids jsonb,
  p_notes text
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_auction public.auctions%rowtype;
  v_group public.chit_groups%rowtype;
  v_group_id uuid;
  v_old_bids jsonb;
  v_new_bids jsonb;
  v_prize bigint;
  v_terms_changed boolean;
begin
  if not public.is_manager() then
    raise exception 'Only the owner or a manager can edit an auction';
  end if;
  if p_bid is null or p_bid < 0 or p_div is null or p_div < 0
      or coalesce(p_commission, 0) < 0 or coalesce(p_prize, 0) < 0 then
    raise exception 'Auction amounts are required and cannot be negative';
  end if;
  if p_bids is null or jsonb_typeof(p_bids) <> 'array' then
    raise exception 'Auction bids must be a list';
  end if;

  select group_id into v_group_id
  from public.auctions where id = p_auction_id;
  if not found then
    raise exception 'Auction not found';
  end if;
  select * into strict v_group
  from public.chit_groups where id = v_group_id for update;
  select * into strict v_auction
  from public.auctions where id = p_auction_id for update;
  perform i.id
  from public.installments i
  where i.group_id = v_group_id and i.month_label = v_auction.month_label
  order by i.membership_id
  for update;

  if p_bid > v_group.chit_value then
    raise exception 'Bid/discount cannot exceed the chit value';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(p_bids) as item(value)
    where jsonb_typeof(item.value) <> 'object'
      or coalesce(item.value->>'membership_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
      or coalesce(item.value->>'bid', '') !~ '^[0-9]+$'
  ) then
    raise exception 'Each bid must include a valid member and a non-negative amount';
  end if;
  if (select count(*) from jsonb_array_elements(p_bids))
      <> (select count(distinct (item.value->>'membership_id')::uuid) from jsonb_array_elements(p_bids) as item(value)) then
    raise exception 'A member cannot have more than one bid';
  end if;
  if exists (
    select 1
    from jsonb_array_elements(p_bids) as item(value)
    where not exists (
      select 1 from public.memberships m
      where m.id = (item.value->>'membership_id')::uuid and m.group_id = v_group_id
    )
  ) then
    raise exception 'Every bidder must be a member of this group';
  end if;
  if p_winner is not null and not exists (
    select 1 from public.memberships m
    where m.id = p_winner and m.group_id = v_group_id
      and (m.status = 'ACTIVE' or p_winner = v_auction.winner_membership)
  ) then
    raise exception 'Choose an active member of this group as the winner';
  end if;
  if p_winner is null and p_bid <> 0 then
    raise exception 'An auction without a winner cannot have a bid';
  end if;
  if p_winner is null and p_prize is not null then
    raise exception 'An auction without a winner cannot have a prize amount';
  end if;
  if p_winner is null and jsonb_array_length(p_bids) > 0 then
    raise exception 'An auction without a winner cannot have bids';
  end if;
  if p_winner is not null and exists (
    select 1 from public.auctions a
    where a.group_id = v_group_id and a.winner_membership = p_winner and a.id <> p_auction_id
  ) then
    raise exception 'This member has already won an auction in this group';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object('membership_id', a.membership_id, 'bid', a.bid_amount) order by a.membership_id), '[]'::jsonb)
  into v_old_bids from public.auction_bids a where a.auction_id = p_auction_id;
  select coalesce(jsonb_agg(jsonb_build_object(
      'membership_id', (item.value->>'membership_id')::uuid,
      'bid', (item.value->>'bid')::bigint
    ) order by (item.value->>'membership_id')::uuid), '[]'::jsonb)
  into v_new_bids from jsonb_array_elements(p_bids) as item(value);

  v_prize := case when p_winner is null then null
    else coalesce(p_prize, greatest(v_group.chit_value - p_bid
      - case when coalesce(v_group.rule_config->>'commission_from', 'discount') = 'payout'
        then coalesce(p_commission, 0) else 0 end, 0)) end;
  v_terms_changed :=
    (v_auction.winner_membership, v_auction.discount_bid, v_auction.dividend, v_auction.commission, v_auction.prize_amount)
      is distinct from (p_winner, p_bid, p_div, coalesce(p_commission, 0), v_prize)
    or v_old_bids is distinct from v_new_bids;
  update public.auctions
  set winner_membership = p_winner,
      discount_bid = p_bid,
      dividend = p_div,
      auction_date = coalesce(p_auction_date, v_auction.auction_date),
      commission = coalesce(p_commission, 0),
      prize_amount = v_prize,
      notes = nullif(trim(p_notes), '')
  where id = p_auction_id;

  delete from public.auction_bids where auction_id = p_auction_id;
  insert into public.auction_bids(auction_id, membership_id, bid_amount)
  select p_auction_id, (item.value->>'membership_id')::uuid, (item.value->>'bid')::bigint
  from jsonb_array_elements(p_bids) as item(value);

  if v_terms_changed then
    update public.installments i
    set dividend = p_div,
        net = case when p_winner is not null and i.membership_id = p_winner
              and coalesce(i.rule_config->>'prized_member_instalment', 'unset') = 'full_gross'
          then i.gross else greatest(i.gross - p_div, 0) end
    where i.group_id = v_group_id and i.month_label = v_auction.month_label
      and i.status <> 'CANCELLED'
      and i.paid = 0
      and not exists (select 1 from public.payment_allocations a where a.installment_id = i.id);

    update public.memberships m
    set prized = exists (
      select 1 from public.auctions a
      where a.group_id = v_group_id and a.winner_membership = m.id
    )
    where m.group_id = v_group_id;

    update public.chit_groups
    set current_dividend = p_div
    where id = v_group_id and current_month = v_auction.month_label;
  end if;
end
$$;





