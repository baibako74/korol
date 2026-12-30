create schema if not exists extensions;create extension if not exists pgcrypto with schema extensions;
create schema if not exists kd;revoke all on schema kd from public;
create table if not exists kd.players(id text primary key,name text not null,h text not null,created timestamptz default now(),fails int default 0,failed timestamptz);
create table if not exists kd.reserved(id text primary key,min_day int not null);
create table if not exists kd.sessions(t text primary key,player text not null references kd.players on delete cascade,seen timestamptz default now());
create table if not exists kd.saves(player text references kd.players on delete cascade,slot int,data jsonb not null,rev bigint not null default 1,day int,score real,gone boolean default false,at timestamptz default now(),primary key(player,slot));
create table if not exists kd.history(id bigserial primary key,player text references kd.players on delete cascade,slot int,data jsonb not null,day int,score real,at timestamptz default now());
create index if not exists kd_hist on kd.history(player,slot,id);
alter table kd.players enable row level security;alter table kd.reserved enable row level security;alter table kd.sessions enable row level security;alter table kd.saves enable row level security;alter table kd.history enable row level security;
create or replace function kd.num(v text) returns numeric language sql immutable as $$select case when v~'^-?[0-9]{1,9}(\.[0-9]+)?$' then v::numeric else 0 end$$;
create or replace function kd.good(d jsonb) returns boolean language sql immutable as $$select jsonb_typeof(d)='object' and jsonb_typeof(d->'res')='object' and jsonb_typeof(d->'lv')='object' and length(d::text)<120000$$;
-- насколько развито королевство
create or replace function kd.pw(d jsonb) returns real language sql immutable as $$select (coalesce((select sum(kd.num(value)) from jsonb_each_text(d->'lv')),0)*3+kd.num(d->'lv'->>'castle')*10+kd.num(d->>'day')*.5+kd.num(d->'elf'->>'c')*10+coalesce((select sum(kd.num(x)) from jsonb_array_elements_text(case when jsonb_typeof(d->'hs')='array' then d->'hs' else '[]' end) x),0))::real$$;
create or replace function kd.who(p_t text) returns text language plpgsql as $$declare r text;begin update kd.sessions set seen=now() where t=encode(extensions.digest(p_t,'sha256'),'hex') returning player into r;return r;end$$;
create or replace function kd.token(p text) returns text language plpgsql as $$declare k text:=encode(extensions.gen_random_bytes(24),'hex');begin insert into kd.sessions(t,player)values(encode(extensions.digest(k,'sha256'),'hex'),p);delete from kd.sessions where player=p and t not in(select t from kd.sessions where player=p order by seen desc limit 30);return k;end$$;
-- прошлые версии: последние 20 и всегда самая развитая
create or replace function kd.arch(p text,s int,d jsonb) returns void language plpgsql as $$begin insert into kd.history(player,slot,data,day,score)values(p,s,d,kd.num(d->>'day'),kd.pw(d));
delete from kd.history h where player=p and slot=s and id not in(select id from kd.history where player=p and slot=s order by id desc limit 20) and id<>(select id from kd.history where player=p and slot=s order by score desc,id desc limit 1);end$$;
create or replace function kd.all_(p text) returns jsonb language sql as $$select coalesce(jsonb_agg(jsonb_build_object('slot',slot,'rev',rev,'data',data)order by slot),'[]') from kd.saves where player=p and not gone$$;
create or replace function public.kd_reg(p_name text,p_key text,p_saves jsonb default '[]') returns jsonb language plpgsql security definer set search_path='' as $$
declare i text:=lower(p_name);e jsonb;n int:=0;m int;begin
if p_name!~'^[A-Za-z0-9_А-Яа-яЁё-]{3,20}$' or p_key!~'^[0-9a-f]{64}$' or jsonb_typeof(p_saves)<>'array' or jsonb_array_length(p_saves)>12 then return '{"err":"bad"}';end if;
if exists(select 1 from kd.players where id=i) then return '{"err":"taken"}';end if;
if (select count(*) from kd.players where created>now()-interval '1 hour')>=80 or (select count(*) from kd.players)>=5000 then return '{"err":"busy"}';end if;
select min_day into m from kd.reserved where id=i;
if m is not null and not exists(select 1 from jsonb_array_elements(p_saves) x where kd.num(x->>'day')>=m) then return '{"err":"reserved"}';end if;
insert into kd.players(id,name,h)values(i,p_name,extensions.crypt(p_key,extensions.gen_salt('bf',8)))on conflict do nothing;if not found then return '{"err":"taken"}';end if;
for e in select * from jsonb_array_elements(p_saves) loop if kd.good(e) then n:=n+1;insert into kd.saves(player,slot,data,day,score)values(i,n,e,kd.num(e->>'day'),kd.pw(e));perform kd.arch(i,n,e);end if;end loop;
delete from kd.reserved where id=i;return jsonb_build_object('t',kd.token(i),'name',p_name,'saves',kd.all_(i));end$$;
create or replace function public.kd_login(p_name text,p_key text) returns jsonb language plpgsql security definer set search_path='' as $$
declare r kd.players;begin select * into r from kd.players where id=lower(p_name) for update;
if r.id is null then return case when exists(select 1 from kd.reserved where id=lower(p_name)) then '{"err":"reserved"}' else '{"err":"nouser"}' end::jsonb;end if;
if r.fails>=8 and r.failed>now()-interval '5 minutes' then return '{"err":"wait"}';end if;
if extensions.crypt(p_key,r.h)<>r.h then update kd.players set fails=case when failed<now()-interval '5 minutes' then 1 else fails+1 end,failed=now() where id=r.id;return '{"err":"pass"}';end if;
update kd.players set fails=0 where id=r.id;return jsonb_build_object('t',kd.token(r.id),'name',r.name,'saves',kd.all_(r.id));end$$;
create or replace function public.kd_get(p_t text) returns jsonb language plpgsql security definer set search_path='' as $$declare p text:=kd.who(p_t);begin if p is null then return '{"err":"auth"}';end if;return jsonb_build_object('saves',kd.all_(p));end$$;
create or replace function public.kd_revs(p_t text) returns jsonb language plpgsql security definer set search_path='' as $$declare p text:=kd.who(p_t);begin if p is null then return '{"err":"auth"}';end if;return jsonb_build_object('revs',(select coalesce(jsonb_object_agg(slot,rev),'{}') from kd.saves where player=p and not gone));end$$;
-- запись: принимается, только если устройство видело последнюю версию
create or replace function public.kd_put(p_t text,p_slot int,p_data jsonb,p_base bigint,p_force boolean default false) returns jsonb language plpgsql security definer set search_path='' as $$
declare p text:=kd.who(p_t);r kd.saves;begin if p is null then return '{"err":"auth"}';end if;if not kd.good(p_data) or p_slot not between 1 and 40 then return '{"err":"bad"}';end if;
perform 1 from kd.players where id=p for update;select * into r from kd.saves where player=p and slot=p_slot;
if r.player is null then if p_base>0 or (select count(*) from kd.saves where player=p and not gone)>=14 then return '{"err":"full"}';end if;insert into kd.saves(player,slot,data,day,score)values(p,p_slot,p_data,kd.num(p_data->>'day'),kd.pw(p_data));return '{"rev":1}';end if;
if r.gone or (r.rev<>p_base and not p_force) then return jsonb_build_object('conflict',true,'gone',r.gone,'rev',r.rev,'data',r.data);end if;
if r.day<>kd.num(p_data->>'day') or p_force or r.score>kd.pw(p_data) then perform kd.arch(p,p_slot,r.data);end if;
update kd.saves set data=p_data,rev=r.rev+1,day=kd.num(p_data->>'day'),score=kd.pw(p_data),at=now() where player=p and slot=p_slot;return jsonb_build_object('rev',r.rev+1);end$$;
create or replace function public.kd_keep(p_t text,p_slot int,p_data jsonb) returns jsonb language plpgsql security definer set search_path='' as $$declare p text:=kd.who(p_t);begin if p is null then return '{"err":"auth"}';end if;if kd.good(p_data) and p_slot between 1 and 40 then perform kd.arch(p,p_slot,p_data);end if;return '{"ok":true}';end$$;
create or replace function public.kd_del(p_t text,p_slot int) returns jsonb language plpgsql security definer set search_path='' as $$declare p text:=kd.who(p_t);begin if p is null then return '{"err":"auth"}';end if;update kd.saves set gone=true,rev=rev+1 where player=p and slot=p_slot;return '{"ok":true}';end$$;
create or replace function public.kd_out(p_t text) returns jsonb language sql security definer set search_path='' as $$delete from kd.sessions where t=encode(extensions.digest(p_t,'sha256'),'hex');select '{"ok":true}'::jsonb$$;
revoke execute on all functions in schema kd from public;
do $$declare f text;begin foreach f in array array['kd_reg(text,text,jsonb)','kd_login(text,text)','kd_get(text)','kd_revs(text)','kd_put(text,int,jsonb,bigint,boolean)','kd_keep(text,int,jsonb)','kd_del(text,int)','kd_out(text)'] loop execute 'revoke all on function public.'||f||' from public';if exists(select 1 from pg_roles where rolname='anon') then execute 'grant execute on function public.'||f||' to anon,authenticated';end if;end loop;end$$;
create or replace function public.kd_hist(p_t text) returns jsonb language plpgsql security definer set search_path='' as $$declare p text:=kd.who(p_t);begin if p is null then return '{"err":"auth"}';end if;
return jsonb_build_object('l',(select coalesce(jsonb_agg(jsonb_build_object('id',id,'slot',slot,'day',day,'nm',data->>'nm','castle',kd.num(data->'lv'->>'castle'),'at',at)order by at desc),'[]') from (select * from (select distinct on(slot,day) * from kd.history where player=p order by slot,day,id desc) a order by at desc limit 40) b));end$$;
create or replace function public.kd_hget(p_t text,p_id bigint) returns jsonb language plpgsql security definer set search_path='' as $$declare p text:=kd.who(p_t);begin if p is null then return '{"err":"auth"}';end if;return coalesce((select jsonb_build_object('data',data) from kd.history where player=p and id=p_id),'{"err":"bad"}');end$$;
create or replace function public.kd_del(p_t text,p_slot int) returns jsonb language plpgsql security definer set search_path='' as $$declare p text:=kd.who(p_t);d jsonb;begin if p is null then return '{"err":"auth"}';end if;select data into d from kd.saves where player=p and slot=p_slot and not gone;if d is not null then perform kd.arch(p,p_slot,d);end if;update kd.saves set gone=true,rev=rev+1 where player=p and slot=p_slot;return '{"ok":true}';end$$;
do $$declare f text;begin foreach f in array array['kd_hist(text)','kd_hget(text,bigint)','kd_del(text,int)'] loop execute 'revoke all on function public.'||f||' from public';execute 'grant execute on function public.'||f||' to anon,authenticated';end loop;end$$;
