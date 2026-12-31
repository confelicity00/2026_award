-- 방 1개 + 고정 ID(0000 주최자, 0001~0015 참가자) 방식
drop function create_room(text);
drop function join_room(uuid, text);

delete from rooms;
insert into rooms (id) values ('00000000-0000-0000-0000-000000000000');
alter table participants add column code text not null;
alter table participants add unique (room_id, code);

-- ID로 입장. 이미 등록된 ID면 같은 사람으로 복귀
create function enter_room(p_code text, p_nickname text) returns json
language plpgsql as $$
declare
  v_room uuid := '00000000-0000-0000-0000-000000000000';
  v_status text; v_me participants; v_nick text := btrim(coalesce(p_nickname, ''));
begin
  if p_code is null or p_code !~ '^00(0[0-9]|1[0-5])$' then
    raise exception 'ID는 0000~0015 중에서 입력하십시오.';
  end if;
  select status into v_status from rooms where id = v_room for update;
  select * into v_me from participants where room_id = v_room and code = p_code;
  if v_me.id is null then
    if v_status <> 'waiting' then raise exception '이미 투표가 시작되었습니다.'; end if;
    if v_nick = '' then
      v_nick := case when p_code = '0000' then '주최자' else 'user ' || p_code::int end;
    end if;
    insert into participants (room_id, code, nickname, is_host, is_ready)
      values (v_room, p_code, v_nick, p_code = '0000', p_code = '0000')
      returning * into v_me;
  elsif v_nick <> '' and v_status = 'waiting' then
    update participants set nickname = v_nick where id = v_me.id;
  end if;
  return json_build_object('token', v_me.token);
end $$;

-- 처음부터 다시 (주최자): 참가자, 상, 투표를 모두 삭제
create function reset_room(p_token uuid) returns void
language plpgsql as $$
declare v_room uuid;
begin
  select room_id into v_room from participants where token = p_token and is_host;
  if v_room is null then raise exception '주최자만 초기화할 수 있습니다.'; end if;
  perform 1 from rooms where id = v_room for update;
  delete from awards where room_id = v_room;
  delete from participants where room_id = v_room;
  update rooms set status = 'waiting' where id = v_room;
end $$;
