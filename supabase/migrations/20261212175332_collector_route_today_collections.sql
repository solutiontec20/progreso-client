-- ============================================================
-- PROGRESO - COLLECTOR ROUTE: TODAY'S COLLECTIONS AND GOAL
--
-- Problem (PROD, 2026-12-12): a collector's route showed "Cobrado
-- S/ 133" while his cash closure, the admin dashboard and his 12 posted
-- payments of the day added up to S/ 371. `collector_list_portfolio` only
-- summed the payments of loans that were still active, so a payment that
-- finished a loan (S/ 90) or that came before its renewal (S/ 148) left
-- the route as soon as the loan closed. The same rule made the day's goal
-- ("Esperado") drop during the day: the installment due today of a loan
-- that was finished or renewed disappeared from the route.
--
-- Fix: the same function, signature, checks, caller scope and SECURITY
-- DEFINER as 20261211030635_collector_portfolio_performance.sql. Only the
-- three figures of the requested day change:
--   * today_collected_amount: every posted payment of that day registered
--     for the caller (`payments.collector_id`, the column the cash ledger
--     and `admin_dashboard_collector_performance` use) on any loan of the
--     customer, whatever the status of that loan now.
--   * today_scheduled_amount: the installments due that day of the
--     customer's active loan and of every loan the caller collected that
--     day, so a loan finished or renewed with a payment of the day stays in
--     the day's route. A loan renewed without a payment that day stays out:
--     its installment was refinanced, not collected.
--   * today_outstanding_amount: only an active loan still owes. A finished
--     loan owes nothing and a renewed loan's balance moved to the new loan.
-- Loan, balance, installment amount and overdue days keep describing the
-- customer's active loan only.
-- ============================================================

create or replace function public.collector_list_portfolio(
  p_business_date date default ((now() at time zone 'America/Lima')::date)
)
returns table (
  customer_id uuid,
  document_number text,
  full_name text,
  phone text,
  address text,
  notes text,
  loan_id uuid,
  principal_amount numeric(12,2),
  interest_rate_percent numeric(7,4),
  total_amount numeric(12,2),
  installment_count smallint,
  frequency public.loan_frequency,
  started_on date,
  first_due_on date,
  loan_status public.loan_status,
  remaining_balance numeric(12,2),
  installment_amount numeric(12,2),
  today_scheduled_amount numeric(12,2),
  today_outstanding_amount numeric(12,2),
  today_collected_amount numeric(12,2),
  overdue_days integer
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_actor uuid := auth.uid();
  v_today date := (now() at time zone 'America/Lima')::date;
begin
  if v_actor is null then
    raise exception 'Authentication required' using errcode = '42501';
  end if;

  if p_business_date is null then
    raise exception 'Business date is required' using errcode = '22023';
  end if;

  if (select private.current_app_role()) is distinct from 'collector'::public.app_role then
    raise exception 'Only active collectors may list a portfolio'
      using errcode = '42501';
  end if;

  return query
  with portfolio_customers as (
    select c.id
    from public.customers c
    where c.collector_id = v_actor
      and c.active = true
  ),
  portfolio_loans as (
    select l.id
    from public.loans l
    join portfolio_customers pc on pc.id = l.customer_id
    where l.status = 'active'::public.loan_status
  ),
  day_collections as (
    select
      p.loan_id,
      sum(p.amount)::numeric(12,2) as collected_amount
    from public.payments p
    where p.collector_id = v_actor
      and p.business_date = p_business_date
      and p.status = 'posted'::public.payment_status
    group by p.loan_id
  ),
  route_loans as (
    select l.id, l.customer_id, l.status
    from public.loans l
    join portfolio_customers pc on pc.id = l.customer_id
    where l.status = 'active'::public.loan_status
      or l.id in (select dc.loan_id from day_collections dc)
  ),
  posted_payments as (
    select
      p.loan_id,
      coalesce(sum(p.amount), 0)::numeric(12,2) as paid_total
    from public.payments p
    join portfolio_loans pl on pl.id = p.loan_id
    where p.status = 'posted'::public.payment_status
    group by p.loan_id
  ),
  current_installments as (
    select i.id, i.loan_id, i.installment_number, i.due_date, i.scheduled_amount
    from public.installments i
    join route_loans rl on rl.id = i.loan_id
    where i.superseded_at is null
  ),
  allocation_totals as (
    select
      pa.installment_id,
      coalesce(
        sum(pa.amount) filter (where p.status = 'posted'::public.payment_status),
        0
      )::numeric(12,2) as paid_amount
    from public.payment_allocations pa
    join current_installments ci on ci.id = pa.installment_id
    join public.payments p on p.id = pa.payment_id
    where pa.superseded_at is null
    group by pa.installment_id
  ),
  balances as (
    select
      ci.loan_id,
      ci.installment_number,
      ci.due_date,
      ci.scheduled_amount,
      greatest(ci.scheduled_amount - coalesce(a.paid_amount, 0), 0)::numeric(12,2)
        as outstanding_amount
    from current_installments ci
    left join allocation_totals a on a.installment_id = ci.id
  ),
  schedule as (
    select
      b.loan_id,
      coalesce(min(b.scheduled_amount) filter (where b.installment_number = 1), 0)::numeric(12,2)
        as installment_amount,
      coalesce(sum(b.scheduled_amount) filter (where b.due_date = p_business_date), 0)::numeric(12,2)
        as scheduled_today,
      coalesce(sum(b.outstanding_amount) filter (where b.due_date = p_business_date), 0)::numeric(12,2)
        as outstanding_today,
      coalesce(
        max(
          case
            when b.outstanding_amount > 0 and b.due_date < v_today then v_today - b.due_date
            else 0
          end
        ),
        0
      )::integer as max_overdue_days
    from balances b
    group by b.loan_id
  ),
  route_today as (
    select
      rl.customer_id,
      coalesce(sum(s.scheduled_today), 0)::numeric(12,2) as scheduled_today,
      coalesce(
        sum(s.outstanding_today) filter (where rl.status = 'active'::public.loan_status),
        0
      )::numeric(12,2) as outstanding_today,
      coalesce(sum(dc.collected_amount), 0)::numeric(12,2) as collected_today
    from route_loans rl
    left join schedule s on s.loan_id = rl.id
    left join day_collections dc on dc.loan_id = rl.id
    group by rl.customer_id
  )
  select
    c.id,
    c.document_number,
    c.full_name,
    c.phone,
    c.address,
    c.notes,
    l.id,
    l.principal_amount,
    l.interest_rate_percent,
    l.total_amount,
    l.installment_count,
    l.frequency,
    l.started_on,
    l.first_due_on,
    l.status,
    case
      when l.id is null then 0
      else greatest(l.total_amount - coalesce(pp.paid_total, 0), 0)
    end::numeric(12,2),
    coalesce(s.installment_amount, 0)::numeric(12,2),
    coalesce(rt.scheduled_today, 0)::numeric(12,2),
    coalesce(rt.outstanding_today, 0)::numeric(12,2),
    coalesce(rt.collected_today, 0)::numeric(12,2),
    coalesce(s.max_overdue_days, 0)::integer
  from public.customers c
  left join public.loans l
    on l.customer_id = c.id
    and l.status = 'active'::public.loan_status
  left join posted_payments pp on pp.loan_id = l.id
  left join schedule s on s.loan_id = l.id
  left join route_today rt on rt.customer_id = c.id
  where c.active = true
    and c.collector_id = v_actor
  order by
    coalesce(s.max_overdue_days, 0) desc,
    c.full_name,
    c.id;
end;
$$;

revoke execute
on function public.collector_list_portfolio(date)
from public, anon;

grant execute
on function public.collector_list_portfolio(date)
to authenticated;
