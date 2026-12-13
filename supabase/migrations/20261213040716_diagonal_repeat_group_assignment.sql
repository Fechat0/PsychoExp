CREATE OR REPLACE FUNCTION public.assign_repeat_participant_group(p_base_subject_id text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'private', 'public'
AS $function$
DECLARE
  v_base_id text := btrim(p_base_subject_id);
  v_repeat_id text;
  v_base_group text;
  v_base_ledger_group text;
  v_expected_group text;
  v_repeat_ledger_group text;
  v_submitted_repeat_group text;
  v_has_repeat_ledger boolean := false;
  v_has_submitted_repeat boolean := false;
BEGIN
  IF v_base_id IS NULL OR char_length(v_base_id) < 1 OR char_length(v_base_id) > 61 THEN
    RAISE EXCEPTION 'Invalid base participant ID';
  END IF;

  v_repeat_id := v_base_id || '-2';
  PERFORM pg_advisory_xact_lock(19072611, 1);

  SELECT e.group_code
    INTO v_base_group
    FROM public.experiment_data AS e
   WHERE e.subject_id = v_base_id
     AND e.base_subject_id = v_base_id
     AND e.participation_number = 1
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The first participation has not been submitted';
  END IF;

  -- 2 x 2 treatment design; diagonal repeat pairs are G1 <-> G3 and G2 <-> G4.
  -- G1 = human/success, G2 = human/failure, G3 = AI/failure, G4 = AI/success.
  v_expected_group := CASE v_base_group
    WHEN 'G1' THEN 'G3'
    WHEN 'G3' THEN 'G1'
    WHEN 'G2' THEN 'G4'
    WHEN 'G4' THEN 'G2'
    ELSE NULL
  END;

  IF v_expected_group IS NULL THEN
    RAISE EXCEPTION 'The first participation has an invalid experiment group';
  END IF;

  INSERT INTO private.participant_group_assignments (subject_id, group_code)
  VALUES (v_base_id, v_base_group)
  ON CONFLICT (subject_id) DO NOTHING;

  SELECT a.group_code
    INTO v_base_ledger_group
    FROM private.participant_group_assignments AS a
   WHERE a.subject_id = v_base_id;

  IF v_base_ledger_group IS DISTINCT FROM v_base_group THEN
    RAISE EXCEPTION 'The first participation group conflicts with the server assignment ledger';
  END IF;

  SELECT e.group_code
    INTO v_submitted_repeat_group
    FROM public.experiment_data AS e
   WHERE e.subject_id = v_repeat_id
     AND e.base_subject_id = v_base_id
     AND e.participation_number = 2
   LIMIT 1;
  v_has_submitted_repeat := FOUND;

  IF v_has_submitted_repeat AND v_submitted_repeat_group IS DISTINCT FROM v_expected_group THEN
    RAISE EXCEPTION 'The submitted second participation does not match the required diagonal group';
  END IF;

  SELECT a.group_code
    INTO v_repeat_ledger_group
    FROM private.participant_group_assignments AS a
   WHERE a.subject_id = v_repeat_id;
  v_has_repeat_ledger := FOUND;

  IF v_has_repeat_ledger THEN
    IF v_repeat_ledger_group IS DISTINCT FROM v_expected_group THEN
      IF v_has_submitted_repeat THEN
        RAISE EXCEPTION 'The submitted second participation cannot be reassigned';
      END IF;
      -- Correct an old reservation only when no second-participation data exists.
      UPDATE private.participant_group_assignments
         SET group_code = v_expected_group
       WHERE subject_id = v_repeat_id;
    END IF;
  ELSE
    INSERT INTO private.participant_group_assignments (subject_id, group_code)
    VALUES (v_repeat_id, v_expected_group);
  END IF;

  RETURN v_expected_group;
END;
$function$;

REVOKE ALL ON FUNCTION public.assign_repeat_participant_group(text)
  FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.assign_repeat_participant_group(text)
  TO service_role;
