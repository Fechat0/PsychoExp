-- Store the participant-selected interface and advisor language.
alter table public.experiment_data
  add column if not exists locale text not null default 'zh-CN';

alter table public.experiment_data
  drop constraint if exists experiment_data_locale_check;

alter table public.experiment_data
  add constraint experiment_data_locale_check
  check (locale in ('zh-TW', 'zh-HK', 'zh-CN', 'en'));
