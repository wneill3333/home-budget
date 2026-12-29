-- HOME BUDGET — database schema (Supabase Postgres)
-- Data-free DDL backup. Current as of 2026-11-16 (reconciliation added).

create table people (id serial primary key, name text unique not null);
create table categories (id serial primary key, name text unique not null, is_income boolean default false);
create table subcategories (
  id serial primary key,
  category_id int references categories(id),
  name text unique not null,
  monthly_budget numeric(10,2) default 0,
  active boolean default true
);
create table accounts (id serial primary key, name text unique not null, type text, notes text, balance numeric, balance_asof date);
create table transactions (
  id serial primary key,
  account_id int references accounts(id),
  trans_date date not null,
  description text not null,
  amount numeric(10,2) not null,          -- positive = expense, negative = credit/income
  subcategory_id int references subcategories(id),
  person_id int references people(id),
  last4 text,
  notes text,
  is_transfer boolean default false,      -- excluded from bucket math
  uid text unique                         -- md5 for dedup-safe re-imports
);
create table rules (id serial primary key, keyword text not null, subcategory_id int references subcategories(id), person_id int references people(id), source text);
create table card_map (last4 text primary key, person_id int references people(id), note text);
create table settings (key text primary key, value text);  -- start_date, checking_balance, balance_asof
create table bucket_adjustments (
  id serial primary key,
  subcategory_id int references subcategories(id),
  adj_date date default current_date,
  amount numeric(10,2) not null,          -- +adds to bucket, -removes; transfers = two rows
  note text,
  created_at timestamptz default now()
);
create table transaction_splits (
  id serial primary key,
  transaction_id int references transactions(id) on delete cascade,
  subcategory_id int references subcategories(id),
  amount numeric(10,2) not null,
  note text
);
create table split_templates (id serial primary key, name text unique not null, items jsonb not null);

-- Row-level security: authenticated users only
do $$ declare t text;
begin
  foreach t in array array['people','categories','subcategories','accounts','transactions',
    'rules','card_map','settings','bucket_adjustments','transaction_splits','split_templates'] loop
    execute format('alter table %I enable row level security', t);
    execute format('create policy "auth_all_%s" on %I for all to authenticated using (true) with check (true)', t, t);
    execute format('revoke all on %I from anon', t);
  end loop;
end $$;

-- Views
create view months_elapsed as
 select (extract(year from age(current_date,(select value::date from settings where key='start_date')))*12
       + extract(month from age(current_date,(select value::date from settings where key='start_date'))) + 1)::int as months;

create view bucket_status as
 select sc.id, c.name as category, sc.name as subcategory, sc.monthly_budget,
  round(sc.monthly_budget*(select months from months_elapsed),2) as budgeted_to_date,
  coalesce((select sum(t.amount) from transactions t where t.subcategory_id=sc.id and not t.is_transfer),0)
   + coalesce((select sum(s.amount) from transaction_splits s where s.subcategory_id=sc.id),0) as spent_to_date,
  coalesce((select sum(a.amount) from bucket_adjustments a where a.subcategory_id=sc.id),0) as adjustments,
  round(sc.monthly_budget*(select months from months_elapsed),2)
   - (coalesce((select sum(t.amount) from transactions t where t.subcategory_id=sc.id and not t.is_transfer),0)
      + coalesce((select sum(s.amount) from transaction_splits s where s.subcategory_id=sc.id),0))
   + coalesce((select sum(a.amount) from bucket_adjustments a where a.subcategory_id=sc.id),0) as balance
 from subcategories sc join categories c on c.id=sc.category_id
 where not c.is_income and sc.active;

create view dashboard as
 select (select value::numeric from settings where key='checking_balance') as checking_balance,
 (select coalesce(sum(balance),0) from bucket_status where balance>0) as total_set_aside,
 (select value::numeric from settings where key='checking_balance')
   + (select coalesce(sum(balance),0) from accounts where type='savings')
   - (select coalesce(sum(balance),0) from bucket_status where balance>0) as safe_to_spend,
 (select count(*) from transactions t where t.subcategory_id is null and not t.is_transfer
   and not exists (select 1 from transaction_splits s where s.transaction_id=t.id)) as uncategorized_count,
 (select coalesce(sum(balance),0) from accounts where type='savings') as savings_balance;

alter view months_elapsed set (security_invoker = true);
alter view bucket_status set (security_invoker = true);
alter view dashboard set (security_invoker = true);

-- ===== Reconciliation (added 2026-11-16) =====
create table statements (
  id serial primary key,
  account_id int not null references accounts(id),
  period_start date, period_end date not null,
  opening_balance numeric(12,2), ending_balance numeric(12,2) not null,
  status text not null default 'open' check (status in ('open','reconciled')),
  reconciled_at timestamptz, notes text, created_at timestamptz default now(),
  unique (account_id, period_end));
create table recon_fix_log (id serial primary key, txn_id int, field text not null, old_value text, new_value text, reason text, created_at timestamptz default now());
alter table transactions
  add column statement_id int references statements(id) on delete set null,  -- ticked off on this statement
  add column matched_id int references transactions(id) on delete set null,  -- other side of a transfer
  add column dup_status text check (dup_status in ('suspected','confirmed','not_dup')), -- confirmed = excluded from all math, row kept
  add column dup_of int references transactions(id) on delete set null,
  add column bank_balance numeric(12,2);                                       -- running balance from bank CSV
alter table accounts add column opening_balance numeric(12,2), add column opening_date date;
-- Functions: flag_suspected_dups(), match_transfers(), recon_after_import() (also runs from
-- an AFTER INSERT statement trigger on transactions), resolve_dup(id, is_double).
-- View: account_book_balance (opening +/- every row that isn't a confirmed double).
-- bucket_status and dashboard exclude dup_status='confirmed'.

-- ===== Taxes page (added 2026-12-29) =====
-- Labels live in their own tables, so budget categories and amounts are never changed by them.
create table tax_category_labels (
  subcategory_id int primary key references subcategories(id) on delete cascade,
  label text not null check (label in ('ss','pension','interest','other_income','rent','tenant_utilities','deposit','rental_direct','rental_shared','repair_sort','charity','medical','not_taxable','ignore')));
create table tax_transaction_labels (            -- overrides the category's label for one transaction
  transaction_id int primary key references transactions(id) on delete cascade,
  label text not null check (label in ('ss','pension','interest','other_income','rent','tenant_utilities','deposit','rental_direct','rental_shared','repair_sort','charity','medical','not_taxable','ignore')),
  updated_at timestamptz default now());
create table tax_settings (year int primary key, data jsonb not null default '{}'::jsonb, updated_at timestamptz default now());

alter table tax_category_labels enable row level security;
alter table tax_transaction_labels enable row level security;
alter table tax_settings enable row level security;
create policy "auth_all_tax_category_labels" on tax_category_labels for all to authenticated using (true) with check (true);
create policy "auth_all_tax_transaction_labels" on tax_transaction_labels for all to authenticated using (true) with check (true);
create policy "auth_all_tax_settings" on tax_settings for all to authenticated using (true) with check (true);
revoke all on tax_category_labels, tax_transaction_labels, tax_settings from anon;
grant select, insert, update, delete on tax_category_labels, tax_transaction_labels, tax_settings to authenticated;

-- One row per transaction (or per split line) that matters for tax, plus money received that nobody has labelled.
create view tax_lines with (security_invoker = true) as
 with lines as (
  select t.id::text as line_key, t.id as transaction_id, t.subcategory_id, t.amount from transactions t
   where not exists (select 1 from transaction_splits s where s.transaction_id=t.id)
  union all
  select s.transaction_id||'-'||s.id, s.transaction_id, s.subcategory_id, s.amount from transaction_splits s),
 r as (
  select l.line_key, l.transaction_id, extract(year from t.trans_date)::int as year, t.trans_date, a.name as account,
   t.description, t.notes, l.amount, sc.name as subcategory, coalesce(tl.label, cl.label) as label, (tl.label is not null) as by_hand,
   (coalesce(tl.label, cl.label) is null and a.type in ('bank','savings') and l.amount < 0
     and case when t.is_transfer then t.matched_id is null and t.description ~* 'zelle|venmo'
              else l.subcategory_id is null or coalesce(c.is_income,false) end) as needs_review,
   t.is_transfer
  from lines l join transactions t on t.id=l.transaction_id join accounts a on a.id=t.account_id
   left join subcategories sc on sc.id=l.subcategory_id left join categories c on c.id=sc.category_id
   left join tax_category_labels cl on cl.subcategory_id=l.subcategory_id
   left join tax_transaction_labels tl on tl.transaction_id=t.id
  where t.dup_status is distinct from 'confirmed')
 select line_key, transaction_id, year, trans_date, account, description, notes, amount, subcategory, label, by_hand, needs_review
 from r where needs_review or by_hand or (label is not null and label <> 'ignore' and not is_transfer);
revoke all on tax_lines from anon;
grant select on tax_lines to authenticated;
