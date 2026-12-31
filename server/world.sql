-- ================= общий мир: 16×10 земель, у каждого игрока своя; карта замкнута, как Земля
create table if not exists kd.lands(cell int primary key check(cell between 0 and 159),player text unique not null references kd.players on delete cascade,castle int not null default 1,homes int not null default 0,day int not null default 1,nm text,seen timestamptz not null default now());
-- где кто сейчас: временная таблица, живёт только в памяти
create unlogged table if not exists kd.pres(player text primary key references kd.players on delete cascade,name text not null,at timestamptz not null default now(),x int not null,y int not null,s int not null,c int not null,d jsonb not null default '{}')with(fillfactor=50);
create table if not exists kd.mobs(c int,k int,hp int not null,dead timestamptz,hit jsonb not null default '{}',at timestamptz not null default now(),primary key(c,k))with(fillfactor=60);
create table if not exists kd.loot(id bigserial primary key,player text not null references kd.players on delete cascade,d jsonb not null,at timestamptz not null default now());
create index if not exists kd_loot_p on kd.loot(player,id);
create table if not exists kd.opened(player text references kd.players on delete cascade,c int,k int,at timestamptz not null default now(),primary key(player,c,k));
alter table kd.lands enable row level security;alter table kd.pres enable row level security;alter table kd.mobs enable row level security;alter table kd.loot enable row level security;alter table kd.opened enable row level security;
-- опасность земли 1..3 и здоровье чудовищ. 0 дракон, 1 великан (оба только вдвоём), 2..9 на земле, 10..27 в подземелье. Те же формулы в игре
create or replace function kd.wlv(c int) returns int language sql immutable as $$select case when c=88 then 1 else ((c*7919+13)%101)%3+1 end$$;
create or replace function kd.wmax(c int,k int) returns int language sql immutable as $$select case when k=0 then (array[18000,28000,42000])[kd.wlv(c)] when k=1 then (array[10000,16000,24000])[kd.wlv(c)] when k<10 then (array[240,420,660])[kd.wlv(c)]*(100+(k%3)*30)/100 else (array[320,560,900])[kd.wlv(c)]*(100+(k%3)*30)/100 end$$;
-- кто звонит; время входа обновляем не чаще раза в минуту
create or replace function kd.who2(p_t text) returns text language plpgsql as $$declare r text;q timestamptz;h text:=encode(extensions.digest(p_t,'sha256'),'hex');begin select player,seen into r,q from kd.sessions where t=h;if q<now()-interval '1 minute' then update kd.sessions set seen=now() where t=h;end if;return r;end$$;
-- вход в мир: дать свою землю и рассказать, где чьи
create or replace function public.kd_world(p_t text,p_slot int default 1) returns jsonb language plpgsql security definer set search_path='' as $$
declare p text:=kd.who2(p_t);n text;v int;s jsonb;begin if p is null then return '{"err":"auth"}';end if;select name into n from kd.players where id=p;
select data into s from kd.saves where player=p and slot=p_slot and not gone;
select cell into v from kd.lands where player=p;
if v is null then perform pg_advisory_xact_lock(77001);select cell into v from kd.lands where player=p;end if;
if v is null then
 select c into v from generate_series(0,159) c where c<>88 and not exists(select 1 from kd.lands l where l.cell=c)
 order by ((c%16+c/16)%2=1) desc,power(least(abs(c%16-8),16-abs(c%16-8)),2)+power(least(abs(c/16-5),10-abs(c/16-5)),2),c limit 1;
 if v is null then select cell into v from kd.lands where seen<now()-interval '30 days' order by seen limit 1;if v is null then return '{"err":"full"}';end if;delete from kd.lands where cell=v;end if;
 insert into kd.lands(cell,player)values(v,p);end if;
if s is not null then update kd.lands set castle=greatest(1,least(5,kd.num(s->'lv'->>'castle')))::int,homes=least(10,kd.num(s->'lv'->>'house'))::int,day=kd.num(s->>'day')::int,nm=left(s->>'nm',24),seen=now() where player=p;else update kd.lands set seen=now() where player=p;end if;
delete from kd.pres where at<now()-interval '1 hour';delete from kd.mobs where at<now()-interval '1 day';delete from kd.loot where at<now()-interval '30 days';
return jsonb_build_object('me',v,'name',n,'lands',(select coalesce(jsonb_agg(jsonb_build_array(l.cell,q.name,l.castle,l.homes,l.day)),'[]') from kd.lands l join kd.players q on q.id=l.player),
'seen',(select coalesce(jsonb_agg(c),'[]') from kd.opened where player=p and k=50),'box',(select coalesce(jsonb_agg(jsonb_build_array(c,k)),'[]') from kd.opened where player=p and k between 40 and 44 and at>now()-interval '20 hours'));end$$;
-- один шаг: где я, кого ударил, что открыл; в ответ кто рядом, что с чудовищами и моя добыча
create or replace function public.kd_step(p_t text,p jsonb) returns jsonb language plpgsql security definer set search_path='' as $$
declare u text:=kd.who2(p_t);nm_ text;x_ int;y_ int;s_ int;c_ int;d_ jsonb;last timestamptz;cap numeric;q record;m kd.mobs;mx int;dm int;need boolean:=false;near_ int;lv int;h jsonb;w record;o int;begin
if u is null then return '{"err":"auth"}';end if;if p is null or jsonb_typeof(p)<>'object' or length(p::text)>1500 then return '{"err":"bad"}';end if;
x_:=((kd.num(p->>'x')::bigint%54400+54400)%54400)::int;y_:=((kd.num(p->>'y')::bigint%34000+34000)%34000)::int;s_:=case when p->>'s'='1' then 1 else 0 end;
c_:=case when s_=1 then greatest(0,least(159,kd.num(p->>'c')))::int else y_/3400*16+x_/3400 end;d_:=case when jsonb_typeof(p->'d')='object' and length((p->'d')::text)<300 then p->'d' else '{}'::jsonb end;
select at into last from kd.pres where player=u;select name into nm_ from kd.players where id=u;
insert into kd.pres(player,name,at,x,y,s,c,d)values(u,nm_,clock_timestamp(),x_,y_,s_,c_,d_)on conflict(player)do update set at=excluded.at,x=excluded.x,y=excluded.y,s=excluded.s,c=excluded.c,d=excluded.d;
if kd.num(p->>'ack')>0 then delete from kd.loot where player=u and id<=kd.num(p->>'ack');end if;
cap:=900*greatest(.3,least(3,coalesce(extract(epoch from clock_timestamp()-last),.5)));lv:=kd.wlv(c_);
if jsonb_typeof(p->'h')='object' then for q in select key::int k,kd.num(value) v from jsonb_each_text(p->'h') where key~'^[0-9]{1,2}$' order by key::int limit 8 loop
 dm:=least(cap,greatest(0,q.v))::int;if q.k>27 or dm<1 or (s_=1)<>(q.k=0 or q.k>9) then continue;end if;cap:=cap-dm;mx:=kd.wmax(c_,q.k);
 insert into kd.mobs(c,k,hp)values(c_,q.k,mx)on conflict do nothing;select * into m from kd.mobs where c=c_ and k=q.k for update;
 if m.dead>now() then continue;end if;
 -- ожил или отдохнул без боя: снова полон сил
 if m.dead is not null or m.at<now()-interval '45 seconds' then m.hp:=mx;m.hit:='{}';m.dead:=null;end if;
 if q.k<2 then select count(*) into near_ from kd.pres r where r.s=s_ and r.c=c_ and r.at>now()-interval '9 seconds' and abs(r.x-x_)<1000 and abs(r.y-y_)<1000;if near_<2 then need:=true;update kd.mobs set hp=m.hp,hit=m.hit,dead=null where c=c_ and k=q.k;continue;end if;end if;
 m.hp:=m.hp-dm;m.hit:=m.hit||jsonb_build_object(u,floor(extract(epoch from now())));
 if m.hp<=0 then m.hp:=0;m.dead:=now()+case when q.k<2 then interval '20 minutes' when q.k<10 then interval '5 minutes' else interval '4 minutes' end;
  for w in select key from jsonb_each_text(m.hit) where value::numeric>extract(epoch from now())-90 loop
   h:=case when q.k=0 then jsonb_build_object('g',250+150*lv,'i',60*lv,'r',4*lv,'h',2*lv) when q.k=1 then jsonb_build_object('g',150+90*lv,'i',30*lv,'r',2*lv,'s',80*lv)
   when q.k<10 then jsonb_build_object('g',6+5*lv+floor(random()*8),'h',(random()<.3)::int,'w',(random()<.5)::int*15*lv) else jsonb_build_object('g',10+8*lv+floor(random()*12),'i',(random()<.5)::int*(4+4*lv),'r',(random()<.08*lv)::int) end;
   insert into kd.loot(player,d)select w.key,h||jsonb_build_object('k',q.k,'c',c_) where exists(select 1 from kd.players where id=w.key);end loop;end if;
 update kd.mobs set hp=m.hp,hit=m.hit,dead=m.dead,at=now() where c=c_ and k=q.k;end loop;end if;
if p->>'o'~'^[0-9]{2}$' then o:=(p->>'o')::int;if o between 40 and 44 and (s_=1)=(o<43) then
 insert into kd.opened(player,c,k)values(u,c_,o)on conflict(player,c,k)do update set at=now() where kd.opened.at<now()-interval '20 hours';
 if found then insert into kd.loot(player,d)values(u,jsonb_build_object('k',o,'c',c_,'g',40+40*lv,'i',(random()<.6)::int*20*lv,'r',(random()<.35)::int*lv,'s',(random()<.5)::int*40*lv));end if;end if;
 if o=50 and s_=0 then insert into kd.opened(player,c,k)values(u,c_,50)on conflict do nothing;if found then insert into kd.loot(player,d)values(u,jsonb_build_object('k',50,'c',c_,'g',30+20*lv));end if;end if;end if;
return jsonb_build_object('t',floor(extract(epoch from clock_timestamp())*1000),'c',c_,'s',s_,'need',need,
'pl',(select coalesce(jsonb_agg(jsonb_build_array(z.name,z.x,z.y,z.s,z.c,z.d)),'[]') from (select * from kd.pres where player<>u and at>now()-interval '12 seconds' order by (c=c_) desc,at desc limit 40)z),
'm',(select coalesce(jsonb_agg(jsonb_build_array(k,hp,case when dead>now() then ceil(extract(epoch from dead-now())) else 0 end)),'[]') from kd.mobs where c=c_ and (dead>now() or dead is null and hp<kd.wmax(c_,k) and at>now()-interval '45 seconds') and (s_=1)=(k=0 or k>9)),
'l',(select coalesce(jsonb_agg(jsonb_build_array(id,d)order by id),'[]') from (select id,d from kd.loot where player=u order by id limit 20)z));end$$;
create or replace function public.kd_bye(p_t text) returns jsonb language plpgsql security definer set search_path='' as $$declare u text:=kd.who2(p_t);begin delete from kd.pres where player=u;return '{"ok":true}';end$$;
revoke execute on all functions in schema kd from public;
do $$declare f text;begin foreach f in array array['kd_world(text,int)','kd_step(text,jsonb)','kd_bye(text)'] loop execute 'revoke all on function public.'||f||' from public';execute 'grant execute on function public.'||f||' to anon,authenticated';end loop;end$$;
