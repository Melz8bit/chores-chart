-- Turning the holiday on or off now also fixes up points already earned
-- earlier on the same points day, not just chores done afterwards:
--   - Holiday on:  chores already done today at the school-day rate are
--                  topped up to their full points.
--   - Holiday off: chores done today at the full rate go back down to the
--                  school-day rate.
-- Pending approval requests (0036) from today get the new value too, so
-- approving them later awards the right amount.
--
-- Each adjusted completion gets its own 'earned' point_transactions row
-- (positive or negative, linked to the completion), and its points_awarded
-- is changed by the same amount. That keeps uncomplete_chore (refunds
-- points_awarded, deletes the linked transactions) and the dashboard/report
-- sums consistent.
--
-- A balance can't go negative (family_members check), so if a kid already
-- spent the points, the decrease is capped at what's left of their balance.
--
-- Which points day a completion belongs to: the time the kid asked, for
-- approval-requested chores (that's when their rate was fixed), otherwise
-- when it was completed.
--
-- Same signature as 0019, so CREATE OR REPLACE keeps the 0020 grants.
create or replace function public.set_holiday(p_on boolean, p_pin text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_family_id uuid := public.current_family_id();
  v_pin text;
  v_rate_date date;
  v_divisor int;
  v_row record;
  v_target int;
  v_delta int;
  v_balance int;
begin
  -- Row lock so two toggles can't adjust the same completions twice.
  select settings_pin into v_pin from public.families where id = v_family_id for update;
  if not found then
    raise exception 'Family not found or not accessible';
  end if;
  if v_pin is not null and v_pin is distinct from p_pin then
    raise exception 'Incorrect PIN';
  end if;

  select pd.rate_date into v_rate_date
  from public.family_points_day(v_family_id, now()) pd;

  update public.families
  set holiday_date = case when p_on then v_rate_date else null end
  where id = v_family_id;

  -- The rate that applies today now that the holiday is (un)set.
  select pd.divisor into v_divisor
  from public.family_points_day(v_family_id, now()) pd;

  for v_row in
    select cc.id, cc.chore_id, cc.family_member_id, cc.points_awarded, c.points, c.school_points
    from public.chore_completions cc
    join public.chores c on c.id = cc.chore_id
    left join public.chore_approval_requests r on r.chore_completion_id = cc.id
    cross join lateral public.family_points_day(v_family_id, coalesce(r.requested_at, cc.completed_at)) pd
    where cc.family_id = v_family_id
      -- Cheap pre-filter: a points day never spans more than ~2 calendar days.
      and cc.completed_at >= now() - interval '2 days'
      and pd.rate_date = v_rate_date
    order by cc.completed_at
  loop
    v_target := case
      when v_divisor = 1 then v_row.points
      else coalesce(v_row.school_points, ceil(v_row.points::numeric / v_divisor)::int)
    end;
    v_delta := v_target - v_row.points_awarded;

    -- Only move in the direction of the toggle (up when turning on, down
    -- when turning off). Anything else means the chore's points were edited
    -- after it was done; leave that completion alone.
    if (p_on and v_delta <= 0) or (not p_on and v_delta >= 0) then
      continue;
    end if;

    -- Same lock as complete_chore / uncomplete_chore.
    perform pg_advisory_xact_lock(
      hashtextextended(v_row.chore_id::text || ':' || v_row.family_member_id::text, 0));

    select fm.points_balance into v_balance
    from public.family_members fm where fm.id = v_row.family_member_id
    for update;

    if v_delta < 0 then
      v_delta := greatest(v_delta, -v_balance);
      if v_delta = 0 then
        continue;
      end if;
    end if;

    update public.family_members
    set points_balance = points_balance + v_delta
    where id = v_row.family_member_id;

    update public.chore_completions
    set points_awarded = points_awarded + v_delta
    where id = v_row.id;

    insert into public.point_transactions
      (family_id, family_member_id, type, amount, related_chore_completion_id, note)
    values
      (v_family_id, v_row.family_member_id, 'earned', v_delta, v_row.id,
       case when p_on then 'Holiday: topped up to full points' else 'Holiday off: back to school-day points' end);
  end loop;

  -- Pending approval requests from today: re-price them at today's rate.
  update public.chore_approval_requests r
  set points = case
    when v_divisor = 1 then c.points
    else coalesce(c.school_points, ceil(c.points::numeric / v_divisor)::int)
  end
  from public.chores c
  where c.id = r.chore_id
    and r.family_id = v_family_id
    and r.status = 'pending'
    and r.requested_at >= now() - interval '2 days'
    and (select pd.rate_date from public.family_points_day(v_family_id, r.requested_at) pd) = v_rate_date;
end;
$$;
