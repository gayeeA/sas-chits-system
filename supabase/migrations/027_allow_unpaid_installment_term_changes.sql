-- Permit corrections to installment terms while preserving any installment
-- with recorded payment or allocation history.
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
        is distinct from (old.gross, old.dividend, old.net, old.rule_config, old.due_date)
        and (old.paid > 0 or exists (
          select 1
          from public.payment_allocations a
          where a.installment_id = old.id
        )) then
      raise exception 'Installment terms cannot change after payment history exists';
    end if;
  end if;

  if tg_table_name = 'payment_allocations' then
    raise exception 'Payment allocations are immutable';
  end if;

  return new;
end
$$;
