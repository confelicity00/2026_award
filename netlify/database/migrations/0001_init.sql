-- 연말 시상식 투표 : Netlify Database(PostgreSQL). 배포 시 자동 적용됩니다.

create table rooms (
  id         uuid primary key default gen_random_uuid(),
  status     text not null default 'waiting' check (status in ('waiting','voting','closed')),
  created_at timestamptz not null default now()
);

create table participants (
  id        uuid primary key default gen_random_uuid(),
  room_id   uuid not null references rooms(id) on delete cascade,
  token     uuid not null unique default gen_random_uuid(),  -- 본인 확인용(비공개)
  nickname  text not null check (char_length(nickname) between 1 and 20),
  is_host   boolean not null default false,
  is_ready  boolean not null default false,
  seq       bigint generated always as identity,             -- 등록 순서
  unique (room_id, nickname)
);

create table awards (
  id       uuid primary key default gen_random_uuid(),
  room_id  uuid not null references rooms(id) on delete cascade,
  position int  not null,
  title    text not null check (char_length(title) between 1 and 60),
  unique (room_id, position)
);

create table votes (
  id         uuid primary key default gen_random_uuid(),
  award_id   uuid not null references awards(id) on delete cascade,
  voter_id   uuid not null references participants(id) on delete cascade,
  nominee_id uuid not null references participants(id) on delete cascade,
  reason     text not null check (char_length(btrim(reason)) between 1 and 500),
  unique (award_id, voter_id)   -- 상 1개당 1인 1표
);

-- 방 만들기 (주최자)
create function create_room(p_nickname text) returns json
language plpgsql as $$
declare v_room uuid; v_token uuid;
begin
  insert into rooms default values returning id into v_room;
  insert into participants (room_id, nickname, is_host, is_ready)
    values (v_room, btrim(p_nickname), true, true) returning token into v_token;
  return json_build_object('room_id', v_room, 'token', v_token);
end $$;

-- 입장 (참가자)
create function join_room(p_room uuid, p_nickname text) returns json
language plpgsql as $$
declare v_status text; v_token uuid;
begin
  select status into v_status from rooms where id = p_room for update;
  if v_status is null then raise exception '존재하지 않는 초대 링크입니다.'; end if;
  if v_status <> 'waiting' then raise exception '이미 투표가 시작되었습니다.'; end if;
  if exists (select 1 from participants where room_id = p_room and nickname = btrim(p_nickname)) then
    raise exception '이미 사용 중인 닉네임입니다.';
  end if;
  insert into participants (room_id, nickname) values (p_room, btrim(p_nickname))
    returning token into v_token;
  return json_build_object('room_id', p_room, 'token', v_token);
end $$;

-- 준비 / 준비 취소
create function set_ready(p_token uuid, p_ready boolean) returns void
language plpgsql as $$
declare v_me participants; v_status text;
begin
  select * into v_me from participants where token = p_token;
  if v_me.id is null then raise exception '참가 정보가 없습니다.'; end if;
  select status into v_status from rooms where id = v_me.room_id for update;
  if v_status <> 'waiting' then raise exception '이미 투표가 시작되었습니다.'; end if;
  if not v_me.is_host then
    update participants set is_ready = p_ready where id = v_me.id;
  end if;
end $$;

-- 투표 시작 (주최자): 상 이름 목록을 함께 저장
create function start_voting(p_token uuid, p_titles text[]) returns void
language plpgsql as $$
declare v_me participants; v_status text; v_titles text[];
begin
  select * into v_me from participants where token = p_token;
  if v_me.id is null or not v_me.is_host then raise exception '주최자만 시작할 수 있습니다.'; end if;
  select status into v_status from rooms where id = v_me.room_id for update;
  if v_status <> 'waiting' then raise exception '이미 시작되었습니다.'; end if;
  select array_agg(btrim(t) order by n) into v_titles
    from unnest(p_titles) with ordinality as x(t, n) where btrim(t) <> '';
  if v_titles is null then raise exception '상 이름을 1개 이상 입력하십시오.'; end if;
  if (select count(*) from participants where room_id = v_me.room_id and is_ready) < 2 then
    raise exception '준비한 참가자가 1명 이상 필요합니다.';
  end if;
  insert into awards (room_id, position, title)
    select v_me.room_id, n, t from unnest(v_titles) with ordinality as x(t, n);
  update rooms set status = 'voting' where id = v_me.room_id;
end $$;

-- 투표 (이유 필수). 전원이 모두 투표하면 자동 마감
create function cast_vote(p_token uuid, p_award uuid, p_nominee uuid, p_reason text) returns void
language plpgsql as $$
declare v_me participants; v_status text;
begin
  select * into v_me from participants where token = p_token;
  if v_me.id is null or not v_me.is_ready then raise exception '투표 대상자가 아닙니다.'; end if;
  select status into v_status from rooms where id = v_me.room_id for update;
  if v_status <> 'voting' then raise exception '투표 중이 아닙니다.'; end if;
  if btrim(coalesce(p_reason, '')) = '' then raise exception '이유를 작성하십시오.'; end if;
  if not exists (select 1 from awards where id = p_award and room_id = v_me.room_id)
     or not exists (select 1 from participants where id = p_nominee and room_id = v_me.room_id and is_ready) then
    raise exception '잘못된 선택입니다.';
  end if;
  insert into votes (award_id, voter_id, nominee_id, reason)
    values (p_award, v_me.id, p_nominee, btrim(p_reason))
    on conflict (award_id, voter_id) do nothing;
  if (select count(*) from votes v join awards a on a.id = v.award_id where a.room_id = v_me.room_id)
     >= (select count(*) from awards where room_id = v_me.room_id)
      * (select count(*) from participants where room_id = v_me.room_id and is_ready) then
    update rooms set status = 'closed' where id = v_me.room_id;
  end if;
end $$;

-- 강제 마감 (주최자): 중간에 이탈한 사람이 있을 때
create function close_voting(p_token uuid) returns void
language plpgsql as $$
begin
  update rooms set status = 'closed'
   where status = 'voting'
     and id = (select room_id from participants where token = p_token and is_host);
  if not found then raise exception '마감할 수 없습니다.'; end if;
end $$;

-- 화면 상태 조회. 투표자 정보는 반환하지 않습니다(익명). 결과는 마감 후에만 반환.
create function get_state(p_token uuid) returns json
language plpgsql as $$
declare v_me participants; v_status text; v_awards int;
begin
  select * into v_me from participants where token = p_token;
  if v_me.id is null then return null; end if;
  select status into v_status from rooms where id = v_me.room_id;
  select count(*) into v_awards from awards where room_id = v_me.room_id;
  return json_build_object(
    'status', v_status,
    'me', json_build_object('id', v_me.id, 'nickname', v_me.nickname,
                            'is_host', v_me.is_host, 'is_ready', v_me.is_ready),
    'people', (select coalesce(json_agg(json_build_object('id', id, 'nickname', nickname) order by seq), '[]')
                 from participants where room_id = v_me.room_id and is_ready),
    'awards', (select coalesce(json_agg(json_build_object('id', id, 'title', title) order by position), '[]')
                 from awards where room_id = v_me.room_id),
    'my_votes', (select coalesce(json_agg(v.award_id), '[]') from votes v where v.voter_id = v_me.id),
    'done', (select count(*) from (
               select v.voter_id from votes v join awards a on a.id = v.award_id
                where a.room_id = v_me.room_id
                group by v.voter_id having count(*) >= v_awards) d),
    'results', case when v_status = 'closed' then (
      select coalesce(json_agg(json_build_object(
        'title', a.title,
        'tally', (select coalesce(json_agg(json_build_object('nickname', t.nickname, 'count', t.c)
                                           order by t.c desc, t.seq), '[]')
                    from (select p.nickname, p.seq, count(*) c
                            from votes v join participants p on p.id = v.nominee_id
                           where v.award_id = a.id group by p.id) t),
        'reasons', (select coalesce(json_agg(json_build_object('nickname', p.nickname, 'reason', v.reason)
                                             order by p.seq, v.id), '[]')   -- v.id는 무작위 순서
                      from votes v join participants p on p.id = v.nominee_id
                     where v.award_id = a.id)
      ) order by a.position), '[]')
      from awards a where a.room_id = v_me.room_id) end
  );
end $$;
