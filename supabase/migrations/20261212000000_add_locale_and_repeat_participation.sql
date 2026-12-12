ALTER TABLE public.experiment_data
  ADD COLUMN IF NOT EXISTS locale text NOT NULL DEFAULT 'zh-CN',
  ADD COLUMN IF NOT EXISTS participation_number smallint NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS base_subject_id text;

UPDATE public.experiment_data
   SET base_subject_id = subject_id
 WHERE base_subject_id IS NULL OR btrim(base_subject_id) = '';

ALTER TABLE public.experiment_data
  ALTER COLUMN base_subject_id SET NOT NULL;

DO $constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conname = 'experiment_data_locale_check'
       AND conrelid = 'public.experiment_data'::regclass
  ) THEN
    ALTER TABLE public.experiment_data
      ADD CONSTRAINT experiment_data_locale_check
      CHECK (locale = ANY (ARRAY['zh-TW','zh-HK','zh-CN','en']::text[]));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conname = 'experiment_data_participation_number_check'
       AND conrelid = 'public.experiment_data'::regclass
  ) THEN
    ALTER TABLE public.experiment_data
      ADD CONSTRAINT experiment_data_participation_number_check
      CHECK (participation_number IN (1, 2));
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
     WHERE conname = 'experiment_data_participation_subject_check'
       AND conrelid = 'public.experiment_data'::regclass
  ) THEN
    ALTER TABLE public.experiment_data
      ADD CONSTRAINT experiment_data_participation_subject_check
      CHECK (
        (participation_number = 1 AND subject_id = base_subject_id)
        OR
        (participation_number = 2 AND subject_id = base_subject_id || '-2')
      );
  END IF;
END
$constraints$;

CREATE UNIQUE INDEX IF NOT EXISTS experiment_data_base_participation_uidx
  ON public.experiment_data (base_subject_id, participation_number);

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
  v_existing text;
  v_target_groups text[];
  v_candidates text[];
  v_selected text;
BEGIN
  IF v_base_id IS NULL OR char_length(v_base_id) < 1 OR char_length(v_base_id) > 61 THEN
    RAISE EXCEPTION 'Invalid base participant ID';
  END IF;

  v_repeat_id := v_base_id || '-2';
  PERFORM pg_advisory_xact_lock(19072611, 1);

  SELECT group_code
    INTO v_base_group
    FROM public.experiment_data
   WHERE subject_id = v_base_id
     AND participation_number = 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'The first participation has not been submitted';
  END IF;

  IF v_base_group NOT IN ('G1','G2','G3','G4') THEN
    RAISE EXCEPTION 'The first participation has an invalid group';
  END IF;

  INSERT INTO private.participant_group_assignments (subject_id, group_code)
  VALUES (v_base_id, v_base_group)
  ON CONFLICT (subject_id) DO NOTHING;

  SELECT group_code
    INTO v_existing
    FROM private.participant_group_assignments
   WHERE subject_id = v_repeat_id;

  IF FOUND THEN
    IF (v_base_group IN ('G1','G2') AND v_existing NOT IN ('G3','G4'))
       OR (v_base_group IN ('G3','G4') AND v_existing NOT IN ('G1','G2')) THEN
      RAISE EXCEPTION 'Existing repeat assignment does not oppose the first group';
    END IF;
    RETURN v_existing;
  END IF;

  v_target_groups := CASE
    WHEN v_base_group IN ('G1','G2') THEN ARRAY['G3','G4']::text[]
    ELSE ARRAY['G1','G2']::text[]
  END;

  WITH group_counts AS (
    SELECT groups.group_code, count(assignments.subject_id)::bigint AS assigned_count
      FROM unnest(v_target_groups) AS groups(group_code)
      LEFT JOIN private.participant_group_assignments AS assignments
        ON assignments.group_code = groups.group_code
     GROUP BY groups.group_code
  )
  SELECT array_agg(group_code ORDER BY group_code)
    INTO v_candidates
    FROM group_counts
   WHERE assigned_count = (SELECT min(assigned_count) FROM group_counts);

  IF coalesce(cardinality(v_candidates), 0) = 0 THEN
    RAISE EXCEPTION 'Unable to select the repeat participation group';
  END IF;

  v_selected := v_candidates[1 + floor(random() * cardinality(v_candidates))::integer];

  INSERT INTO private.participant_group_assignments (subject_id, group_code)
  VALUES (v_repeat_id, v_selected);

  RETURN v_selected;
END;
$function$;

REVOKE ALL ON FUNCTION public.assign_repeat_participant_group(text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.assign_repeat_participant_group(text) FROM anon;
REVOKE ALL ON FUNCTION public.assign_repeat_participant_group(text) FROM authenticated;
GRANT EXECUTE ON FUNCTION public.assign_repeat_participant_group(text) TO service_role;
