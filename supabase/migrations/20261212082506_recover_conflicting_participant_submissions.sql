CREATE TABLE IF NOT EXISTS private.participant_recovery_assignments (
  conflicting_subject_id text PRIMARY KEY
    CHECK (char_length(conflicting_subject_id) BETWEEN 1 AND 64),
  new_subject_id text NOT NULL UNIQUE
    CHECK (char_length(new_subject_id) BETWEEN 1 AND 64),
  group_code text NOT NULL
    CHECK (group_code IN ('G1', 'G2', 'G3', 'G4')),
  created_at timestamptz NOT NULL DEFAULT now()
);

REVOKE ALL ON TABLE private.participant_recovery_assignments FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT ON TABLE private.participant_recovery_assignments TO service_role;

CREATE OR REPLACE FUNCTION public.reserve_recovery_participant_id(
  p_conflicting_subject_id text
)
RETURNS TABLE(new_subject_id text, group_code text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private', 'public'
AS $function$
DECLARE
  v_conflicting_id text := btrim(p_conflicting_subject_id);
  v_group_code text;
  v_new_id text;
  v_existing_new_id text;
  v_existing_group text;
BEGIN
  IF v_conflicting_id IS NULL
     OR char_length(v_conflicting_id) < 1
     OR char_length(v_conflicting_id) > 64 THEN
    RAISE EXCEPTION 'Invalid conflicting participant ID';
  END IF;

  PERFORM pg_advisory_xact_lock(19072611, 2);

  SELECT e.group_code
    INTO v_group_code
    FROM public.experiment_data AS e
   WHERE e.subject_id = v_conflicting_id
     AND e.participation_number = 1
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Recovery is only available for an already submitted first participation';
  END IF;

  IF v_group_code NOT IN ('G1', 'G2', 'G3', 'G4') THEN
    RAISE EXCEPTION 'The existing participation has an invalid experiment group';
  END IF;

  SELECT r.new_subject_id, r.group_code
    INTO v_existing_new_id, v_existing_group
    FROM private.participant_recovery_assignments AS r
   WHERE r.conflicting_subject_id = v_conflicting_id;

  IF FOUND THEN
    RETURN QUERY SELECT v_existing_new_id, v_existing_group;
    RETURN;
  END IF;

  LOOP
    v_new_id := 'PXE-' || upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 16));
    EXIT WHEN NOT EXISTS (
      SELECT 1 FROM public.experiment_data AS e WHERE e.subject_id = v_new_id
    ) AND NOT EXISTS (
      SELECT 1 FROM private.participant_group_assignments AS a WHERE a.subject_id = v_new_id
    );
  END LOOP;

  INSERT INTO private.participant_group_assignments (subject_id, group_code)
  VALUES (v_new_id, v_group_code);

  INSERT INTO private.participant_recovery_assignments (
    conflicting_subject_id, new_subject_id, group_code
  )
  VALUES (v_conflicting_id, v_new_id, v_group_code);

  RETURN QUERY SELECT v_new_id, v_group_code;
END;
$function$;

REVOKE ALL ON FUNCTION public.reserve_recovery_participant_id(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.reserve_recovery_participant_id(text)
  TO service_role;
