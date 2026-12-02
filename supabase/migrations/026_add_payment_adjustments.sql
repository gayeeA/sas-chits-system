-- Add receipt adjustment audit fields (stored in paise as bigint, without altering receipt total or ledger balances),
-- update record_payment / record_payment_idempotent / record_legacy_payment,
-- and add full receipt editing via correct_receipt.

alter table public.receipts
  add column if not exists future_arrears bigint not null default 0 check (future_arrears >= 0),
  add column if not exists future_interest bigint not null default 0 check (future_interest >= 0),
  add column if not exists future_penalty bigint not null default 0 check (future_penalty >= 0),
  add column if not exists bp_adjustment bigint not null default 0 check (bp_adjustment >= 0),
  add column if not exists agent_commission_adjustment bigint not null default 0 check (agent_commission_adjustment >= 0);

alter table public.legacy_receipt_sources
  add column if not exists future_arrears bigint not null default 0 check (future_arrears >= 0),
  add column if not exists future_interest bigint not null default 0 check (future_interest >= 0),
  add column if not exists future_penalty bigint not null default 0 check (future_penalty >= 0);

-- Backfill adjustment columns onto receipts from any existing legacy_receipt_sources rows
-- and normalize any previously created numeric/nullable adjustment columns to bigint not null default 0.
-- receipts_guard blocks arbitrary updates, so temporarily disable it only for this migration backfill.
alter table public.receipts disable trigger receipts_guard;

do $$
declare
  col text;
begin
  foreach col in array array['future_arrears','future_interest','future_penalty','bp_adjustment','agent_commission_adjustment'] loop
    execute format('update public.receipts set %1$I = 0 where %1$I is null', col);
    if exists (
      select 1 from information_schema.columns
      where table_schema = 'public' and table_name = 'receipts' and column_name = col and data_type <> 'bigint'
    ) then
      execute format('alter table public.receipts alter column %1$I type bigint using round(%1$I)::bigint', col);
    end if;
    execute format('alter table public.receipts alter column %1$I set default 0, alter column %1$I set not null', col);
  end loop;
end
$$;

update public.receipts r
set bp_adjustment = greatest(r.bp_adjustment, coalesce(s.bp_adjustment, 0)),
    agent_commission_adjustment = greatest(r.agent_commission_adjustment, coalesce(s.agent_commission_adjustment, 0))
from public.legacy_receipt_sources s
where s.receipt_id = r.id
  and (coalesce(s.bp_adjustment, 0) > 0 or coalesce(s.agent_commission_adjustment, 0) > 0);

alter table public.receipts enable trigger receipts_guard;

-- Allow a cancelled paper receipt to be corrected with a replacement that keeps the same paper receipt number,
-- while still blocking duplicate paper receipt numbers across ACTIVE receipts.
drop index if exists public.legacy_receipt_source_number_unique;

create or replace function public.guard_legacy_receipt_source_unique()
returns trigger
language plpgsql security definer set search_path = ''
as $$
declare
  v_status text;
begin
  if new.paper_receipt_no is null then
    return new;
  end if;
  select status into v_status from public.receipts where id = new.receipt_id;
  if coalesce(v_status, 'ACTIVE') <> 'ACTIVE' then
    return new;
  end if;
  if exists (
    select 1
    from public.legacy_receipt_sources s
    join public.receipts r on r.id = s.receipt_id
    where s.receipt_id <> new.receipt_id
      and r.status = 'ACTIVE'
      and s.paper_receipt_no is not null
      and trim(s.paper_receipt_no) = trim(new.paper_receipt_no)
      and coalesce(nullif(trim(s.paper_book), ''), '') = coalesce(nullif(trim(new.paper_book), ''), '')
  ) then
    raise exception 'This paper receipt number is already recorded for this receipt book';
  end if;
  return new;
end
$$;

drop trigger if exists legacy_receipt_sources_unique_active on public.legacy_receipt_sources;
create trigger legacy_receipt_sources_unique_active
before insert or update on public.legacy_receipt_sources
for each row execute function public.guard_legacy_receipt_source_unique();

-- Replace record_payment to accept and persist the 5 adjustment audit fields.
drop function if exists public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date);
drop function if exists public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint);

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
  p_agent_commission_adjustment bigint default 0
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_receipt public.receipts%rowtype;
  v_installment public.installments%rowtype;
  g public.chit_groups%rowtype;
  remaining_amount bigint := p_amount;
  alloc_amount bigint;
  alloc_type text;
  v_cur bigint := 0;
  v_arr bigint := 0;
  v_advance bigint := 0;
  v_pen bigint := 0;
  v_div_allowed bigint := 0;
  v_outstanding_before bigint := 0;
  current_alloc_remaining bigint;
  arrears_alloc_remaining bigint;
  v_future_arrears bigint := coalesce(p_future_arrears, 0);
  v_future_interest bigint := coalesce(p_future_interest, 0);
  v_future_penalty bigint := coalesce(p_future_penalty, 0);
  v_bp_adjustment bigint := coalesce(p_bp_adjustment, 0);
  v_agent_commission_adjustment bigint := coalesce(p_agent_commission_adjustment, 0);
begin
  if auth.uid() is null then raise exception 'Sign in is required'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Payment amount must be positive'; end if;
  if p_mode is null or p_mode not in ('Cash', 'Cheque', 'UPI', 'Bank Transfer') then raise exception 'Unsupported payment mode'; end if;
  if p_month_label is null then raise exception 'Payment month is required'; end if;
  if p_receipt_date is not null and p_receipt_date > current_date then raise exception 'Payment date cannot be in the future'; end if;
  if v_future_arrears < 0 or v_future_interest < 0 or v_future_penalty < 0
      or v_bp_adjustment < 0 or v_agent_commission_adjustment < 0 then
    raise exception 'Receipt adjustments cannot be negative';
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

  -- Apply cash oldest-due-first, using each instalment's stored net amount.
  for v_installment in
    select i.* from public.installments i where i.membership_id = p_membership_id
    order by i.due_date, i.month_label, i.id for update
  loop
    exit when remaining_amount = 0;
    if v_installment.due_date <= current_date and v_installment.month_label <> p_month_label then
      alloc_type := 'ARREARS';
    elsif v_installment.month_label = p_month_label then
      alloc_type := 'CURRENT';
    else
      continue;
    end if;
    alloc_amount := least(remaining_amount, greatest(v_installment.net - v_installment.paid, 0));
    if alloc_amount > 0 then
      remaining_amount := remaining_amount - alloc_amount;
      if alloc_type = 'ARREARS' then v_arr := v_arr + alloc_amount;
      else v_cur := v_cur + alloc_amount; end if;
    end if;
  end loop;

  if remaining_amount > 0 then
    select greatest(coalesce(sum(case
      when coalesce(i.rule_config->>'penalty_mode', 'none') = 'per_day' and i.net > i.paid
        then greatest(current_date - i.due_date - coalesce((i.rule_config->>'grace_days')::int, 0), 0)
          * coalesce((i.rule_config->>'penalty_value')::bigint, 0)
      when coalesce(i.rule_config->>'penalty_mode', 'none') = 'percent'
        and i.due_date + coalesce((i.rule_config->>'grace_days')::int, 0) < current_date
        then round(greatest(i.net - i.paid, 0) * coalesce((i.rule_config->>'penalty_value')::numeric, 0) / 100)::bigint
      else 0 end), 0) - coalesce((
        select sum(a.amount) from public.payment_allocations a
        join public.receipts r on r.id = a.receipt_id
        where r.membership_id = p_membership_id and r.status = 'ACTIVE'
          and a.allocation_type = 'PENALTY'
      ), 0), 0)
    into v_pen from public.installments i
    where i.membership_id = p_membership_id and i.due_date < current_date;
    v_pen := least(v_pen, remaining_amount);
    remaining_amount := remaining_amount - v_pen;
  end if;
  v_advance := remaining_amount;

  select coalesce(sum(i.dividend) filter (where i.month_label = p_month_label), 0),
    coalesce(sum(greatest(i.net - i.paid, 0)) filter (where i.due_date <= current_date or i.month_label = p_month_label), 0)
  into v_div_allowed, v_outstanding_before
  from public.installments i where i.membership_id = p_membership_id;

  insert into public.receipts(
    membership_id, month_label, cur, arrears, future, penalty, others,
    dividend_allowed, dividend_forfeited, mode, bank, ref_no, ref_date, received_by,
    notes, receipt_date, balance_after,
    future_arrears, future_interest, future_penalty, bp_adjustment, agent_commission_adjustment
  ) values (
    p_membership_id, p_month_label, v_cur, v_arr, v_advance, v_pen, 0,
    v_div_allowed, 0, p_mode, p_bank, p_ref_no, p_ref_date, p_received_by,
    nullif(trim(p_notes), ''), coalesce(p_receipt_date, current_date),
    greatest(v_outstanding_before - v_arr - v_cur, 0),
    v_future_arrears, v_future_interest, v_future_penalty, v_bp_adjustment, v_agent_commission_adjustment
  ) returning * into v_receipt;

  arrears_alloc_remaining := v_arr;
  current_alloc_remaining := v_cur;
  for v_installment in
    select i.* from public.installments i where i.membership_id = p_membership_id
    order by i.due_date, i.month_label, i.id for update
  loop
    if v_installment.due_date <= current_date and v_installment.month_label <> p_month_label then
      alloc_type := 'ARREARS';
      alloc_amount := least(arrears_alloc_remaining, greatest(v_installment.net - v_installment.paid, 0));
      arrears_alloc_remaining := arrears_alloc_remaining - alloc_amount;
    elsif v_installment.month_label = p_month_label then
      alloc_type := 'CURRENT';
      alloc_amount := least(current_alloc_remaining, greatest(v_installment.net - v_installment.paid, 0));
      current_alloc_remaining := current_alloc_remaining - alloc_amount;
    else
      continue;
    end if;
    if alloc_amount > 0 then
      insert into public.payment_allocations(receipt_id, installment_id, amount, allocation_type)
      values (v_receipt.id, v_installment.id, alloc_amount, alloc_type);
      update public.installments i set paid = i.paid + alloc_amount,
        status = case when i.paid + alloc_amount >= i.net then 'PAID'
          when i.paid + alloc_amount > 0 then 'PARTIAL'
          else 'OPEN' end
      where i.id = v_installment.id;
    end if;
  end loop;
  if v_pen > 0 then
    insert into public.payment_allocations(receipt_id, installment_id, amount, allocation_type)
    values (v_receipt.id, null, v_pen, 'PENALTY');
  end if;
  if v_advance > 0 then
    insert into public.payment_allocations(receipt_id, installment_id, amount, allocation_type)
    values (v_receipt.id, null, v_advance, 'ADVANCE');
  end if;
  return v_receipt.id;
end
$$;

revoke all on function public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint) from public, anon;
grant execute on function public.record_payment(uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint) to authenticated;

-- Update idempotent mobile payment wrapper to accept optional adjustment fields.
drop function if exists public.record_payment_idempotent(uuid,uuid,text,bigint,text,text,text,date,text,text,date);
drop function if exists public.record_payment_idempotent(uuid,uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint);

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
  p_agent_commission_adjustment bigint default 0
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
    p_future_arrears, p_future_interest, p_future_penalty, p_bp_adjustment, p_agent_commission_adjustment
  );
  insert into public.payment_requests(request_id, submitted_by, receipt_id)
  values(p_request_id, v_owner, v_receipt_id);
  return v_receipt_id;
end
$$;

revoke all on function public.record_payment_idempotent(uuid,uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint) from public, anon;
grant execute on function public.record_payment_idempotent(uuid,uuid,text,bigint,text,text,text,date,text,text,date,bigint,bigint,bigint,bigint,bigint) to authenticated;

-- Replace record_legacy_payment to accept all 18 parameters cleanly.
drop function if exists public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text);
drop function if exists public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text,bigint,bigint);
drop function if exists public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text,bigint,bigint,bigint,bigint,bigint);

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
  p_agent_commission_adjustment bigint default 0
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
    v_bp_adjustment, v_agent_commission_adjustment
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

revoke all on function public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text,bigint,bigint,bigint,bigint,bigint) from public, anon;
grant execute on function public.record_legacy_payment(uuid,text,bigint,date,text,text,text,date,text,text,text,text,text,bigint,bigint,bigint,bigint,bigint) to authenticated;

-- Full receipt editor RPC: cancels the active receipt (reversing allocations) and creates a corrected replacement.
create or replace function public.correct_receipt(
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
  p_agent_commission_adjustment bigint default null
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
  v_bank := case when v_mode = 'Cash' then null else nullif(trim(p_bank), '') end;
  v_ref_no := case when v_mode = 'Cash' then null else nullif(trim(p_ref_no), '') end;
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
    v_agent_commission_adjustment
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

revoke all on function public.correct_receipt(uuid,bigint,text,text,date,text,text,text,date,text,text,text,text,bigint,bigint,bigint,bigint,bigint) from public, anon;
grant execute on function public.correct_receipt(uuid,bigint,text,text,date,text,text,text,date,text,text,text,text,bigint,bigint,bigint,bigint,bigint) to authenticated;

-- Keep legacy 3-argument correct_receipt_amount compatible with existing mobile/older callers.
create or replace function public.correct_receipt_amount(
  p_receipt_id uuid,
  p_new_amount bigint,
  p_reason text
) returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  old_receipt public.receipts%rowtype;
begin
  select * into strict old_receipt from public.receipts where id = p_receipt_id;
  if p_new_amount = old_receipt.total then
    raise exception 'The corrected amount is unchanged';
  end if;
  return public.correct_receipt(
    p_receipt_id,
    p_new_amount,
    p_reason,
    old_receipt.month_label,
    old_receipt.receipt_date,
    old_receipt.mode,
    old_receipt.bank,
    old_receipt.ref_no,
    old_receipt.ref_date,
    old_receipt.received_by,
    old_receipt.notes
  );
end
$$;

revoke all on function public.correct_receipt_amount(uuid,bigint,text) from public, anon;
grant execute on function public.correct_receipt_amount(uuid,bigint,text) to authenticated;

notify pgrst, 'reload schema';
