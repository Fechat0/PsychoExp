-- Rebalance first-participation allocation against analyzable submitted samples.
-- Old abandoned reservations are retained for audit/idempotency, but only refreshed
-- reservations from the last 7 days count as active allocation holds.
-- Second-participation diagonal assignments do not affect first-participation quotas.
CREATE OR REPLACE FUNCTION public.assign_participant_group(p_subject_id text)
RETURNS text
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'private', 'public'
AS $function$
DECLARE
  v_existing text;
  v_submitted_group text;
  v_candidates text[];
  v_selected text;
BEGIN
  IF p_subject_id IS NULL
     OR char_length(btrim(p_subject_id)) < 1
     OR char_length(p_subject_id) > 64 THEN
    RAISE EXCEPTION 'Invalid participant ID';
  END IF;

  -- Serialize allocations so concurrent first-time visitors see committed counts
  -- plus each other's newly reserved assignment in a deterministic sequence.
  PERFORM pg_advisory_xact_lock(19072611, 1);

  -- Submitted data are authoritative if a reservation row is missing or stale.
  SELECT e.group_code
    INTO v_submitted_group
    FROM public.experiment_data AS e
   WHERE e.subject_id = btrim(p_subject_id)
     AND e.participation_number = 1
   LIMIT 1;

  IF FOUND THEN
    INSERT INTO private.participant_group_assignments (subject_id, group_code, created_at)
    VALUES (btrim(p_subject_id), v_submitted_group, now())
    ON CONFLICT (subject_id) DO UPDATE
      SET group_code = EXCLUDED.group_code;
    RETURN v_submitted_group;
  END IF;

  -- Preserve an existing participant's arm. Refresh its reservation lease when
  -- the participant returns after an idle period; never silently re-randomize them.
  SELECT a.group_code
    INTO v_existing
    FROM private.participant_group_assignments AS a
   WHERE a.subject_id = btrim(p_subject_id);

  IF FOUND THEN
    UPDATE private.participant_group_assignments
       SET created_at = now()
     WHERE subject_id = btrim(p_subject_id);
    RETURN v_existing;
  END IF;

  WITH allocation_holds AS (
    -- Only usable first-participation submissions count toward recruitment quotas.
    SELECT e.group_code
      FROM public.experiment_data AS e
     WHERE e.participation_number = 1
       AND COALESCE(e.is_excluded, false) = false

    UNION ALL

    -- Count recent, not-yet-submitted first-participation reservations as temporary
    -- holds. Ignore stale abandoned sessions and all "-2" diagonal repeat records.
    SELECT a.group_code
      FROM private.participant_group_assignments AS a
     WHERE a.created_at >= now() - interval '7 days'
       AND right(a.subject_id, 2) <> '-2'
       AND NOT EXISTS (
         SELECT 1
           FROM public.experiment_data AS e
          WHERE e.subject_id = a.subject_id
       )
  ),
  group_counts AS (
    SELECT groups.group_code,
           count(holds.group_code)::bigint AS assigned_count
      FROM (VALUES ('G1'), ('G2'), ('G3'), ('G4')) AS groups(group_code)
      LEFT JOIN allocation_holds AS holds
        ON holds.group_code = groups.group_code
     GROUP BY groups.group_code
  )
  SELECT array_agg(group_code ORDER BY group_code)
    INTO v_candidates
    FROM group_counts
   WHERE assigned_count = (SELECT min(assigned_count) FROM group_counts);

  IF COALESCE(cardinality(v_candidates), 0) = 0 THEN
    RAISE EXCEPTION 'Unable to select an experiment group';
  END IF;

  -- Randomize only among arms tied for the smallest usable-sample quota.
  v_selected := v_candidates[1 + floor(random() * cardinality(v_candidates))::integer];

  INSERT INTO private.participant_group_assignments (subject_id, group_code, created_at)
  VALUES (btrim(p_subject_id), v_selected, now());

  RETURN v_selected;
END;
$function$;

REVOKE ALL ON FUNCTION public.assign_participant_group(text) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assign_participant_group(text) TO service_role;
