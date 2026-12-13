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
  v_base_type text;
  v_base_scenario text;
  v_effective_first_outcome text;
  v_expected_group text;
  v_base_ledger_group text;
  v_repeat_ledger_group text;
  v_submitted_repeat_group text;
  v_submitted_repeat_type text;
  v_has_repeat_ledger boolean := false;
  v_has_submitted_repeat boolean := false;
BEGIN
  IF v_base_id IS NULL OR char_length(v_base_id) < 1 OR char_length(v_base_id) > 61 THEN
    RAISE EXCEPTION 'Invalid base participant ID';
  END IF;

  v_repeat_id := v_base_id || '-2';
  PERFORM pg_advisory_xact_lock(19072611, 1);

  SELECT e.group_code, e.group_type, coalesce(e.market_scenario, 'legacy_common')
    INTO v_base_group, v_base_type, v_base_scenario
    FROM public.experiment_data AS e
   WHERE e.subject_id = v_base_id
     AND e.base_subject_id = v_base_id
     AND e.participation_number = 1
   LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The first participation has not been submitted';
  END IF;

  IF (v_base_group IN ('G1','G2') AND v_base_type <> 'human')
     OR (v_base_group IN ('G3','G4') AND v_base_type <> 'ai') THEN
    RAISE EXCEPTION 'The first participation group and advisor type are inconsistent';
  END IF;

  -- Before group-specific paths were introduced, the common legacy path ended in a crash.
  -- Treat legacy_common as a failed first outcome when arranging the diagonal repeat.
  v_effective_first_outcome := CASE
    WHEN v_base_scenario = 'success' THEN 'success'
    ELSE 'failure'
  END;

  v_expected_group := CASE
    WHEN v_base_type = 'human' AND v_effective_first_outcome = 'success' THEN 'G3'
    WHEN v_base_type = 'human' AND v_effective_first_outcome = 'failure' THEN 'G4'
    WHEN v_base_type = 'ai' AND v_effective_first_outcome = 'success' THEN 'G2'
    WHEN v_base_type = 'ai' AND v_effective_first_outcome = 'failure' THEN 'G1'
    ELSE NULL
  END;

  IF v_expected_group IS NULL THEN
    RAISE EXCEPTION 'Unable to resolve the diagonal repeat group';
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

  -- A previously submitted second participation is immutable; preserve it as historical data.
  SELECT e.group_code, e.group_type
    INTO v_submitted_repeat_group, v_submitted_repeat_type
    FROM public.experiment_data AS e
   WHERE e.subject_id = v_repeat_id
     AND e.base_subject_id = v_base_id
     AND e.participation_number = 2
   LIMIT 1;
  v_has_submitted_repeat := FOUND;

  IF v_has_submitted_repeat THEN
    IF v_base_type = v_submitted_repeat_type THEN
      RAISE EXCEPTION 'The submitted second participation does not use the opposite advisor type';
    END IF;
    RETURN v_submitted_repeat_group;
  END IF;

  SELECT a.group_code
    INTO v_repeat_ledger_group
    FROM private.participant_group_assignments AS a
   WHERE a.subject_id = v_repeat_id;
  v_has_repeat_ledger := FOUND;

  IF v_has_repeat_ledger THEN
    IF v_repeat_ledger_group IS DISTINCT FROM v_expected_group THEN
      -- A reservation can be corrected only if no second-participation data exists.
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
