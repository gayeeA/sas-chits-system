-- Historical auction corrections recalculate every installment of the auction
-- month, including installments that are already paid. Corrections can be made
-- any number of times. Receipts and payment allocations are never edited:
-- any amount paid above a revised installment becomes credit that is applied,
-- oldest month first, to that ticket's later unpaid installments.
--
-- Credit history is append-only. When an auction is corrected again, earlier
-- credit applications for the affected tickets are reversed (a reversal row is
-- added, nothing is deleted) and the credit is recalculated from scratch.

-- ============ Tables ============

create table public.installment_term_correction_audit (
  id uuid primary key default gen_random_uuid(),
  auction_id uuid not null references public.auctions(id),
  installment_id uuid not null references public.installments(id),
  group_id uuid not null references public.chit_groups(id),
  month_label text not null,
  old_dividend bigint not null,
  new_dividend bigint not null,
  old_net bigint not null,
  new_net bigint not null,
  paid_at_correction bigint not null,
  advance_credit bigint not null,
  changed_by uuid not null references auth.users(id),
  reason text not null,
  created_at timestamptz not null default transaction_timestamp()
);
create index installment_term_correction_audit_installment_idx
  on public.installment_term_correction_audit(installment_id, created_at desc);

create table public.installment_credit_applications (
  id uuid primary key default gen_random_uuid(),
  source_installment_id uuid not null references public.installments(id),
  target_installment_id uuid not null references public.installments(id),
  correction_audit_id uuid references public.installment_term_correction_audit(id),
  amount bigint not null check (amount > 0),
  -- Null when credit is applied automatically while new installments are created.
  created_by uuid references auth.users(id),
  created_at timestamptz not null default transaction_timestamp(),
  check (source_installment_id <> target_installment_id)
);
create index installment_credit_applications_source_idx
  on public.installment_credit_applications(source_installment_id);
create index installment_credit_applications_target_idx
  on public.installment_credit_applications(target_installment_id);

create table public.installment_credit_application_reversals (
  id uuid primary key default gen_random_uuid(),
  application_id uuid not null unique references public.installment_credit_applications(id),
  correction_audit_id uuid references public.installment_term_correction_audit(id),
  reason text not null,
  reversed_by uuid references auth.users(id),
  created_at timestamptz not null default transaction_timestamp()
);

do $$
declare t text;
begin
  foreach t in array array[
    'installment_term_correction_audit',
    'installment_credit_applications',
    'installment_credit_application_reversals'
  ] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from public, anon, authenticated', t);
    execute format('grant select on public.%I to authenticated', t);
    execute format('create policy %I on public.%I for select to authenticated using (public.is_manager())',
      t || '_manager_read', t);
  end loop;
end
$$;

-- Correction and credit history can only be added to.
create or replace function public.guard_installment_credit_history()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'Installment correction and credit history cannot be changed or deleted';
end
$$;

create trigger installment_term_correction_audit_guard
  before update or delete on public.installment_term_correction_audit
  for each row execute function public.guard_installment_credit_history();
create trigger installment_credit_applications_guard
  before update or delete on public.installment_credit_applications
  for each row execute function public.guard_installment_credit_history();
create trigger installment_credit_application_reversals_guard
  before update or delete on public.installment_credit_application_reversals
  for each row execute function public.guard_installment_credit_history();

-- ============ Credit totals ============

-- Internal helpers: no access check, callable only from other database functions.
create or replace function public.installment_credit_applied_internal(p_installment_id uuid)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select coalesce(sum(a.amount), 0)::bigint
  from public.installment_credit_applications a
  where a.target_installment_id = p_installment_id
    and not exists (select 1 from public.installment_credit_application_reversals r
      where r.application_id = a.id)
$$;

create or replace function public.installment_credit_applied_from_internal(p_installment_id uuid)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select coalesce(sum(a.amount), 0)::bigint
  from public.installment_credit_applications a
  where a.source_installment_id = p_installment_id
    and not exists (select 1 from public.installment_credit_application_reversals r
      where r.application_id = a.id)
$$;

revoke all on function public.installment_credit_applied_internal(uuid) from public, anon, authenticated;
revoke all on function public.installment_credit_applied_from_internal(uuid) from public, anon, authenticated;

-- Checked versions used by the views: managers see every ticket, collectors
-- only their assigned tickets; anyone else gets 0.
create or replace function public.installment_can_view_credit(p_installment_id uuid)
returns boolean
language sql stable security definer set search_path = ''
as $$
  select auth.uid() is not null and (public.is_manager() or exists (
    select 1 from public.installments i
    join public.memberships m on m.id = i.membership_id
    where i.id = p_installment_id and m.assigned_agent = auth.uid()
  ))
$$;

create or replace function public.installment_credit_applied(p_installment_id uuid)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select case when public.installment_can_view_credit(p_installment_id)
    then public.installment_credit_applied_internal(p_installment_id) else 0 end::bigint
$$;

create or replace function public.installment_credit_applied_from(p_installment_id uuid)
returns bigint
language sql stable security definer set search_path = ''
as $$
  select case when public.installment_can_view_credit(p_installment_id)
    then public.installment_credit_applied_from_internal(p_installment_id) else 0 end::bigint
$$;

revoke all on function public.installment_can_view_credit(uuid) from public, anon;
revoke all on function public.installment_credit_applied(uuid) from public, anon;
revoke all on function public.installment_credit_applied_from(uuid) from public, anon;
grant execute on function public.installment_can_view_credit(uuid) to authenticated;
grant execute on function public.installment_credit_applied(uuid) to authenticated;
grant execute on function public.installment_credit_applied_from(uuid) to authenticated;

-- ============ Reversing and applying credit ============

create or replace function public.reverse_membership_installment_credits_internal(
  p_membership_id uuid,
  p_correction_audit_id uuid,
  p_reason text
) returns void
language plpgsql security definer set search_path = ''
as $$
begin
  insert into public.installment_credit_application_reversals(
    application_id, correction_audit_id, reason, reversed_by
  )
  select a.id, p_correction_audit_id, p_reason, auth.uid()
  from public.installment_credit_applications a
  join public.installments src on src.id = a.source_installment_id
  where src.membership_id = p_membership_id
    and not exists (select 1 from public.installment_credit_application_reversals r
      where r.application_id = a.id);
end
$$;

-- Apply each ticket's unused overpayment to its later unpaid installments,
-- oldest first, then bring the stored installment status in line.
create or replace function public.apply_membership_installment_credits_internal(p_membership_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
declare
  source_row record;
  target_row record;
  available bigint;
  applied bigint;
begin
  perform 1 from public.installments i
  where i.membership_id = p_membership_id
  order by i.due_date, i.month_label, i.id for update;

  for source_row in
    select i.id, i.month_label,
      (select h.id from public.installment_term_correction_audit h
        where h.installment_id = i.id order by h.created_at desc limit 1) correction_audit_id
    from public.installments i
    where i.membership_id = p_membership_id and i.status <> 'CANCELLED'
      and i.paid > greatest(i.gross - i.dividend, 0)
    order by i.month_label, i.id
  loop
    select greatest(i.paid - greatest(i.gross - i.dividend, 0)
        - public.installment_credit_applied_from_internal(i.id), 0)
      into available
    from public.installments i where i.id = source_row.id;

    for target_row in
      select i.id
      from public.installments i
      where i.membership_id = p_membership_id
        and i.status <> 'CANCELLED'
        and i.month_label > source_row.month_label
      order by i.month_label, i.due_date, i.id
    loop
      exit when available <= 0;
      select least(available, greatest(greatest(i.gross - i.dividend, 0) - i.paid
          - public.installment_credit_applied_internal(i.id), 0))
        into applied
      from public.installments i where i.id = target_row.id;
      if applied > 0 then
        insert into public.installment_credit_applications(
          source_installment_id, target_installment_id, correction_audit_id, amount, created_by
        ) values (source_row.id, target_row.id, source_row.correction_audit_id, applied, auth.uid());
        available := available - applied;
      end if;
    end loop;
  end loop;

  update public.installments i
  set status = s.new_status
  from (
    select x.id, case
      when x.paid + public.installment_credit_applied_internal(x.id) >= greatest(x.gross - x.dividend, 0) then 'PAID'
      when x.paid + public.installment_credit_applied_internal(x.id) > 0 then 'PARTIAL'
      when x.due_date < current_date then 'OVERDUE'
      else 'OPEN' end new_status
    from public.installments x
    where x.membership_id = p_membership_id and x.status <> 'CANCELLED'
  ) s
  where i.id = s.id and i.status is distinct from s.new_status;
end
$$;

revoke all on function public.reverse_membership_installment_credits_internal(uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.apply_membership_installment_credits_internal(uuid) from public, anon, authenticated;

-- Manual re-run for an owner or manager (for example after a data repair).
create or replace function public.apply_membership_installment_credits(p_membership_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if auth.uid() is null or not public.is_manager() then
    raise exception 'Only an owner or manager can apply installment credits';
  end if;
  perform public.apply_membership_installment_credits_internal(p_membership_id);
end
$$;

revoke all on function public.apply_membership_installment_credits(uuid) from public, anon;
grant execute on function public.apply_membership_installment_credits(uuid) to authenticated;

-- New installments (next month's auction) immediately use any credit left over.
create or replace function public.apply_new_installment_credits()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.apply_membership_installment_credits_internal(new.membership_id);
  return new;
end
$$;

create trigger installments_apply_existing_credits
  after insert on public.installments
  for each row execute function public.apply_new_installment_credits();

-- A receipt cancellation or correction that lowers a paid amount recalculates
-- the ticket's credit instead of failing.
create or replace function public.recalculate_credits_after_payment_change()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if exists (
    select 1 from public.installment_credit_applications a
    join public.installments src on src.id = a.source_installment_id
    where src.membership_id = new.membership_id
      and not exists (select 1 from public.installment_credit_application_reversals r
        where r.application_id = a.id)
  ) then
    perform public.reverse_membership_installment_credits_internal(
      new.membership_id, null, 'Recorded payment reduced');
  end if;
  perform public.apply_membership_installment_credits_internal(new.membership_id);
  return new;
end
$$;

create trigger installments_recalculate_credits_after_payment_change
  after update of paid on public.installments
  for each row
  when (new.paid < old.paid)
  execute function public.recalculate_credits_after_payment_change();

-- ============ Installment guard ============

create or replace function public.financial_rows_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'Financial history cannot be deleted';
  end if;

  if tg_table_name = 'installments' then
    if (new.id, new.membership_id, new.group_id, new.month_label)
        is distinct from (old.id, old.membership_id, old.group_id, old.month_label) then
      raise exception 'Installment identity cannot be changed';
    end if;

    if (new.gross, new.dividend, new.net, new.rule_config, new.due_date)
        is distinct from (old.gross, old.dividend, old.net, old.rule_config, old.due_date) then
      -- Paid installments change only through an audited auction correction.
      if (old.paid > 0 or exists (
            select 1 from public.payment_allocations a where a.installment_id = old.id
          ))
          and not exists (
            select 1
            from public.installment_term_correction_audit h
            where h.installment_id = old.id
              and h.old_dividend = old.dividend
              and h.new_dividend = new.dividend
              and h.old_net = old.net
              and h.new_net = new.net
              and h.changed_by = auth.uid()
              and h.created_at = transaction_timestamp()
          ) then
        raise exception 'Installment terms with payment history require an audited auction correction';
      end if;

      -- Credit must be reversed before terms change; the auction correction does this.
      if exists (
          select 1 from public.installment_credit_applications a
          where (a.source_installment_id = old.id or a.target_installment_id = old.id)
            and not exists (select 1 from public.installment_credit_application_reversals r
              where r.application_id = a.id)
        ) then
        raise exception 'Reverse the credit applied to or from this installment before changing its terms';
      end if;
    end if;
  end if;

  if tg_table_name = 'payment_allocations' then
    raise exception 'Payment allocations are immutable';
  end if;

  return new;
end
$$;

-- ============ Auction correction ============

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
  v_reason text;
  v_correction record;
  v_membership_id uuid;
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
  where i.group_id = v_group_id
  order by i.membership_id, i.due_date, i.month_label, i.id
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
  v_reason := coalesce(nullif(trim(p_notes), ''), 'Historical auction terms correction');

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
    -- A full-gross prized winner pays the gross with no dividend, matching how
    -- the installment is created when the auction is first recorded.
    for v_correction in
      with revised as (
        select i.*,
          case when p_winner is not null and i.membership_id = p_winner
                and coalesce(i.rule_config->>'prized_member_instalment', 'unset') = 'full_gross'
            then 0 else p_div end new_dividend
        from public.installments i
        where i.group_id = v_group_id and i.month_label = v_auction.month_label
          and i.status <> 'CANCELLED'
      )
      select r.id, r.membership_id, r.group_id, r.month_label, r.dividend, r.net, r.paid,
        r.new_dividend, greatest(r.gross - r.new_dividend, 0) new_net
      from revised r
      where (r.dividend, r.net) is distinct from (r.new_dividend, greatest(r.gross - r.new_dividend, 0))
      order by r.membership_id
    loop
      insert into public.installment_term_correction_audit(
        auction_id, installment_id, group_id, month_label,
        old_dividend, new_dividend, old_net, new_net,
        paid_at_correction, advance_credit, changed_by, reason
      ) values (
        v_auction.id, v_correction.id, v_correction.group_id, v_correction.month_label,
        v_correction.dividend, v_correction.new_dividend, v_correction.net, v_correction.new_net,
        v_correction.paid, greatest(v_correction.paid - v_correction.new_net, 0), auth.uid(), v_reason
      );

      perform public.reverse_membership_installment_credits_internal(
        v_correction.membership_id,
        (select h.id from public.installment_term_correction_audit h
          where h.installment_id = v_correction.id order by h.created_at desc limit 1),
        'Auction terms corrected: ' || v_reason);

      update public.installments i
      set dividend = v_correction.new_dividend,
          net = v_correction.new_net
      where i.id = v_correction.id;
    end loop;

    update public.memberships m
    set prized = exists (
      select 1 from public.auctions a
      where a.group_id = v_group_id and a.winner_membership = m.id
    )
    where m.group_id = v_group_id;

    update public.chit_groups
    set current_dividend = p_div
    where id = v_group_id and current_month = v_auction.month_label;

    for v_membership_id in
      select m.id from public.memberships m where m.group_id = v_group_id order by m.id
    loop
      perform public.apply_membership_installment_credits_internal(v_membership_id);
    end loop;
  end if;
end
$$;

revoke all on function public.update_auction_full(uuid, uuid, bigint, bigint, date, bigint, bigint, jsonb, text) from public, anon;
grant execute on function public.update_auction_full(uuid, uuid, bigint, bigint, date, bigint, bigint, jsonb, text) to authenticated;

-- ============ Views ============

create or replace view public.installment_status with (security_invoker = true) as
select i.id installment_id, i.membership_id, i.group_id, i.month_label, i.due_date,
  i.gross, i.dividend, greatest(i.gross - i.dividend, 0) amount_due,
  least(i.paid, greatest(i.gross - i.dividend, 0)) paid,
  greatest(greatest(i.gross - i.dividend, 0) - i.paid - cr.applied, 0) balance,
  case when i.paid + cr.applied >= greatest(i.gross - i.dividend, 0) then 'PAID'
       when i.due_date < current_date then 'OVERDUE'
       when i.paid + cr.applied > 0 then 'PARTIAL' else 'PENDING' end status,
  (i.paid + cr.applied > 0
    and i.paid + cr.applied < greatest(i.gross - i.dividend, 0)) is_partial,
  m.ticket_no, m.customer_id, m.prized, c.name member_name, c.member_code, c.phone,
  g.series, g.name group_name,
  i.rule_config,
  i.paid recorded_paid,
  cr.applied credit_applied,
  cr.applied_from credit_applied_from,
  greatest(i.paid - greatest(i.gross - i.dividend, 0) - cr.applied_from, 0)::bigint overpayment
from public.installments i
join public.memberships m on m.id = i.membership_id
join public.customers c on c.id = m.customer_id
join public.chit_groups g on g.id = i.group_id
cross join lateral (
  select public.installment_credit_applied(i.id) applied,
    public.installment_credit_applied_from(i.id) applied_from
) cr
where i.status <> 'CANCELLED';

create or replace view public.member_outstanding with (security_invoker = true) as
select
  m.id membership_id, m.customer_id, m.ticket_no, m.prized, m.status membership_status,
  c.name, c.member_code, c.phone, c.status member_status,
  g.id group_id, g.series, g.name group_name, g.status group_status,
  g.current_month, g.current_dividend dividend,
  coalesce(sum(s.amount_due) filter (where s.month_label = g.current_month), 0)::bigint due,
  coalesce(sum(least(s.paid, s.amount_due)) filter (where s.month_label = g.current_month), 0)::bigint paid,
  coalesce(sum(s.balance) filter (where s.month_label < g.current_month), 0)::bigint arrears,
  coalesce(sum(s.balance) filter (where s.month_label = g.current_month), 0)::bigint current_balance,
  coalesce(sum(s.balance) filter (where s.month_label <= g.current_month), 0)::bigint total_outstanding,
  coalesce(sum(s.balance) filter (where s.due_date < current_date), 0)::bigint overdue,
  count(*) filter (where s.due_date < current_date and s.balance > 0) overdue_months,
  min(s.due_date) filter (where s.balance > 0) oldest_due_date,
  coalesce(sum(least(s.paid, s.amount_due)), 0)::bigint total_paid,
  m.assigned_agent,
  coalesce(sum(s.gross) filter (where s.month_label = g.current_month), 0)::bigint current_gross,
  coalesce(sum(s.dividend) filter (where s.month_label = g.current_month), 0)::bigint current_dividend,
  (
    coalesce((select sum(a.amount) from public.payment_allocations a
      join public.receipts r on r.id = a.receipt_id
      where r.membership_id = m.id and r.status = 'ACTIVE' and a.allocation_type = 'ADVANCE'), 0)
    + coalesce(sum(s.overpayment), 0)
  )::bigint advance_credit,
  coalesce(sum(least(s.paid, s.amount_due)), 0)::bigint subscription_paid,
  coalesce((select sum(ch.amount) from public.member_interest_charges ch
    left join public.member_interest_charge_reversals rev on rev.charge_id = ch.id
    where ch.membership_id = m.id and rev.id is null), 0)::bigint interest_due,
  coalesce((select sum(r.total) from public.receipts r
    where r.membership_id = m.id and r.status = 'ACTIVE'), 0)::bigint total_received,
  -- New columns go last so the existing view can be replaced in place.
  coalesce(sum(s.credit_applied) filter (where s.month_label = g.current_month), 0)::bigint current_credit_applied
from public.memberships m
join public.customers c on c.id = m.customer_id
join public.chit_groups g on g.id = m.group_id
left join public.installment_status s on s.membership_id = m.id
where public.is_manager() or m.assigned_agent = auth.uid()
group by m.id, c.id, g.id;

-- ============ Payments use applied credit ============

-- Ask for and allocate only what is still owed after credit, without editing
-- receipts or their original payment allocations.
do $$
declare
  target_oid oid;
  function_definition text;
  corrected_definition text;
  leftover text;
begin
  foreach target_oid in array array[
    'public.payment_quote(uuid,text)'::regprocedure::oid,
    'public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint)'::regprocedure::oid
  ] loop
    function_definition := pg_get_functiondef(target_oid);
    corrected_definition := replace(function_definition,
      'greatest(i.net - i.paid, 0)',
      'greatest(i.net - i.paid - public.installment_credit_applied_internal(i.id), 0)');
    corrected_definition := replace(corrected_definition,
      'greatest(greatest(i.gross - i.dividend, 0) - i.paid, 0)',
      'greatest(greatest(i.gross - i.dividend, 0) - i.paid - public.installment_credit_applied_internal(i.id), 0)');
    corrected_definition := replace(corrected_definition,
      'greatest(v_installment.net - v_installment.paid, 0)',
      'greatest(v_installment.net - v_installment.paid - public.installment_credit_applied_internal(v_installment.id), 0)');
    corrected_definition := replace(corrected_definition,
      'i.net > i.paid',
      'i.net > i.paid + public.installment_credit_applied_internal(i.id)');
    corrected_definition := replace(corrected_definition,
      'greatest(i.gross - i.dividend, 0) > i.paid',
      'greatest(i.gross - i.dividend, 0) > i.paid + public.installment_credit_applied_internal(i.id)');
    corrected_definition := replace(corrected_definition,
      'i.paid + alloc_amount >= i.net',
      'i.paid + public.installment_credit_applied_internal(i.id) + alloc_amount >= i.net');
    corrected_definition := replace(corrected_definition,
      'i.paid + alloc_amount > 0 then ''PARTIAL''',
      'i.paid + public.installment_credit_applied_internal(i.id) + alloc_amount > 0 then ''PARTIAL''');
    if corrected_definition = function_definition then
      raise exception 'Could not locate installment payment calculations in %', target_oid::regprocedure;
    end if;
    -- Stop rather than leave any balance calculation that ignores credit.
    foreach leftover in array array[
      'i.net - i.paid, 0)', 'v_installment.net - v_installment.paid, 0)',
      'i.gross - i.dividend, 0) - i.paid, 0)', 'i.net > i.paid then', 'i.net > i.paid' || E'\n',
      'i.gross - i.dividend, 0) > i.paid' || E'\n', 'i.paid + alloc_amount >= i.net'
    ] loop
      if position(leftover in corrected_definition) > 0 then
        raise exception 'Unpatched installment calculation "%" remains in %', leftover, target_oid::regprocedure;
      end if;
    end loop;
    execute corrected_definition;
  end loop;
end
$$;

notify pgrst, 'reload schema';
