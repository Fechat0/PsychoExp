BEGIN;

ALTER TABLE public.experiment_data
  ADD COLUMN IF NOT EXISTS market_scenario_basis text NOT NULL DEFAULT 'live_randomized';

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_constraint
    WHERE conname='experiment_data_market_scenario_basis_check'
      AND conrelid='public.experiment_data'::regclass
  ) THEN
    ALTER TABLE public.experiment_data
      ADD CONSTRAINT experiment_data_market_scenario_basis_check
      CHECK (market_scenario_basis IN ('live_randomized','retrospective_balanced'));
  END IF;
END $$;

COMMENT ON COLUMN public.experiment_data.market_scenario_basis IS
  'How the market scenario label was assigned: live_randomized means the participant actually entered the corresponding live path; retrospective_balanced means a legacy shared-path record was retrospectively balanced into a 2x2 analysis cell without altering its original market history.';

-- First participations: balance each advisor type separately, also balancing excluded
-- and included records separately. A completed newer repeat for PXE-7E313C12D3
-- already exists in G1 (human/success), so its legacy AI first participation is
-- fixed to G3 (AI/failure); the remaining 15 included AI records split 8/7.
WITH ranked AS (
  SELECT
    id,
    subject_id,
    group_type,
    is_excluded,
    row_number() OVER (
      PARTITION BY
        group_type,
        is_excluded,
        (subject_id = 'PXE-7E313C12D3')
      ORDER BY md5('PXE_LEGACY_BALANCE_20261213:' || subject_id), subject_id
    ) AS rn
  FROM public.experiment_data
  WHERE market_scenario = 'legacy_common'
    AND participation_number = 1
),
assigned AS (
  SELECT
    id,
    group_type,
    CASE
      WHEN subject_id = 'PXE-7E313C12D3' THEN 'failure'
      WHEN rn % 2 = 1 THEN 'success'
      ELSE 'failure'
    END AS new_scenario
  FROM ranked
)
UPDATE public.experiment_data AS e
SET
  market_scenario = x.new_scenario,
  group_code = CASE
    WHEN x.group_type = 'human' AND x.new_scenario = 'success' THEN 'G1'
    WHEN x.group_type = 'human' AND x.new_scenario = 'failure' THEN 'G2'
    WHEN x.group_type = 'ai' AND x.new_scenario = 'failure' THEN 'G3'
    WHEN x.group_type = 'ai' AND x.new_scenario = 'success' THEN 'G4'
  END,
  market_scenario_basis = 'retrospective_balanced'
FROM assigned AS x
WHERE e.id = x.id;

-- Legacy second participations inherit the opposite scenario and opposite advisor
-- from their own first participation, preserving the paired/diagonal design.
UPDATE public.experiment_data AS second
SET
  market_scenario = CASE
    WHEN first.market_scenario = 'success' THEN 'failure'
    ELSE 'success'
  END,
  group_code = CASE
    WHEN second.group_type = 'human' AND first.market_scenario = 'success' THEN 'G2'
    WHEN second.group_type = 'human' AND first.market_scenario = 'failure' THEN 'G1'
    WHEN second.group_type = 'ai' AND first.market_scenario = 'success' THEN 'G3'
    WHEN second.group_type = 'ai' AND first.market_scenario = 'failure' THEN 'G4'
  END,
  market_scenario_basis = 'retrospective_balanced'
FROM public.experiment_data AS first
WHERE second.market_scenario = 'legacy_common'
  AND second.participation_number = 2
  AND first.participation_number = 1
  AND first.subject_id = second.base_subject_id
  AND first.market_scenario IN ('success','failure');

-- Keep the server-side assignment ledger in sync so future repeat/admission
-- operations do not see stale G1/G2/G3/G4 values.
INSERT INTO private.participant_group_assignments(subject_id, group_code)
SELECT subject_id, group_code
FROM public.experiment_data
WHERE market_scenario_basis = 'retrospective_balanced'
ON CONFLICT (subject_id) DO UPDATE
SET group_code = EXCLUDED.group_code;

COMMIT;