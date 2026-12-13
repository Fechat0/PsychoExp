ALTER TABLE public.experiment_data
  ADD COLUMN IF NOT EXISTS market_scenario text NOT NULL DEFAULT 'legacy_common';

DO $constraints$
BEGIN
  IF NOT EXISTS (
    SELECT 1
      FROM pg_constraint
     WHERE conname = 'experiment_data_market_scenario_check'
       AND conrelid = 'public.experiment_data'::regclass
  ) THEN
    ALTER TABLE public.experiment_data
      ADD CONSTRAINT experiment_data_market_scenario_check
      CHECK (
        market_scenario IN ('success', 'failure', 'legacy_common')
        AND (
          market_scenario = 'legacy_common'
          OR (market_scenario = 'success' AND group_code IN ('G1', 'G4'))
          OR (market_scenario = 'failure' AND group_code IN ('G2', 'G3'))
        )
      );
  END IF;
END
$constraints$;

COMMENT ON COLUMN public.experiment_data.market_scenario IS
  'Market outcome shown to the participant: success, failure, or legacy_common for records collected before group-specific market paths were introduced.';
