-- Location-based Secret Santa draws.
-- Run in Supabase > SQL Editor after public-data.sql.
-- Safe to rerun to add one-time reveals and Secret Santa pair links.

begin;

create table if not exists public.secret_santa_draws (
  id uuid primary key default gen_random_uuid(),
  event_id uuid not null references public.events(id) on delete cascade,
  location_key text not null,
  created_at timestamptz not null default now(),
  unique (event_id, location_key)
);

create table if not exists public.secret_santa_assignments (
  draw_id uuid not null references public.secret_santa_draws(id) on delete cascade,
  giver_registration_id uuid not null references public.registrations(id) on delete cascade,
  recipient_registration_id uuid not null references public.registrations(id) on delete cascade,
  revealed_at timestamptz,
  primary key (draw_id, giver_registration_id),
  unique (draw_id, recipient_registration_id),
  check (giver_registration_id <> recipient_registration_id)
);

alter table public.secret_santa_assignments
  add column if not exists revealed_at timestamptz;

alter table public.event_public_links
  add column if not exists secret_santa_token uuid not null default gen_random_uuid();

create unique index if not exists event_public_links_secret_santa_token_key
  on public.event_public_links (secret_santa_token);

alter table public.secret_santa_draws enable row level security;
alter table public.secret_santa_assignments enable row level security;
revoke all on table public.secret_santa_draws from public, anon, authenticated;
revoke all on table public.secret_santa_assignments from public, anon, authenticated;

create or replace function public.get_secret_santa_participants(p_share_token uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_event_id uuid;
  v_result jsonb;
begin
  select e.id
    into v_event_id
    from public.event_public_links l
    join public.events e on e.id = l.event_id
    where l.share_token = p_share_token;

  if v_event_id is null then
    return null;
  end if;

  select jsonb_build_object(
    'event_name', e.name,
    'locations', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'key', locations.location_key,
          'name', locations.location_name,
          'draw_started', d.id is not null,
          'participants', case
            when d.id is null then coalesce(available.participants, '[]'::jsonb)
            else coalesce(locked.participants, '[]'::jsonb)
          end
        )
        order by locations.location_key
      )
      from (
        select
          grouped.location_key,
          min(grouped.location_name) as location_name
        from (
          select
            case
              when r.attendance_type = 'online' then 'online:' || lower(btrim(r.joining_from))
              else 'in_person:' || lower(btrim(r.city))
            end as location_key,
            case
              when r.attendance_type = 'online' then 'Online: ' || btrim(r.joining_from)
              else btrim(r.city)
            end as location_name
          from public.registrations r
          where r.event_id = v_event_id
        ) grouped
        group by grouped.location_key
      ) locations
      left join public.secret_santa_draws d
        on d.event_id = v_event_id and d.location_key = locations.location_key
      left join lateral (
        select jsonb_agg(
          jsonb_build_object(
            'id', r.id,
            'name', r.full_name,
            'phone_hint', right(regexp_replace(r.phone, '\D', '', 'g'), 4)
          )
          order by lower(r.full_name), r.id
        ) as participants
        from public.registrations r
        where r.event_id = v_event_id
          and (
            case
              when r.attendance_type = 'online' then 'online:' || lower(btrim(r.joining_from))
              else 'in_person:' || lower(btrim(r.city))
            end
          ) = locations.location_key
      ) available on true
      left join lateral (
        select jsonb_agg(
          jsonb_build_object(
            'id', r.id,
            'name', r.full_name,
            'phone_hint', right(regexp_replace(r.phone, '\D', '', 'g'), 4)
          )
          order by lower(r.full_name), r.id
        ) as participants
        from public.secret_santa_assignments a
        join public.registrations r on r.id = a.giver_registration_id
        where a.draw_id = d.id
      ) locked on true
    ), '[]'::jsonb)
  )
    into v_result
    from public.events e
    where e.id = v_event_id;

  return v_result;
end;
$$;

create or replace function public.get_secret_santa_assignment(
  p_share_token uuid,
  p_giver_registration_id uuid
)
returns jsonb
language plpgsql
volatile
security definer
set search_path = public, pg_temp
as $$
declare
  v_event_id uuid;
  v_location_key text;
  v_location_name text;
  v_draw_id uuid;
  v_ids uuid[];
  v_count integer;
  v_index integer;
  v_recipient_name text;
  v_already_revealed boolean;
begin
  select e.id
    into v_event_id
    from public.event_public_links l
    join public.events e on e.id = l.event_id
    where l.share_token = p_share_token;

  if v_event_id is null then
    raise exception 'This Secret Santa link is invalid or has been disabled.';
  end if;

  select
    case
      when r.attendance_type = 'online' then 'online:' || lower(btrim(r.joining_from))
      else 'in_person:' || lower(btrim(r.city))
    end,
    case
      when r.attendance_type = 'online' then 'Online: ' || btrim(r.joining_from)
      else btrim(r.city)
    end
    into v_location_key, v_location_name
    from public.registrations r
    where r.id = p_giver_registration_id and r.event_id = v_event_id;

  if v_location_key is null then
    raise exception 'That participant is not registered for this event.';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(v_event_id::text || ':' || v_location_key, 0));

  select d.id
    into v_draw_id
    from public.secret_santa_draws d
    where d.event_id = v_event_id and d.location_key = v_location_key;

  if v_draw_id is null then
    select array_agg(r.id order by random())
      into v_ids
      from public.registrations r
      where r.event_id = v_event_id
        and (
          case
            when r.attendance_type = 'online' then 'online:' || lower(btrim(r.joining_from))
            else 'in_person:' || lower(btrim(r.city))
          end
        ) = v_location_key;

    v_count := coalesce(array_length(v_ids, 1), 0);
    if v_count < 2 then
      raise exception 'At least two registered people are needed at this location.';
    end if;

    insert into public.secret_santa_draws (event_id, location_key)
      values (v_event_id, v_location_key)
      returning id into v_draw_id;

    for v_index in 1..v_count loop
      insert into public.secret_santa_assignments (
        draw_id, giver_registration_id, recipient_registration_id
      ) values (
        v_draw_id,
        v_ids[v_index],
        v_ids[(v_index % v_count) + 1]
      );
    end loop;
  end if;

  update public.secret_santa_assignments a
    set revealed_at = now()
    from public.registrations recipient
    where a.draw_id = v_draw_id
      and a.giver_registration_id = p_giver_registration_id
      and a.revealed_at is null
      and recipient.id = a.recipient_registration_id
    returning recipient.full_name into v_recipient_name;

  if v_recipient_name is null then
    select exists (
      select 1
      from public.secret_santa_assignments a
      where a.draw_id = v_draw_id
        and a.giver_registration_id = p_giver_registration_id
    )
      into v_already_revealed;
    if v_already_revealed then
      raise exception 'This result has already been revealed and cannot be viewed again.';
    end if;
    raise exception 'This location draw does not include that participant. Please contact the event organizer.';
  end if;

  return jsonb_build_object(
    'recipient_name', v_recipient_name,
    'location', v_location_name
  );
end;
$$;

create or replace function public.get_public_event_data(p_share_token uuid)
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'event', jsonb_build_object(
      'name', e.name,
      'subtitle', e.subtitle,
      'event_date', e.event_date,
      'venues', e.venues
    ),
    'registrations', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'created_at', r.created_at,
          'full_name', r.full_name,
          'phone', r.phone,
          'city', r.city,
          'attendance_type', r.attendance_type,
          'joining_from', r.joining_from,
          'allergies', r.allergies,
          'bringing_friend', r.bringing_friend,
          'friend_count', r.friend_count
        )
        order by r.created_at desc
      )
      from public.registrations r
      where r.event_id = e.id
    ), '[]'::jsonb)
  )
  from public.event_public_links l
  join public.events e on e.id = l.event_id
  where l.share_token = p_share_token;
$$;

create or replace function public.get_admin_secret_santa_pairs(p_event_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, pg_temp
as $$
declare
  v_pairs jsonb;
begin
  if auth.uid() is null or not public.is_admin() then
    raise exception 'Admin access required.';
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'location', case
        when giver.attendance_type = 'online' then 'Online: ' || btrim(giver.joining_from)
        else btrim(giver.city)
      end,
      'giver', giver.full_name,
      'recipient', recipient.full_name
    )
    order by
      case
        when giver.attendance_type = 'online' then 'Online: ' || btrim(giver.joining_from)
        else btrim(giver.city)
      end,
      lower(giver.full_name),
      lower(recipient.full_name)
  ), '[]'::jsonb)
    into v_pairs
    from public.secret_santa_draws d
    join public.secret_santa_assignments a on a.draw_id = d.id
    join public.registrations giver on giver.id = a.giver_registration_id
    join public.registrations recipient on recipient.id = a.recipient_registration_id
    where d.event_id = p_event_id;

  return v_pairs;
end;
$$;

create or replace function public.get_secret_santa_pairs_by_token(p_secret_token uuid)
returns jsonb
language sql
stable
security definer
set search_path = public, pg_temp
as $$
  select jsonb_build_object(
    'event_name', e.name,
    'pairs', coalesce((
      select jsonb_agg(
        jsonb_build_object(
          'location', case
            when giver.attendance_type = 'online' then 'Online: ' || btrim(giver.joining_from)
            else btrim(giver.city)
          end,
          'giver', giver.full_name,
          'recipient', recipient.full_name
        )
        order by
          case
            when giver.attendance_type = 'online' then 'Online: ' || btrim(giver.joining_from)
            else btrim(giver.city)
          end,
          lower(giver.full_name),
          lower(recipient.full_name)
      )
      from public.secret_santa_draws d
      join public.secret_santa_assignments a on a.draw_id = d.id
      join public.registrations giver on giver.id = a.giver_registration_id
      join public.registrations recipient on recipient.id = a.recipient_registration_id
      where d.event_id = e.id
    ), '[]'::jsonb)
  )
  from public.event_public_links l
  join public.events e on e.id = l.event_id
  where l.secret_santa_token = p_secret_token;
$$;

revoke all on function public.get_secret_santa_participants(uuid) from public;
revoke all on function public.get_secret_santa_assignment(uuid, uuid) from public;
revoke all on function public.get_public_event_data(uuid) from public;
revoke all on function public.get_admin_secret_santa_pairs(uuid) from public;
revoke all on function public.get_secret_santa_pairs_by_token(uuid) from public;
grant execute on function public.get_secret_santa_participants(uuid) to anon, authenticated;
grant execute on function public.get_secret_santa_assignment(uuid, uuid) to anon, authenticated;
grant execute on function public.get_public_event_data(uuid) to anon, authenticated;
grant execute on function public.get_admin_secret_santa_pairs(uuid) to authenticated;
grant execute on function public.get_secret_santa_pairs_by_token(uuid) to anon, authenticated;

commit;
