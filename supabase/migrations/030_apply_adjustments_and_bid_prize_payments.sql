-- Record Payment adjustments now count, advance credit reduces later dues, and a
-- payout can pay the winner's instalment out of the bid prize. Run after 029.
--
-- 1. Amount received is split: penalty, interest, agent commission, others and
--    future are taken out first; the rest pays the instalments. Only money that is
--    left after the dues is kept as advance ("future") credit.
-- 2. Advance credit pays the ticket's later unpaid instalments automatically,
--    now for existing advances and whenever a new month is created.
-- 3. BP adjustment is money kept from the bid prize. It pays the instalment but is
--    never counted as cash collected (receipts.cash_total).
-- 4. record_payout saves the payout and the instalment paid from it together.
--
-- Receipts saved before this migration keep their amounts: their adjustments were
-- notes only (adjustments_applied = false). No receipt or allocation is edited.

-- ============ Columns ============

alter table public.receipts
  add column if not exists future_adjustment bigint not null default 0 check (future_adjustment >= 0),
  add column if not exists others_adjustment bigint not null default 0 check (others_adjustment >= 0),
  add column if not exists others_description text,
  add column if not exists adjustments_applied boolean not null default false;
alter table public.receipts
  add column if not exists cash_total bigint generated always as (
    cur + arrears + future + penalty + others
      - case when adjustments_applied then bp_adjustment else 0 end) stored;

alter table public.receipts drop constraint if exists receipts_mode_check;
alter table public.receipts add constraint receipts_mode_check
  check (mode in ('Cash', 'Cheque', 'UPI', 'Bank Transfer', 'Bid Prize'));

-- Generated columns are not computed yet inside BEFORE triggers, so both are excluded.
create or replace function public.receipts_guard()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then raise exception 'Receipts cannot be deleted; cancel instead'; end if;
  if (to_jsonb(new) - 'status' - 'cancelled_reason' - 'total' - 'cash_total')
      <> (to_jsonb(old) - 'status' - 'cancelled_reason' - 'total' - 'cash_total') then
    raise exception 'Receipts are immutable; cancel instead';
  end if;
  if old.status = 'CANCELLED' then raise exception 'Cancelled receipts cannot be changed'; end if;
  if new.status = 'ACTIVE' and new.cancelled_reason is distinct from old.cancelled_reason then
    raise exception 'Cancellation reason is only set while cancelling';
  end if;
  if new.status = 'CANCELLED' and nullif(trim(new.cancelled_reason), '') is null then
    raise exception 'A cancellation reason is required';
  end if;
  return new;
end
$$;

alter table public.payment_allocations
  drop constraint payment_allocations_type_check,
  drop constraint payment_allocations_installment_check,
  add constraint payment_allocations_type_check
    check (allocation_type in ('ARREARS','CURRENT','FUTURE','PENALTY','INTEREST','COMMISSION','OTHER','ADVANCE','REVERSAL')),
  add constraint payment_allocations_installment_check
    check (
      (allocation_type in ('PENALTY','INTEREST','COMMISSION','OTHER','ADVANCE') and installment_id is null)
      or allocation_type = 'REVERSAL'
      or (allocation_type in ('ARREARS','CURRENT','FUTURE') and installment_id is not null)
    );

-- other_deductions stays the full amount deducted; these two say what is inside it.
alter table public.payouts
  add column if not exists instalment_deduction bigint not null default 0 check (instalment_deduction >= 0),
  add column if not exists gst_amount bigint not null default 0 check (gst_amount >= 0);
alter table public.payouts drop constraint if exists payouts_deduction_parts_check;
alter table public.payouts add constraint payouts_deduction_parts_check
  check (instalment_deduction + gst_amount <= other_deductions);

create table public.payout_receipts (
  payout_id uuid not null references public.payouts(id),
  receipt_id uuid not null references public.receipts(id),
  -- True when the receipt exists only because of this payout's deduction.
  created_for_payout boolean not null,
  created_at timestamptz not null default now(),
  primary key (payout_id, receipt_id)
);
create index payout_receipts_receipt_idx on public.payout_receipts(receipt_id);
alter table public.payout_receipts enable row level security;
revoke all on public.payout_receipts from public, anon, authenticated;
grant select on public.payout_receipts to authenticated;
create policy payout_receipts_read on public.payout_receipts
  for select to authenticated using ((select public.is_manager()));

-- ============ Advance credit can pay later instalments ============

alter table public.installment_credit_applications
  alter column source_installment_id drop not null,
  add column source_receipt_id uuid references public.receipts(id),
  add constraint installment_credit_applications_one_source
    check (num_nonnulls(source_installment_id, source_receipt_id) = 1);
create index installment_credit_applications_receipt_idx
  on public.installment_credit_applications(source_receipt_id) where source_receipt_id is not null;

-- Credit never crosses tickets, so the target finds every application of a ticket.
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
  join public.installments tgt on tgt.id = a.target_installment_id
  where tgt.membership_id = p_membership_id
    and not exists (select 1 from public.installment_credit_application_reversals r
      where r.application_id = a.id);
end
$$;

create or replace function public.recalculate_credits_after_payment_change()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  perform public.reverse_membership_installment_credits_internal(
    new.membership_id, null, 'Recorded payment reduced');
  perform public.apply_membership_installment_credits_internal(new.membership_id);
  return new;
end
$$;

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

  -- Advance credit kept on receipts pays instalments after the receipt's month.
  for source_row in
    select r.id, r.month_label, sum(a.amount)::bigint amount
    from public.receipts r
    join public.payment_allocations a on a.receipt_id = r.id and a.allocation_type = 'ADVANCE'
    where r.membership_id = p_membership_id and r.status = 'ACTIVE'
    group by r.id
    order by r.receipt_date, r.receipt_no
  loop
    select source_row.amount - coalesce(sum(a.amount), 0) into available
    from public.installment_credit_applications a
    where a.source_receipt_id = source_row.id
      and not exists (select 1 from public.installment_credit_application_reversals r
        where r.application_id = a.id);
    for target_row in
      select i.id
      from public.installments i
      where i.membership_id = p_membership_id
        and i.status <> 'CANCELLED'
        and i.month_label > coalesce(source_row.month_label, '')
      order by i.month_label, i.due_date, i.id
    loop
      exit when available <= 0;
      select least(available, greatest(greatest(i.gross - i.dividend, 0) - i.paid
          - public.installment_credit_applied_internal(i.id), 0))
        into applied
      from public.installments i where i.id = target_row.id;
      if applied > 0 then
        insert into public.installment_credit_applications(
          source_receipt_id, target_installment_id, amount, created_by
        ) values (source_row.id, target_row.id, applied, auth.uid());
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

-- Cancelling or editing a receipt takes back the advance it gave to later months.
-- Runs after receipt_cancel_reversal (triggers fire in name order).
create or replace function public.recalculate_credits_after_receipt_cancel()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  if exists (select 1 from public.payment_allocations a
      where a.receipt_id = new.id and a.allocation_type = 'ADVANCE') then
    perform public.reverse_membership_installment_credits_internal(
      new.membership_id, null, 'Receipt cancelled');
    perform public.apply_membership_installment_credits_internal(new.membership_id);
  end if;
  return new;
end
$$;
create trigger receipt_cancel_zz_recalculate_credits
  after update of status on public.receipts
  for each row when (old.status = 'ACTIVE' and new.status = 'CANCELLED')
  execute function public.recalculate_credits_after_receipt_cancel();

-- ============ Totals and views ============

create or replace function public.visible_installment_credits()
returns table (installment_id uuid, applied bigint, applied_from bigint)
language sql stable security definer set search_path = ''
as $$
  with active as (
    select a.source_installment_id, a.target_installment_id, a.amount
    from public.installment_credit_applications a
    where not exists (select 1 from public.installment_credit_application_reversals r
      where r.application_id = a.id)
  ), totals as (
    select x.id, sum(x.applied)::bigint applied, sum(x.applied_from)::bigint applied_from
    from (
      select target_installment_id id, amount applied, 0::bigint applied_from from active
      union all
      select source_installment_id, 0::bigint, amount from active
      where source_installment_id is not null
    ) x
    group by x.id
  )
  select t.id, t.applied, t.applied_from
  from totals t
  join public.installments i on i.id = t.id
  join public.memberships m on m.id = i.membership_id
  where (select auth.uid()) is not null
    and ((select public.is_manager()) or m.assigned_agent = (select auth.uid()))
$$;


-- Advance credit already used by later instalments, per ticket.
create or replace function public.visible_receipt_credits()
returns table (membership_id uuid, applied bigint)
language sql stable security definer set search_path = ''
as $$
  select r.membership_id, sum(a.amount)::bigint
  from public.installment_credit_applications a
  join public.receipts r on r.id = a.source_receipt_id
  join public.memberships m on m.id = r.membership_id
  where (select auth.uid()) is not null
    and ((select public.is_manager()) or m.assigned_agent = (select auth.uid()))
    and not exists (select 1 from public.installment_credit_application_reversals x
      where x.application_id = a.id)
  group by r.membership_id
$$;
revoke all on function public.visible_receipt_credits() from public, anon;
grant execute on function public.visible_receipt_credits() to authenticated;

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
    - coalesce(max(rc.applied), 0)
    + coalesce(sum(s.overpayment), 0)
  )::bigint advance_credit,
  coalesce(sum(least(s.paid, s.amount_due)), 0)::bigint subscription_paid,
  greatest(coalesce((select sum(ch.amount) from public.member_interest_charges ch
    left join public.member_interest_charge_reversals rev on rev.charge_id = ch.id
    where ch.membership_id = m.id and rev.id is null), 0)
    - coalesce((select sum(a.amount) from public.payment_allocations a
      join public.receipts r on r.id = a.receipt_id
      where r.membership_id = m.id and r.status = 'ACTIVE' and a.allocation_type = 'INTEREST'), 0), 0)::bigint interest_due,
  coalesce((select sum(r.cash_total) from public.receipts r
    where r.membership_id = m.id and r.status = 'ACTIVE'), 0)::bigint total_received,
  coalesce(sum(s.credit_applied) filter (where s.month_label = g.current_month), 0)::bigint current_credit_applied
from public.memberships m
join public.customers c on c.id = m.customer_id
join public.chit_groups g on g.id = m.group_id
left join public.installment_status s on s.membership_id = m.id
left join public.visible_receipt_credits() rc on rc.membership_id = m.id
where (select public.is_manager()) or m.assigned_agent = (select auth.uid())
group by m.id, c.id, g.id;

-- ============ Record payment ============

drop function public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint);
drop function public.record_payment_idempotent(uuid,uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint);
drop function public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text,bigint,bigint,bigint,bigint,bigint);
drop function public.correct_receipt(uuid,bigint,text,text,date,text,text,text,date,text,text,text,text,bigint,bigint,bigint,bigint,bigint);

create function public.record_payment(
  p_membership_id uuid,
  p_month_label text,
  p_amount bigint,
  p_mode text default 'Cash',
  p_bank text default null,
  p_ref_no text default null,
  p_ref_date date default null,
  p_received_by text default null,
  p_notes text default null,
  p_receipt_date date default null,
  p_future_arrears bigint default 0,
  p_future_interest bigint default 0,
  p_future_penalty bigint default 0,
  p_bp_adjustment bigint default 0,
  p_agent_commission_adjustment bigint default 0,
  p_future_adjustment bigint default 0,
  p_others_adjustment bigint default 0,
  p_others_description text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  g public.chit_groups%rowtype;
  v_receipt public.receipts%rowtype;
  v_installment record;
  v_payout public.payouts%rowtype;
  v_auction_id uuid;
  v_arrears_adj bigint := coalesce(p_future_arrears, 0);
  v_interest bigint := coalesce(p_future_interest, 0);
  v_penalty_adj bigint := coalesce(p_future_penalty, 0);
  v_bp bigint := coalesce(p_bp_adjustment, 0);
  v_commission bigint := coalesce(p_agent_commission_adjustment, 0);
  v_future bigint := coalesce(p_future_adjustment, 0);
  v_others bigint := coalesce(p_others_adjustment, 0);
  v_mode text := p_mode;
  v_remaining bigint;
  v_cur_due bigint;
  v_arr_due bigint;
  v_old_due bigint;
  v_cur bigint := 0;
  v_arr bigint := 0;
  v_pen bigint;
  v_auto_pen bigint := 0;
  v_dividend bigint;
  v_part bigint;
  v_type text;
  v_cur_left bigint;
  v_arr_left bigint;
  v_deduction_left bigint;
begin
  if auth.uid() is null then raise exception 'Sign in is required'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Payment amount must be positive'; end if;
  if p_month_label is null then raise exception 'Payment month is required'; end if;
  if p_receipt_date is not null and p_receipt_date > current_date then raise exception 'Payment date cannot be in the future'; end if;
  if least(v_arrears_adj, v_interest, v_penalty_adj, v_bp, v_commission, v_future, v_others) < 0 then
    raise exception 'Receipt adjustments cannot be negative';
  end if;
  v_remaining := p_amount - v_interest - v_penalty_adj - v_commission - v_others - v_future;
  if v_remaining < v_arrears_adj + v_bp then
    raise exception 'The adjustments add up to more than the amount received';
  end if;
  -- Money taken wholly from the bid prize has no cash, bank or cheque behind it.
  if v_bp = p_amount then
    v_mode := 'Bid Prize';
  elsif v_mode is null or v_mode not in ('Cash', 'Cheque', 'UPI', 'Bank Transfer') then
    raise exception 'Choose how the money was received: Cash, Cheque, UPI or Bank Transfer';
  end if;

  select cg.* into strict g from public.chit_groups cg
  join public.memberships m on m.group_id = cg.id where m.id = p_membership_id;
  if g.current_month is not null and p_month_label > g.current_month then
    raise exception 'Payments cannot be assigned to an instalment after the group current month; record excess as advance credit';
  end if;
  perform public.installment_due_date(p_month_label, g.due_day);
  perform 1 from public.installments i where i.membership_id = p_membership_id
  order by i.due_date, i.month_label, i.id for update;
  if not exists (select 1 from public.installments i
    where i.membership_id = p_membership_id and i.month_label = p_month_label) then
    raise exception 'No installment exists for this membership and month; record the monthly auction first';
  end if;

  if v_bp > 0 then
    if not public.is_manager() then
      raise exception 'Only an owner or manager can record a BP adjustment';
    end if;
    select a.id into v_auction_id from public.auctions a where a.winner_membership = p_membership_id;
    if not found then
      raise exception 'BP adjustment is taken from the bid prize, but this ticket has not won an auction';
    end if;
    select p.* into v_payout from public.payouts p
    where p.auction_id = v_auction_id and p.status = 'ACTIVE' for update;
    if found then
      -- The prize is already paid: only what that voucher held back can be used.
      select case when v_payout.instalment_deduction + v_payout.gst_amount > 0
          then v_payout.instalment_deduction else v_payout.other_deductions end
        - coalesce((select sum(r.bp_adjustment) from public.payout_receipts pr
            join public.receipts r on r.id = pr.receipt_id
            where pr.payout_id = v_payout.id and r.status = 'ACTIVE'), 0)
        into v_deduction_left;
      if v_bp > v_deduction_left then
        raise exception 'Payout voucher % is already paid and has only % rupees of deductions left to adjust',
          v_payout.voucher_no, trim(to_char(greatest(v_deduction_left, 0) / 100.0, 'FM999999999990.00'));
      end if;
    end if;
  end if;

  select
    coalesce(sum(b.balance) filter (where i.month_label = p_month_label), 0),
    coalesce(sum(b.balance) filter (where i.month_label <> p_month_label and i.due_date <= current_date), 0),
    coalesce(sum(b.balance) filter (where i.month_label < p_month_label and i.due_date <= current_date), 0),
    coalesce(sum(i.dividend) filter (where i.month_label = p_month_label), 0)
  into v_cur_due, v_arr_due, v_old_due, v_dividend
  from public.installments i
  cross join lateral (select greatest(greatest(i.gross - i.dividend, 0) - i.paid
    - public.installment_credit_applied_internal(i.id), 0) balance) b
  where i.membership_id = p_membership_id and i.status <> 'CANCELLED';

  -- Split the instalment money. BP pays the chosen month first; an entered arrears
  -- amount goes to old dues and the rest to the chosen month; otherwise oldest first
  -- (months before the chosen one, the chosen month, then later overdue months).
  v_cur := least(v_bp, v_cur_due);
  v_remaining := v_remaining - v_cur;
  v_arr := least(v_arrears_adj, v_arr_due, v_remaining);
  v_remaining := v_remaining - v_arr;
  if v_arrears_adj = 0 then
    v_part := least(v_remaining, v_old_due);
    v_arr := v_arr + v_part;
    v_remaining := v_remaining - v_part;
  end if;
  v_part := least(v_remaining, v_cur_due - v_cur);
  v_cur := v_cur + v_part;
  v_remaining := v_remaining - v_part;
  v_part := least(v_remaining, v_arr_due - v_arr);
  v_arr := v_arr + v_part;
  v_remaining := v_remaining - v_part;

  -- The group's automatic late penalty applies only when no penalty was entered.
  if v_remaining > 0 and v_penalty_adj = 0 then
    select greatest(coalesce(sum(case
      when coalesce(i.rule_config->>'penalty_mode', 'none') = 'per_day' and b.balance > 0
        then greatest(current_date - i.due_date - coalesce((i.rule_config->>'grace_days')::int, 0), 0)
          * coalesce((i.rule_config->>'penalty_value')::bigint, 0)
      when coalesce(i.rule_config->>'penalty_mode', 'none') = 'percent'
        and i.due_date + coalesce((i.rule_config->>'grace_days')::int, 0) < current_date
        then round(b.balance * coalesce((i.rule_config->>'penalty_value')::numeric, 0) / 100)::bigint
      else 0 end), 0) - coalesce((
        select sum(a.amount) from public.payment_allocations a
        join public.receipts r on r.id = a.receipt_id
        where r.membership_id = p_membership_id and r.status = 'ACTIVE'
          and a.allocation_type = 'PENALTY'
      ), 0), 0)
    into v_auto_pen
    from public.installments i
    cross join lateral (select greatest(greatest(i.gross - i.dividend, 0) - i.paid
      - public.installment_credit_applied_internal(i.id), 0) balance) b
    where i.membership_id = p_membership_id and i.status <> 'CANCELLED' and i.due_date < current_date;
    v_auto_pen := least(v_auto_pen, v_remaining);
    v_remaining := v_remaining - v_auto_pen;
  end if;
  v_pen := v_penalty_adj + v_auto_pen;
  v_future := v_future + v_remaining;

  insert into public.receipts(
    membership_id, month_label, cur, arrears, future, penalty, others,
    dividend_allowed, dividend_forfeited, mode, bank, ref_no, ref_date, received_by,
    notes, receipt_date, balance_after,
    future_arrears, future_interest, future_penalty, bp_adjustment, agent_commission_adjustment,
    future_adjustment, others_adjustment, others_description, adjustments_applied
  ) values (
    p_membership_id, p_month_label, v_cur, v_arr, v_future, v_pen + v_interest, v_others + v_commission,
    v_dividend, 0, v_mode,
    case when v_mode = 'Bid Prize' then null else p_bank end,
    case when v_mode = 'Bid Prize' then null else p_ref_no end,
    case when v_mode = 'Bid Prize' then null else p_ref_date end,
    p_received_by, nullif(trim(p_notes), ''), coalesce(p_receipt_date, current_date),
    greatest(v_cur_due + v_arr_due - v_cur - v_arr, 0),
    v_arrears_adj, v_interest, v_penalty_adj, v_bp, v_commission,
    coalesce(p_future_adjustment, 0), v_others,
    case when v_others > 0 then nullif(trim(p_others_description), '') end, true
  ) returning * into v_receipt;

  v_cur_left := v_cur;
  v_arr_left := v_arr;
  for v_installment in
    select i.id, i.month_label, i.due_date,
      greatest(greatest(i.gross - i.dividend, 0) - i.paid
        - public.installment_credit_applied_internal(i.id), 0) balance
    from public.installments i
    where i.membership_id = p_membership_id and i.status <> 'CANCELLED'
    order by i.due_date, i.month_label, i.id
  loop
    if v_installment.month_label = p_month_label then
      v_type := 'CURRENT';
      v_part := least(v_cur_left, v_installment.balance);
      v_cur_left := v_cur_left - v_part;
    elsif v_installment.due_date <= current_date then
      v_type := 'ARREARS';
      v_part := least(v_arr_left, v_installment.balance);
      v_arr_left := v_arr_left - v_part;
    else
      continue;
    end if;
    if v_part > 0 then
      insert into public.payment_allocations(receipt_id, installment_id, amount, allocation_type)
      values (v_receipt.id, v_installment.id, v_part, v_type);
      update public.installments i set paid = i.paid + v_part,
        status = case when v_part >= v_installment.balance then 'PAID' else 'PARTIAL' end
      where i.id = v_installment.id;
    end if;
  end loop;
  if v_cur_left <> 0 or v_arr_left <> 0 then
    raise exception 'Payment could not be matched to the instalments; nothing was saved';
  end if;

  insert into public.payment_allocations(receipt_id, installment_id, amount, allocation_type)
  select v_receipt.id, null, x.amount, x.kind
  from (values (v_pen, 'PENALTY'), (v_interest, 'INTEREST'), (v_commission, 'COMMISSION'),
    (v_others, 'OTHER'), (v_future, 'ADVANCE')) x(amount, kind)
  where x.amount > 0;

  if v_future > 0 then
    perform public.apply_membership_installment_credits_internal(p_membership_id);
  end if;
  if v_payout.id is not null then
    insert into public.payout_receipts(payout_id, receipt_id, created_for_payout)
    values (v_payout.id, v_receipt.id, true);
  end if;
  return v_receipt.id;
end
$$;

revoke all on function public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) from public, anon;
grant execute on function public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) to authenticated;

create function public.record_payment_idempotent(
  p_request_id uuid,
  p_membership_id uuid,
  p_month_label text,
  p_amount bigint,
  p_mode text default 'Cash',
  p_bank text default null,
  p_ref_no text default null,
  p_ref_date date default null,
  p_received_by text default null,
  p_notes text default null,
  p_receipt_date date default null,
  p_future_arrears bigint default 0,
  p_future_interest bigint default 0,
  p_future_penalty bigint default 0,
  p_bp_adjustment bigint default 0,
  p_agent_commission_adjustment bigint default 0,
  p_future_adjustment bigint default 0,
  p_others_adjustment bigint default 0,
  p_others_description text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_receipt_id uuid;
  v_owner uuid := auth.uid();
begin
  if v_owner is null then raise exception 'Sign in is required'; end if;
  if p_request_id is null then raise exception 'Request ID is required'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_request_id::text, 0));
  select receipt_id into v_receipt_id from public.payment_requests
    where request_id = p_request_id and submitted_by = v_owner;
  if found then return v_receipt_id; end if;
  if exists(select 1 from public.payment_requests where request_id = p_request_id) then
    raise exception 'This request ID belongs to another user';
  end if;
  v_receipt_id := public.record_payment(
    p_membership_id, p_month_label, p_amount, p_mode, p_bank,
    p_ref_no, p_ref_date, p_received_by, p_notes, p_receipt_date,
    p_future_arrears, p_future_interest, p_future_penalty, p_bp_adjustment, p_agent_commission_adjustment,
    p_future_adjustment, p_others_adjustment, p_others_description
  );
  insert into public.payment_requests(request_id, submitted_by, receipt_id)
  values(p_request_id, v_owner, v_receipt_id);
  return v_receipt_id;
end
$$;

revoke all on function public.record_payment_idempotent(uuid,uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) from public, anon;
grant execute on function public.record_payment_idempotent(uuid,uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) to authenticated;

create function public.record_legacy_payment(
  p_membership_id uuid,
  p_month_label text,
  p_amount bigint,
  p_receipt_date date,
  p_mode text default 'Cash',
  p_bank text default null,
  p_ref_no text default null,
  p_ref_date date default null,
  p_received_by text default null,
  p_notes text default null,
  p_paper_receipt_no text default null,
  p_paper_book text default null,
  p_source_file text default null,
  p_future_arrears bigint default 0,
  p_future_interest bigint default 0,
  p_future_penalty bigint default 0,
  p_bp_adjustment bigint default 0,
  p_agent_commission_adjustment bigint default 0,
  p_future_adjustment bigint default 0,
  p_others_adjustment bigint default 0,
  p_others_description text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_receipt_id uuid;
  v_future_arrears bigint := coalesce(p_future_arrears, 0);
  v_future_interest bigint := coalesce(p_future_interest, 0);
  v_future_penalty bigint := coalesce(p_future_penalty, 0);
  v_bp_adjustment bigint := coalesce(p_bp_adjustment, 0);
  v_agent_commission_adjustment bigint := coalesce(p_agent_commission_adjustment, 0);
begin
  if not public.is_manager() then
    raise exception 'Only an owner or manager can enter historical receipts';
  end if;
  if p_receipt_date is null or p_receipt_date > current_date then
    raise exception 'Enter a valid past or current receipt date';
  end if;
  if v_future_arrears < 0 or v_future_interest < 0 or v_future_penalty < 0
      or v_bp_adjustment < 0 or v_agent_commission_adjustment < 0 then
    raise exception 'Receipt adjustments cannot be negative';
  end if;
  if p_paper_receipt_no is not null and exists (
    select 1
    from public.legacy_receipt_sources s
    join public.receipts r on r.id = s.receipt_id
    where r.status = 'ACTIVE'
      and s.paper_receipt_no is not null
      and trim(s.paper_receipt_no) = trim(p_paper_receipt_no)
      and coalesce(nullif(trim(s.paper_book), ''), '') = coalesce(nullif(trim(p_paper_book), ''), '')
  ) then
    raise exception 'This paper receipt number is already recorded for this receipt book';
  end if;

  v_receipt_id := public.record_payment(
    p_membership_id, p_month_label, p_amount,
    p_mode, p_bank, p_ref_no, p_ref_date,
    p_received_by, p_notes, p_receipt_date,
    v_future_arrears, v_future_interest, v_future_penalty,
    v_bp_adjustment, v_agent_commission_adjustment,
    p_future_adjustment, p_others_adjustment, p_others_description
  );

  insert into public.legacy_receipt_sources(
    receipt_id, paper_receipt_no, paper_book, source_file,
    future_arrears, future_interest, future_penalty, bp_adjustment, agent_commission_adjustment
  ) values (
    v_receipt_id,
    nullif(trim(p_paper_receipt_no), ''),
    nullif(trim(p_paper_book), ''),
    nullif(trim(p_source_file), ''),
    v_future_arrears, v_future_interest, v_future_penalty,
    v_bp_adjustment, v_agent_commission_adjustment
  );

  return v_receipt_id;
end
$$;

revoke all on function public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) from public, anon;
grant execute on function public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) to authenticated;

create function public.correct_receipt(
  p_receipt_id uuid,
  p_new_amount bigint,
  p_reason text,
  p_month_label text default null,
  p_receipt_date date default null,
  p_mode text default null,
  p_bank text default null,
  p_ref_no text default null,
  p_ref_date date default null,
  p_received_by text default null,
  p_notes text default null,
  p_paper_receipt_no text default null,
  p_paper_book text default null,
  p_future_arrears bigint default null,
  p_future_interest bigint default null,
  p_future_penalty bigint default null,
  p_bp_adjustment bigint default null,
  p_agent_commission_adjustment bigint default null,
  p_future_adjustment bigint default null,
  p_others_adjustment bigint default null,
  p_others_description text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  old_receipt public.receipts%rowtype;
  old_legacy public.legacy_receipt_sources%rowtype;
  has_legacy boolean := false;
  replacement_id uuid;
  v_month_label text;
  v_receipt_date date;
  v_mode text;
  v_bank text;
  v_ref_no text;
  v_ref_date date;
  v_received_by text;
  v_notes text;
  v_paper_no text;
  v_paper_book text;
  v_future_arrears bigint;
  v_future_interest bigint;
  v_future_penalty bigint;
  v_bp_adjustment bigint;
  v_agent_commission_adjustment bigint;
  correction_note text;
begin
  if auth.uid() is null or not public.is_manager() then
    raise exception 'Only an owner or manager can edit a receipt';
  end if;
  if p_new_amount is null or p_new_amount <= 0 then
    raise exception 'Corrected amount must be positive';
  end if;
  if nullif(trim(p_reason), '') is null then
    raise exception 'Enter why this receipt is being edited';
  end if;

  select * into strict old_receipt from public.receipts where id = p_receipt_id for update;
  if old_receipt.status <> 'ACTIVE' then
    raise exception 'Only an active receipt can be edited';
  end if;
  if old_receipt.mode = 'Cheque' and exists (
    select 1 from public.cheque_tracking c
    where c.receipt_id = old_receipt.id and c.clearance_status <> 'PENDING'
  ) then
    raise exception 'A cleared or bounced cheque receipt cannot be edited here';
  end if;

  select * into old_legacy from public.legacy_receipt_sources where receipt_id = old_receipt.id;
  has_legacy := found;

  v_month_label := coalesce(nullif(trim(p_month_label), ''), old_receipt.month_label);
  v_receipt_date := coalesce(p_receipt_date, old_receipt.receipt_date);
  v_mode := coalesce(nullif(trim(p_mode), ''), old_receipt.mode);
  v_bank := case when v_mode in ('Cash', 'Bid Prize') then null else nullif(trim(p_bank), '') end;
  v_ref_no := case when v_mode in ('Cash', 'Bid Prize') then null else nullif(trim(p_ref_no), '') end;
  v_ref_date := case when v_mode = 'Cheque' then p_ref_date else null end;
  v_received_by := nullif(trim(p_received_by), '');
  v_notes := nullif(trim(p_notes), '');
  v_paper_no := nullif(trim(coalesce(p_paper_receipt_no, old_legacy.paper_receipt_no)), '');
  v_paper_book := nullif(trim(coalesce(p_paper_book, old_legacy.paper_book)), '');

  v_future_arrears := coalesce(p_future_arrears, old_receipt.future_arrears, 0);
  v_future_interest := coalesce(p_future_interest, old_receipt.future_interest, 0);
  v_future_penalty := coalesce(p_future_penalty, old_receipt.future_penalty, 0);
  v_bp_adjustment := coalesce(p_bp_adjustment, old_receipt.bp_adjustment, old_legacy.bp_adjustment, 0);
  v_agent_commission_adjustment := coalesce(p_agent_commission_adjustment, old_receipt.agent_commission_adjustment, old_legacy.agent_commission_adjustment, 0);

  if v_receipt_date > current_date then
    raise exception 'Receipt date cannot be in the future';
  end if;
  if v_future_arrears < 0 or v_future_interest < 0 or v_future_penalty < 0
      or v_bp_adjustment < 0 or v_agent_commission_adjustment < 0 then
    raise exception 'Receipt adjustments cannot be negative';
  end if;

  correction_note := concat_ws(E'\n', v_notes,
    format('Edited from receipt #%s. Reason: %s', old_receipt.receipt_no, trim(p_reason)));

  update public.receipts
  set status = 'CANCELLED',
      cancelled_reason = 'Edited: ' || trim(p_reason)
  where id = old_receipt.id;

  replacement_id := public.record_payment(
    old_receipt.membership_id,
    v_month_label,
    p_new_amount,
    v_mode,
    v_bank,
    v_ref_no,
    v_ref_date,
    v_received_by,
    correction_note,
    v_receipt_date,
    v_future_arrears,
    v_future_interest,
    v_future_penalty,
    v_bp_adjustment,
    v_agent_commission_adjustment,
    coalesce(p_future_adjustment, old_receipt.future_adjustment, 0),
    coalesce(p_others_adjustment, old_receipt.others_adjustment, 0),
    coalesce(p_others_description, old_receipt.others_description)
  );

  if has_legacy or v_paper_no is not null or v_paper_book is not null then
    insert into public.legacy_receipt_sources(
      receipt_id, paper_receipt_no, paper_book, source_file,
      future_arrears, future_interest, future_penalty, bp_adjustment, agent_commission_adjustment
    ) values (
      replacement_id,
      v_paper_no,
      v_paper_book,
      old_legacy.source_file,
      v_future_arrears,
      v_future_interest,
      v_future_penalty,
      v_bp_adjustment,
      v_agent_commission_adjustment
    );
  end if;

  return replacement_id;
end
$$;

revoke all on function public.correct_receipt(uuid,bigint,text,text,date,text,text,text,date,text,text,text,text,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) from public, anon;
grant execute on function public.correct_receipt(uuid,bigint,text,text,date,text,text,text,date,text,text,text,text,bigint,bigint,bigint,bigint,bigint,bigint,bigint,text) to authenticated;

-- ============ Payout with the instalment paid from the prize ============

create function public.record_payout(
  p_auction_id uuid,
  p_instalment bigint default 0,
  p_already_adjusted bigint default 0,
  p_gst bigint default 0,
  p_other bigint default 0,
  p_deduction_notes text default null,
  p_mode text default 'Bank Transfer',
  p_payout_date date default null,
  p_bank text default null,
  p_ref_no text default null,
  p_notes text default null
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_auction public.auctions%rowtype;
  v_group public.chit_groups%rowtype;
  v_prior bigint;
  v_payout_id uuid;
  v_receipt_id uuid;
begin
  if auth.uid() is null or not public.is_manager() then
    raise exception 'Only an owner or manager can record a payout';
  end if;
  if least(coalesce(p_instalment, 0), coalesce(p_gst, 0), coalesce(p_other, 0)) < 0 then
    raise exception 'Payout deductions cannot be negative';
  end if;
  select * into v_auction from public.auctions where id = p_auction_id for update;
  if not found or v_auction.winner_membership is null then
    raise exception 'This auction has no winner to pay';
  end if;
  select * into strict v_group from public.chit_groups where id = v_auction.group_id;

  -- BP adjustments entered earlier on Record Payment must come out of this payout.
  select coalesce(sum(r.bp_adjustment), 0) into v_prior
  from public.receipts r
  where r.membership_id = v_auction.winner_membership and r.status = 'ACTIVE'
    and r.adjustments_applied and r.bp_adjustment > 0
    and not exists (select 1 from public.payout_receipts pr join public.payouts p on p.id = pr.payout_id
      where pr.receipt_id = r.id and p.status = 'ACTIVE');
  if v_prior <> coalesce(p_already_adjusted, 0) then
    raise exception 'The BP adjustments for this member have changed; close this payout, open it again and check the amounts';
  end if;

  insert into public.payouts(
    auction_id, membership_id, group_id, gross_amount, bid_discount, commission,
    other_deductions, instalment_deduction, gst_amount,
    deduction_notes, mode, payout_date, bank, ref_no, notes
  ) values (
    v_auction.id, v_auction.winner_membership, v_auction.group_id, v_group.chit_value, v_auction.discount_bid,
    case when coalesce(v_group.rule_config->>'commission_from', 'discount') = 'payout' then v_auction.commission else 0 end,
    coalesce(p_instalment, 0) + v_prior + coalesce(p_gst, 0) + coalesce(p_other, 0),
    coalesce(p_instalment, 0) + v_prior, coalesce(p_gst, 0),
    nullif(trim(p_deduction_notes), ''), p_mode, coalesce(p_payout_date, current_date),
    nullif(trim(p_bank), ''), nullif(trim(p_ref_no), ''), nullif(trim(p_notes), '')
  ) returning id into v_payout_id;

  insert into public.payout_receipts(payout_id, receipt_id, created_for_payout)
  select v_payout_id, r.id, false
  from public.receipts r
  where r.membership_id = v_auction.winner_membership and r.status = 'ACTIVE'
    and r.adjustments_applied and r.bp_adjustment > 0
    and not exists (select 1 from public.payout_receipts pr join public.payouts p on p.id = pr.payout_id
      where pr.receipt_id = r.id and p.status = 'ACTIVE');

  if coalesce(p_instalment, 0) > 0 then
    v_receipt_id := public.record_payment(
      p_membership_id => v_auction.winner_membership,
      p_month_label => v_auction.month_label,
      p_amount => p_instalment,
      p_mode => 'Bid Prize',
      p_notes => 'Paid from the bid prize',
      p_receipt_date => coalesce(p_payout_date, current_date),
      p_bp_adjustment => p_instalment);
    if exists (select 1 from public.receipts r where r.id = v_receipt_id and r.cur + r.arrears <> p_instalment) then
      raise exception 'The instalment deduction is more than this member owes';
    end if;
  end if;
  return v_payout_id;
end
$$;
revoke all on function public.record_payout(uuid,bigint,bigint,bigint,bigint,text,text,date,text,text,text) from public, anon;
grant execute on function public.record_payout(uuid,bigint,bigint,bigint,bigint,text,text,date,text,text,text) to authenticated;

-- A receipt deducted by an active payout is undone by cancelling that payout.
create function public.guard_payout_receipt_cancel()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_voucher bigint;
begin
  select p.voucher_no into v_voucher
  from public.payout_receipts pr join public.payouts p on p.id = pr.payout_id
  where pr.receipt_id = new.id and p.status = 'ACTIVE' and p.instalment_deduction > 0
  limit 1;
  if found then
    raise exception 'This receipt was deducted in payout voucher %. Cancel that payout voucher instead', v_voucher;
  end if;
  return new;
end
$$;
create trigger guard_payout_receipt_cancel
  before update of status on public.receipts
  for each row when (old.status = 'ACTIVE' and new.status = 'CANCELLED')
  execute function public.guard_payout_receipt_cancel();

create function public.cancel_payout_receipts()
returns trigger
language plpgsql security definer set search_path = ''
as $$
begin
  update public.receipts r
  set status = 'CANCELLED',
      cancelled_reason = format('Payout voucher %s cancelled: %s', new.voucher_no, new.cancelled_reason)
  where r.status = 'ACTIVE' and r.id in (
    select pr.receipt_id from public.payout_receipts pr
    where pr.payout_id = new.id and pr.created_for_payout);
  return new;
end
$$;
create trigger payouts_cancel_receipts
  after update of status on public.payouts
  for each row when (old.status = 'ACTIVE' and new.status = 'CANCELLED')
  execute function public.cancel_payout_receipts();

revoke all on function public.reverse_membership_installment_credits_internal(uuid, uuid, text) from public, anon, authenticated;
revoke all on function public.apply_membership_installment_credits_internal(uuid) from public, anon, authenticated;

-- ============ Dashboard collections count cash only ============

do $$
declare
  v_old text := pg_get_functiondef('public.dashboard_summary(text)'::regprocedure);
  v_new text;
begin
  v_new := replace(v_old, 'sum(total)', 'sum(cash_total)');
  v_new := replace(v_new, 'from r where receipt_date=current_date group by mode',
    'from r where receipt_date=current_date and cash_total>0 group by mode');
  v_new := replace(v_new, '=mon.m group by mode', '=mon.m and cash_total>0 group by mode');
  if v_new = v_old then raise exception 'Could not find the collection totals in dashboard_summary'; end if;
  execute v_new;
end
$$;

-- ============ Use the advance credit already on tickets ============

do $$
declare v_membership_id uuid;
begin
  for v_membership_id in
    select distinct r.membership_id
    from public.receipts r join public.payment_allocations a on a.receipt_id = r.id
    where r.status = 'ACTIVE' and a.allocation_type = 'ADVANCE'
    order by 1
  loop
    perform public.apply_membership_installment_credits_internal(v_membership_id);
  end loop;
end
$$;

notify pgrst, 'reload schema';

-- Result: old advance credit that has just reduced a later month. Check this list.
select g.series "Group", m.ticket_no "Ticket", c.name "Member", r.receipt_no "Advance from receipt",
  i.month_label "Month reduced", a.amount / 100.0 "Amount (Rs)"
from public.installment_credit_applications a
join public.receipts r on r.id = a.source_receipt_id
join public.installments i on i.id = a.target_installment_id
join public.memberships m on m.id = i.membership_id
join public.customers c on c.id = m.customer_id
join public.chit_groups g on g.id = i.group_id
order by g.series, m.ticket_no, i.month_label;
