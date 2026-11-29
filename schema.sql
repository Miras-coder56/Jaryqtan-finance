-- Jaryqtan finance — Supabase schema (run once in SQL Editor)
create extension if not exists pgcrypto;

-- ===== Profiles =====
create table public.profiles(
  id uuid primary key references auth.users on delete cascade,
  name text not null check (char_length(name) between 1 and 40),
  username text unique check (username ~ '^[a-z0-9_]{3,20}$'),
  avatar_url text,
  lang text not null default 'kk',
  created_at timestamptz not null default now());

create function public.handle_new_user() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  insert into profiles(id,name)
  values (new.id, coalesce(nullif(new.raw_user_meta_data->>'name',''), split_part(new.email,'@',1)));
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

-- ===== Friends =====
create table public.friendships(
  id uuid primary key default gen_random_uuid(),
  requester uuid not null references profiles on delete cascade,
  addressee uuid not null references profiles on delete cascade,
  status text not null default 'pending' check (status in ('pending','accepted')),
  created_at timestamptz not null default now(),
  check (requester <> addressee), unique (requester, addressee));

create function public.are_friends(a uuid, b uuid) returns boolean
language sql stable security definer set search_path=public as $$
  select exists(select 1 from friendships where status='accepted'
    and ((requester=a and addressee=b) or (requester=b and addressee=a))) $$;

-- ===== Groups =====
create table public.groups(
  id uuid primary key default gen_random_uuid(),
  name text not null check (char_length(name) between 1 and 60),
  owner uuid not null default auth.uid() references profiles,
  created_at timestamptz not null default now());
create table public.group_members(
  group_id uuid references groups on delete cascade,
  user_id uuid references profiles on delete cascade,
  primary key (group_id, user_id));

create function public.is_group_member(g uuid) returns boolean
language sql stable security definer set search_path=public as $$
  select exists(select 1 from group_members where group_id=g and user_id=auth.uid()) $$;
create function public.add_owner() returns trigger
language plpgsql security definer set search_path=public as $$
begin insert into group_members values (new.id,new.owner); return new; end $$;
create trigger groups_add_owner after insert on groups
  for each row execute function public.add_owner();

-- ===== Expenses =====
create table public.expenses(
  id uuid primary key default gen_random_uuid(),
  group_id uuid references groups on delete set null,
  title text not null check (char_length(title) between 1 and 80),
  payer uuid not null references profiles,
  created_by uuid not null default auth.uid() references profiles,
  created_at timestamptz not null default now());
create table public.expense_items(
  id uuid primary key default gen_random_uuid(),
  expense_id uuid not null references expenses on delete cascade,
  name text not null check (char_length(name) between 1 and 80),
  price integer not null check (price > 0));
create table public.item_participants(
  item_id uuid references expense_items on delete cascade,
  user_id uuid references profiles,
  primary key (item_id, user_id));
create table public.expense_approvals(
  expense_id uuid references expenses on delete cascade,
  user_id uuid references profiles,
  status text not null default 'wait' check (status in ('wait','ok','no','ask')),
  comment text,
  updated_at timestamptz not null default now(),
  primary key (expense_id, user_id));

create function public.in_expense(e uuid) returns boolean
language sql stable security definer set search_path=public as $$
  select exists(select 1 from expenses x where x.id=e and (x.payer=auth.uid() or x.created_by=auth.uid()))
      or exists(select 1 from expense_items i join item_participants p on p.item_id=i.id
                where i.expense_id=e and p.user_id=auth.uid()) $$;

-- ===== Payments, notifications, personal finance, calendar =====
create table public.payments(
  id uuid primary key default gen_random_uuid(),
  from_user uuid not null references profiles,
  to_user uuid not null references profiles,
  amount integer not null check (amount > 0),
  status text not null default 'sent' check (status in ('sent','confirmed')),
  created_at timestamptz not null default now(),
  confirmed_at timestamptz,
  check (from_user <> to_user));
create table public.notifications(
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references profiles on delete cascade,
  text text not null,
  expense_id uuid references expenses on delete cascade,
  read boolean not null default false,
  created_at timestamptz not null default now());
create table public.personal_expenses(
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null default auth.uid() references profiles on delete cascade,
  category text not null check (category in ('Тамақ','Көлік','Сауда','Ойын-сауық','Білім','Төлемдер','Денсаулық','Басқа')),
  amount integer not null check (amount > 0),
  note text check (char_length(note) <= 60),
  spent_at timestamptz not null default now());
create table public.pay_days(
  user_id uuid not null default auth.uid() references profiles on delete cascade,
  friend_id uuid not null references profiles on delete cascade,
  day integer not null check (day between 1 and 28),
  primary key (user_id, friend_id));

-- ===== Views: exact shares, status, balances =====
-- Each item price is split in whole tenge; the remainder goes to the first people, so shares always sum to the price.
create view public.expense_shares with (security_invoker=true) as
select i.expense_id, i.id as item_id, p.user_id,
       (i.price / c.k) + case when row_number() over (partition by i.id order by p.user_id) <= (i.price % c.k) then 1 else 0 end as share
from expense_items i
join item_participants p on p.item_id = i.id
join lateral (select count(*)::int as k from item_participants where item_id = i.id) c on true;

create view public.expense_status with (security_invoker=true) as
select e.id as expense_id,
  case when bool_or(a.status='no') then 'rejected'
       when bool_or(a.status='ask') then 'disputed'
       when count(a.user_id)=0 or bool_and(a.status='ok') then 'confirmed'
       else 'pending' end as status
from expenses e left join expense_approvals a on a.expense_id = e.id
group by e.id;

create view public.debts with (security_invoker=true) as
select s.user_id as debtor, e.payer as creditor, sum(s.share)::int as amount
from expense_shares s
join expenses e on e.id = s.expense_id
join expense_status st on st.expense_id = e.id
where st.status = 'confirmed' and s.user_id <> e.payer
group by s.user_id, e.payer;

-- friend -> amount that friend owes ME (negative = I owe them)
create function public.my_balances() returns table(friend uuid, amount integer)
language sql stable as $$
  with d as (
    select debtor as f, amount as a from debts where creditor = auth.uid()
    union all select creditor, -amount from debts where debtor = auth.uid()
    union all select from_user, -amount from payments where to_user = auth.uid() and status='confirmed'
    union all select to_user, amount from payments where from_user = auth.uid() and status='confirmed')
  select f, sum(a)::int from d group by f having sum(a) <> 0 $$;

-- ===== Secure write functions =====
create function public.create_expense(p_title text, p_payer uuid, p_group uuid, p_items jsonb)
returns uuid language plpgsql security definer set search_path=public as $$
declare e uuid; it jsonb; i uuid; u text;
begin
  if auth.uid() is null then raise exception 'auth required'; end if;
  if p_items is null or jsonb_array_length(p_items)=0 then raise exception 'no items'; end if;
  if p_payer<>auth.uid() and not are_friends(auth.uid(),p_payer) then raise exception 'payer must be a friend'; end if;
  insert into expenses(title,payer,group_id,created_by) values (p_title,p_payer,p_group,auth.uid()) returning id into e;
  for it in select value from jsonb_array_elements(p_items) loop
    insert into expense_items(expense_id,name,price) values (e,it->>'name',(it->>'price')::int) returning id into i;
    for u in select jsonb_array_elements_text(it->'users') loop
      if u::uuid<>auth.uid() and not are_friends(auth.uid(),u::uuid) then raise exception 'participant must be a friend'; end if;
      insert into item_participants values (i,u::uuid) on conflict do nothing;
    end loop;
  end loop;
  insert into expense_approvals(expense_id,user_id)
    select distinct e, p.user_id from item_participants p join expense_items x on x.id=p.item_id
    where x.expense_id=e and p.user_id<>p_payer;
  insert into notifications(user_id,expense_id,text)
    select user_id, e, 'Растау сұралды: '||p_title from expense_approvals where expense_id=e and user_id<>auth.uid();
  return e;
end $$;

create function public.respond_expense(p_expense uuid, p_status text, p_comment text default null)
returns void language plpgsql security definer set search_path=public as $$
begin
  if p_status not in ('ok','no','ask') then raise exception 'bad status'; end if;
  update expense_approvals set status=p_status, comment=p_comment, updated_at=now()
   where expense_id=p_expense and user_id=auth.uid();
  if not found then raise exception 'not a participant'; end if;
  insert into notifications(user_id,expense_id,text)
    select e.payer, e.id, (select name from profiles where id=auth.uid())
      || case p_status when 'ok' then ' растады' when 'no' then ' қабылдамады' else ' нақтылау сұрады' end
      || ': ' || e.title
    from expenses e where e.id=p_expense and e.payer<>auth.uid();
end $$;

create function public.mark_paid(p_to uuid, p_amount integer) returns uuid
language plpgsql security definer set search_path=public as $$
declare pid uuid;
begin
  if not are_friends(auth.uid(),p_to) then raise exception 'not a friend'; end if;
  insert into payments(from_user,to_user,amount) values (auth.uid(),p_to,p_amount) returning id into pid;
  insert into notifications(user_id,text)
    values (p_to, (select name from profiles where id=auth.uid())||' '||p_amount||' ₸ төледі — растаңыз');
  return pid;
end $$;

create function public.confirm_payment(p_id uuid) returns void
language plpgsql security definer set search_path=public as $$
declare p payments;
begin
  update payments set status='confirmed', confirmed_at=now()
   where id=p_id and to_user=auth.uid() and status='sent' returning * into p;
  if not found then raise exception 'cannot confirm'; end if;
  insert into notifications(user_id,text) values (p.from_user, p.amount||' ₸ төлеміңіз расталды');
end $$;

revoke all on function public.create_expense(text,uuid,uuid,jsonb), public.respond_expense(uuid,text,text),
  public.mark_paid(uuid,integer), public.confirm_payment(uuid) from public, anon;
grant execute on function public.create_expense(text,uuid,uuid,jsonb), public.respond_expense(uuid,text,text),
  public.mark_paid(uuid,integer), public.confirm_payment(uuid), public.my_balances() to authenticated;

-- ===== Row Level Security =====
alter table profiles enable row level security;
alter table friendships enable row level security;
alter table groups enable row level security;
alter table group_members enable row level security;
alter table expenses enable row level security;
alter table expense_items enable row level security;
alter table item_participants enable row level security;
alter table expense_approvals enable row level security;
alter table payments enable row level security;
alter table notifications enable row level security;
alter table personal_expenses enable row level security;
alter table pay_days enable row level security;

create policy profiles_read on profiles for select to authenticated using (true);
create policy profiles_update on profiles for update to authenticated using (id=auth.uid()) with check (id=auth.uid());

create policy fr_read on friendships for select to authenticated using (requester=auth.uid() or addressee=auth.uid());
create policy fr_insert on friendships for insert to authenticated with check (requester=auth.uid() and status='pending');
create policy fr_accept on friendships for update to authenticated using (addressee=auth.uid()) with check (addressee=auth.uid());
create policy fr_delete on friendships for delete to authenticated using (requester=auth.uid() or addressee=auth.uid());

create policy g_read on groups for select to authenticated using (owner=auth.uid() or is_group_member(id));
create policy g_insert on groups for insert to authenticated with check (owner=auth.uid());
create policy g_delete on groups for delete to authenticated using (owner=auth.uid());
create policy gm_read on group_members for select to authenticated using (is_group_member(group_id));
create policy gm_insert on group_members for insert to authenticated
  with check (exists(select 1 from groups g where g.id=group_id and g.owner=auth.uid()) and (user_id=auth.uid() or are_friends(auth.uid(),user_id)));
create policy gm_delete on group_members for delete to authenticated
  using (user_id=auth.uid() or exists(select 1 from groups g where g.id=group_id and g.owner=auth.uid()));

-- expenses are written only through create_expense / respond_expense (no insert/update policies = denied)
create policy ex_read on expenses for select to authenticated using (in_expense(id));
create policy it_read on expense_items for select to authenticated using (in_expense(expense_id));
create policy ip_read on item_participants for select to authenticated
  using (exists(select 1 from expense_items x where x.id=item_id and in_expense(x.expense_id)));
create policy ap_read on expense_approvals for select to authenticated using (in_expense(expense_id));

create policy pay_read on payments for select to authenticated using (from_user=auth.uid() or to_user=auth.uid());
create policy nt_read on notifications for select to authenticated using (user_id=auth.uid());
create policy nt_update on notifications for update to authenticated using (user_id=auth.uid()) with check (user_id=auth.uid());

-- personal finance: strictly private
create policy pe_all on personal_expenses for all to authenticated using (user_id=auth.uid()) with check (user_id=auth.uid());
create policy pd_all on pay_days for all to authenticated using (user_id=auth.uid()) with check (user_id=auth.uid());

-- ===== Realtime =====
alter publication supabase_realtime add table notifications, expense_approvals, payments;
