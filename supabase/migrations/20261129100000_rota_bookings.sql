-- Rota Bookings: a third view of the rota (after the Rota grid and Allocation), laid out like
-- Ruby's Excel rota, one column per theatre list. A list can be booked, with its whole team,
-- before anyone knows which theatre it will use.
--
--   rota_days.lists        jsonb array: lists booked for the day that have NO room yet.
--     {id, tags[], laNoAnaesthetist, startTime, detail, colour, cases[]}  (the same fields as a room)
--   rota_days.people[].list  the list a theatre-team person belongs to while they have no room.
--     Giving a list a theatre (in Bookings or Allocation) moves its fields into that room and its
--     people into rooms [n], and the list entry goes. So the team stays together without a theatre
--     number, and there is one place for each list's details at any moment.
--   rota_months            which months are open for staffing (gap alerts) or closed. No row means
--     "not open": lists can be booked but no gaps are flagged. The page counts every month before
--     December 2026 as closed, so nothing changes for days already in use.
--
-- rota_valid_people and rota_save_day_v2 are the live versions (the Security group migration
-- changed the role check to app_can('rota.manage') in place) plus the list fields. A person's
-- "list" key is only stored when it is set, so every existing day is unchanged.

alter table rota_days add column if not exists lists jsonb not null default '[]'::jsonb;

-- ---------------------------------------------------------------------------------------------
-- 1. People: the same checks as before, plus "list"
-- ---------------------------------------------------------------------------------------------
create or replace function rota_valid_people(p jsonb) returns jsonb
language plpgsql volatile set search_path = public as $$
declare
  e jsonb;
  out jsonb := '[]'::jsonb;
  v_role text; v_name text; v_shift text; v_rooms jsonb; v_id text; v_time text; v_list text;
  v_ids text[] := '{}';
  v_leads int := 0;
  rm jsonb;
begin
  if p is null then return '[]'::jsonb; end if;
  if jsonb_typeof(p) <> 'array' then raise exception 'People must be a list'; end if;
  for e in select * from jsonb_array_elements(p) loop
    v_role := e->>'role';
    if v_role not in ('surgeon','anaesthetist','sfa','odp','scrub','recovery','theatre_hca',
                      'ward_nurse','ward_hca','rmo','reception','housekeeping') then
      raise exception 'Unknown rota role: %', coalesce(v_role, '(none)');
    end if;
    v_name := regexp_replace(btrim(coalesce(e->>'name', '')), '\s+', ' ', 'g');
    if v_name = '' then continue; end if;                       -- blank entries are dropped
    if length(v_name) > 120 then raise exception 'Name too long: %', left(v_name, 40); end if;

    v_rooms := '[]'::jsonb;
    if jsonb_typeof(e->'rooms') = 'array' then
      for rm in select * from jsonb_array_elements(e->'rooms') loop
        if jsonb_typeof(rm) <> 'number' or (rm::text)::int not between 1 and 3 then
          raise exception 'Room must be 1, 2 or 3';
        end if;
        if not v_rooms @> jsonb_build_array((rm::text)::int) then v_rooms := v_rooms || jsonb_build_array((rm::text)::int); end if;
      end loop;
    end if;
    -- day cover never sits in a theatre
    if v_role in ('ward_nurse','ward_hca','rmo','reception','housekeeping') then v_rooms := '[]'::jsonb; end if;

    v_shift := nullif(e->>'shift', '');
    if v_role in ('ward_nurse','ward_hca','rmo') then
      v_shift := coalesce(v_shift, 'day');
      if v_shift not in ('day','night') then raise exception 'Shift must be day or night'; end if;
    elsif v_role in ('reception','housekeeping') then
      v_shift := coalesce(v_shift, 'am');
      if v_shift not in ('am','pm') then raise exception 'Shift must be AM or PM'; end if;
    else
      v_shift := null;
    end if;

    v_time := nullif(e->>'time', '');
    if v_time is not null and v_time !~ '^[0-2][0-9]:[0-5][0-9]$' then raise exception 'Start time must be HH:MM'; end if;

    v_id := nullif(btrim(coalesce(e->>'id', '')), '');
    if v_id is null or v_id = any(v_ids) then v_id := gen_random_uuid()::text; end if;
    v_ids := v_ids || v_id;

    if coalesce((e->>'lead')::boolean, false) then
      if v_role <> 'scrub' then raise exception 'Only a scrub can be Lead'; end if;
      v_leads := v_leads + 1;
    end if;

    -- a list only means something for a theatre-team person who has no room yet
    v_list := nullif(btrim(coalesce(e->>'list', '')), '');
    if v_list is not null and length(v_list) > 40 then raise exception 'List id too long'; end if;
    if v_role in ('ward_nurse','ward_hca','rmo','reception','housekeeping') or jsonb_array_length(v_rooms) > 0 then
      v_list := null;
    end if;

    out := out || (jsonb_build_object('id', v_id, 'role', v_role, 'name', v_name, 'rooms', v_rooms,
      'shift', v_shift, 'star', coalesce((e->>'star')::boolean, false), 'time', v_time,
      'lead', coalesce((e->>'lead')::boolean, false))
      || case when v_list is not null then jsonb_build_object('list', v_list) else '{}'::jsonb end);
  end loop;
  if v_leads > 1 then raise exception 'Only one Lead scrub per day'; end if;
  return out;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 2. Lists with no room yet
-- ---------------------------------------------------------------------------------------------
create or replace function rota_valid_lists(p jsonb) returns jsonb
language plpgsql immutable set search_path = public as $$
declare
  e jsonb;
  out jsonb := '[]'::jsonb;
  v_id text; v_ids text[] := '{}';
  v_tags jsonb; v_start text; v_cases jsonb;
begin
  if p is null or jsonb_typeof(p) = 'null' then return '[]'::jsonb; end if;
  if jsonb_typeof(p) <> 'array' then raise exception 'Lists must be a list'; end if;
  if jsonb_array_length(p) > 8 then raise exception 'Too many lists on one day (8 at most)'; end if;
  for e in select * from jsonb_array_elements(p) loop
    if jsonb_typeof(e) <> 'object' then raise exception 'Each list must be an object'; end if;
    v_id := nullif(btrim(coalesce(e->>'id', '')), '');
    if v_id is null or length(v_id) > 40 then raise exception 'Each list needs an id'; end if;
    if v_id = any(v_ids) then raise exception 'The same list twice on one day'; end if;
    v_ids := v_ids || v_id;
    select coalesce(jsonb_agg(to_jsonb(t) order by o), '[]'::jsonb) into v_tags from (
      select btrim(x) as t, min(ord) as o
      from jsonb_array_elements_text(case when jsonb_typeof(e->'tags') = 'array' then e->'tags' else '[]'::jsonb end) with ordinality a(x, ord)
      where btrim(x) <> '' group by btrim(x)) s;
    if jsonb_array_length(v_tags) > 10 then raise exception 'Too many tags on one list'; end if;
    v_start := nullif(e->>'startTime', '');
    if v_start is not null and v_start !~ '^[0-2][0-9]:[0-5][0-9]$' then raise exception 'Start time must be HH:MM'; end if;
    -- the same case shape as a room's, never a PAT number (see 20260930220000_rota_remove_pat)
    select coalesce(jsonb_agg(case when jsonb_typeof(c) = 'object' then c - 'pat' else c end order by ord), '[]'::jsonb) into v_cases
      from jsonb_array_elements(case when jsonb_typeof(e->'cases') = 'array' then e->'cases' else '[]'::jsonb end) with ordinality a(c, ord);
    if jsonb_array_length(v_cases) > 20 then raise exception 'Too many cases on one list'; end if;
    out := out || jsonb_build_array(jsonb_build_object(
      'id', v_id, 'tags', v_tags,
      'laNoAnaesthetist', coalesce((e->>'laNoAnaesthetist')::boolean, false),
      'startTime', coalesce(v_start, ''),
      'detail', left(btrim(coalesce(e->>'detail', '')), 300),
      'colour', left(btrim(coalesce(e->>'colour', '')), 20),
      'cases', v_cases));
  end loop;
  return out;
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 3. Saving a day: as before, plus the lists (still one atomic, version-checked save)
-- ---------------------------------------------------------------------------------------------
create or replace function rota_save_day_v2(p_date date, p_expected_updated_at timestamptz, p_day jsonb)
returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_day_id uuid;
  v_current timestamptz;
  v_people jsonb;
  v_lists jsonb;
  v_rooms jsonb := coalesce(p_day->'rooms', '{}'::jsonb);
  v_room jsonb;
  v_running boolean;
  v_count int := 0;
  v_new rota_days%rowtype;
  v_tags text[];
  n int;
begin
  if not app_can('rota.manage') then
    raise exception 'insufficient privilege' using errcode = '42501';
  end if;
  if p_date is null then raise exception 'Date required'; end if;
  v_people := rota_valid_people(p_day->'people');
  v_lists := rota_valid_lists(p_day->'lists');
  if jsonb_typeof(v_rooms) <> 'object' then raise exception 'Rooms must be an object'; end if;
  -- someone whose list is not on the day has no list
  select coalesce(jsonb_agg(case when e ? 'list' and not exists (select 1 from jsonb_array_elements(v_lists) l where l->>'id' = e->>'list')
                                 then e - 'list' else e end order by ord), '[]'::jsonb)
    into v_people from jsonb_array_elements(v_people) with ordinality a(e, ord);

  select id, updated_at into v_day_id, v_current from rota_days where date = p_date for update;
  if v_day_id is not null and (p_expected_updated_at is null or v_current <> p_expected_updated_at) then
    raise exception 'ROTA_CONFLICT' using errcode = 'P0001',
      detail = 'This day was changed by someone else since you started editing.';
  end if;

  -- a room runs if it is switched on, or a surgeon is allocated to it
  for n in 1..3 loop
    v_room := coalesce(v_rooms -> n::text, '{}'::jsonb);
    v_running := coalesce((v_room->>'running')::boolean, false)
      or exists (select 1 from jsonb_array_elements(v_people) e
                 where e->>'role' = 'surgeon' and (e->'rooms') @> jsonb_build_array(n));
    if v_running then v_count := v_count + 1; end if;
  end loop;

  insert into rota_days (date, theatres, people, notes, acks, times, lists)
  values (p_date, v_count, v_people, nullif(p_day->>'notes', ''),
          case when jsonb_typeof(p_day->'acks') = 'object' then p_day->'acks' else '{}'::jsonb end,
          case when jsonb_typeof(p_day->'times') = 'object' then p_day->'times' else '{}'::jsonb end,
          v_lists)
  on conflict (date) do update set
    theatres = excluded.theatres, people = excluded.people, notes = excluded.notes,
    acks = excluded.acks, times = excluded.times, lists = excluded.lists
  returning * into v_new;

  for n in 1..3 loop
    v_room := coalesce(v_rooms -> n::text, '{}'::jsonb);
    v_running := coalesce((v_room->>'running')::boolean, false)
      or exists (select 1 from jsonb_array_elements(v_people) e
                 where e->>'role' = 'surgeon' and (e->'rooms') @> jsonb_build_array(n));
    select coalesce(array_agg(distinct btrim(x)) filter (where btrim(x) <> ''), '{}') into v_tags
      from jsonb_array_elements_text(case when jsonb_typeof(v_room->'tags') = 'array' then v_room->'tags' else '[]'::jsonb end) x;
    insert into rota_theatres (day_id, theatre_number, running, tags, la_no_anaesthetist, type, detail, colour,
                               cases, start_time)
    values (v_new.id, n, v_running, v_tags, coalesce((v_room->>'laNoAnaesthetist')::boolean, false),
            case when 'LA' = any(v_tags) and not ('GA' = any(v_tags)) then 'LA' else 'GA' end,
            nullif(v_room->>'detail', ''), nullif(v_room->>'colour', ''),
            case when jsonb_typeof(v_room->'cases') = 'array' then v_room->'cases' else '[]'::jsonb end,
            case when coalesce(v_room->>'startTime', '') ~ '^[0-2][0-9]:[0-5][0-9]$' then (v_room->>'startTime')::time end)
    on conflict (day_id, theatre_number) do update set
      running = excluded.running, tags = excluded.tags, la_no_anaesthetist = excluded.la_no_anaesthetist,
      type = excluded.type, detail = excluded.detail, colour = excluded.colour,
      cases = excluded.cases, start_time = excluded.start_time;
  end loop;

  return jsonb_build_object('ok', true, 'updated_at', v_new.updated_at, 'people', v_people, 'lists', v_lists, 'theatres', v_count);
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- 4. Months: open for staffing, or closed. No row = not open.
-- ---------------------------------------------------------------------------------------------
create table if not exists rota_months (
  month date primary key check (month = date_trunc('month', month)::date),
  status text not null check (status in ('open', 'closed')),
  changed_by text,
  changed_at timestamptz not null default now()
);
alter table rota_months enable row level security;   -- no policies: reached only through the two functions below
revoke all on rota_months from public, anon, authenticated;

create or replace function rota_months_get() returns jsonb
language plpgsql stable security definer set search_path = public as $$
begin
  if not app_can('rota.view') then
    raise exception 'insufficient privilege' using errcode = '42501';
  end if;
  return coalesce((select jsonb_agg(jsonb_build_object('month', to_char(month, 'YYYY-MM'), 'status', status,
                                                       'by', changed_by, 'at', changed_at) order by month)
                   from rota_months), '[]'::jsonb);
end;
$$;

create or replace function rota_month_set(p_month date, p_status text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  v_month date := date_trunc('month', p_month)::date;
  v_by text;
begin
  if not app_can('rota.manage') then
    raise exception 'insufficient privilege' using errcode = '42501';
  end if;
  if p_month is null then raise exception 'Month required'; end if;
  if p_status is null or p_status not in ('open', 'closed', 'not_open') then
    raise exception 'A month is open, closed or not open';
  end if;
  v_by := coalesce((select display_name from profiles where id = auth.uid()), 'unknown');
  if p_status = 'not_open' then
    delete from rota_months where month = v_month;
  else
    insert into rota_months (month, status, changed_by, changed_at) values (v_month, p_status, v_by, now())
    on conflict (month) do update set status = excluded.status, changed_by = excluded.changed_by, changed_at = excluded.changed_at;
  end if;
  insert into activity_log (activity, by, note)
  values (case p_status when 'open' then 'Rota month opened' when 'closed' then 'Rota month closed' else 'Rota month set to not open' end,
          v_by, to_char(v_month, 'FMMonth YYYY'));
  return rota_months_get();
end;
$$;

-- ---------------------------------------------------------------------------------------------
-- grants
-- ---------------------------------------------------------------------------------------------
revoke execute on function rota_valid_people(jsonb) from public, anon;
revoke execute on function rota_valid_lists(jsonb) from public, anon;
revoke execute on function rota_save_day_v2(date, timestamptz, jsonb) from public, anon;
grant execute on function rota_save_day_v2(date, timestamptz, jsonb) to authenticated;
revoke execute on function rota_months_get() from public, anon;
grant execute on function rota_months_get() to authenticated;
revoke execute on function rota_month_set(date, text) from public, anon;
grant execute on function rota_month_set(date, text) to authenticated;
