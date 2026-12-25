-- Fix "canceling statement due to statement timeout" on Record Payment, Dues,
-- Members and Reports. Run after 028. No financial rows are changed, and every
-- view keeps the same columns and returns the same amounts.
--
-- Migration 028 looked up installment credit with functions that ran several
-- times for every installment. The credit totals are now read once per query
-- and joined. Role checks are also evaluated once per query, not once per row.

create index if not exists receipts_membership_idx on public.receipts(membership_id);

-- ============ Credit totals, all installments at once ============

-- Same access rule as installment_credit_applied(): managers see every ticket,
-- collectors only their assigned tickets. Installments without credit are absent.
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

revoke all on function public.visible_installment_credits() from public, anon;
grant execute on function public.visible_installment_credits() to authenticated;

-- ============ Row level security: same rules, checked once per query ============

alter policy read_memberships on public.memberships
  using ((select public.is_manager()) or assigned_agent = (select auth.uid()));

alter policy read_installments on public.installments
  using ((select public.is_manager()) or exists (
    select 1 from public.memberships m
    where m.id = installments.membership_id and m.assigned_agent = (select auth.uid())
  ));

alter policy member_interest_charges_read on public.member_interest_charges
  using ((select public.is_manager()) or exists (
    select 1 from public.memberships m
    where m.id = member_interest_charges.membership_id
      and m.assigned_agent = (select auth.uid())
  ));

alter policy member_interest_reversals_read on public.member_interest_charge_reversals
  using ((select public.is_manager()) or exists (
    select 1
    from public.member_interest_charges c
    join public.memberships m on m.id = c.membership_id
    where c.id = member_interest_charge_reversals.charge_id
      and m.assigned_agent = (select auth.uid())
  ));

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
left join public.visible_installment_credits() vc on vc.installment_id = i.id
cross join lateral (
  select coalesce(vc.applied, 0)::bigint applied, coalesce(vc.applied_from, 0)::bigint applied_from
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
  coalesce(sum(s.credit_applied) filter (where s.month_label = g.current_month), 0)::bigint current_credit_applied
from public.memberships m
join public.customers c on c.id = m.customer_id
join public.chit_groups g on g.id = m.group_id
left join public.installment_status s on s.membership_id = m.id
where (select public.is_manager()) or m.assigned_agent = (select auth.uid())
group by m.id, c.id, g.id;

notify pgrst, 'reload schema';
