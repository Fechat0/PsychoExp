BEGIN;

LOCK TABLE public.experiment_data IN SHARE ROW EXCLUSIVE MODE;
LOCK TABLE private.participant_group_assignments IN SHARE ROW EXCLUSIVE MODE;
LOCK TABLE private.participant_recovery_assignments IN SHARE ROW EXCLUSIVE MODE;

-- Normalize any payload that reached the transitional compatibility window
-- before the new submission function became active.
UPDATE public.experiment_data
SET
  group_code = CASE
    WHEN market_scenario_basis = 'retrospective_balanced' OR market_scenario = 'legacy_common'
      THEN CASE WHEN group_type = 'human' THEN 'G2' ELSE 'G4' END
    WHEN group_type = 'ai' AND group_code = 'G3' AND market_scenario = 'failure' THEN 'G4'
    WHEN group_type = 'ai' AND group_code = 'G4' AND market_scenario = 'success' THEN 'G3'
    ELSE group_code
  END,
  market_scenario = CASE
    WHEN market_scenario_basis = 'retrospective_balanced' OR market_scenario = 'legacy_common'
      THEN 'failure'
    ELSE market_scenario
  END,
  market_scenario_basis = CASE
    WHEN market_scenario_basis = 'retrospective_balanced' OR market_scenario = 'legacy_common'
      THEN 'legacy_observed_failure'
    ELSE market_scenario_basis
  END
WHERE market_scenario_basis = 'retrospective_balanced'
   OR market_scenario = 'legacy_common'
   OR (group_type = 'ai' AND group_code = 'G3' AND market_scenario = 'failure')
   OR (group_type = 'ai' AND group_code = 'G4' AND market_scenario = 'success');

UPDATE private.participant_group_assignments AS a
SET group_code = e.group_code
FROM public.experiment_data AS e
WHERE a.subject_id = e.subject_id;

UPDATE private.participant_recovery_assignments AS r
SET group_code = a.group_code
FROM private.participant_group_assignments AS a
WHERE a.subject_id = r.new_subject_id;

ALTER TABLE public.experiment_data
  DROP CONSTRAINT IF EXISTS experiment_data_market_scenario_check;
ALTER TABLE public.experiment_data
  ADD CONSTRAINT experiment_data_market_scenario_check
  CHECK (
    market_scenario IN ('success','failure')
    AND (
      (market_scenario = 'success' AND group_code IN ('G1','G3'))
      OR (market_scenario = 'failure' AND group_code IN ('G2','G4'))
    )
  );

ALTER TABLE public.experiment_data
  DROP CONSTRAINT IF EXISTS experiment_data_market_scenario_basis_check;
ALTER TABLE public.experiment_data
  ADD CONSTRAINT experiment_data_market_scenario_basis_check
  CHECK (market_scenario_basis IN ('live_randomized','legacy_observed_failure'));

COMMIT;
