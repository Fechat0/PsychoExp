ALTER TABLE public.experiment_data
  ALTER COLUMN locale DROP NOT NULL;

-- Historical rows predate locale capture; NULL means the language was not recorded.
UPDATE public.experiment_data
   SET locale = NULL
 WHERE created_at <= TIMESTAMPTZ '2026-12-03 13:37:10.538395+00';
